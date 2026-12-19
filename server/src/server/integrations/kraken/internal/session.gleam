//// Maintains a Kraken session across WebSocket connections. Only connection
//// workers are replaced on failure; the session retains its protected ETS tables
//// and client reference counts.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/set.{type Set}
import gleam/string
import server/integrations/kraken/internal/connection
import server/integrations/kraken/internal/request.{
  type Method, Instruments, KrakenRequest, Tickers,
}
import server/integrations/kraken/internal/response.{
  type KrakenResponse, type Rejection, InstrumentSnapshot, InstrumentUpdate,
  SubscriptionRejected, TickerAcknowledged, TickerResponse,
}
import server/integrations/kraken/internal/subscriptions.{
  type PairChanges, type Subscriptions, BatchRequest, Disconnect, NoAction,
  PairChanges, RateLimitLog, RejectionLog, ReplyResult, WaitToSend,
}
import server/integrations/kraken/pair_store.{type PairStore}
import server/integrations/kraken/price_store.{type PriceStore}
import server/utils/logger.{type Logger}
import server/utils/time

const connect_timeout_ms = 5000

const inactivity_timeout_ms = 10_000

const discovery_timeout_ms = 10_000

const stable_connection_ms = 60_000

const retry_base_ms = 5000

const retry_max_ms = 60_000

/// Timing and transport settings for the Kraken session.
///
/// `default_config` provides production defaults; the inactivity timeout and
/// injected functions can be overridden for tests.
pub type Config {
  Config(
    /// Maximum silence after the handshake or the most recent inbound text
    /// message, in milliseconds. A missed deadline closes the socket and
    /// triggers reconnection.
    inactivity_timeout_ms: Int,
    /// Called once per scheduled retry to produce extra delay. Must return a
    /// nonnegative number of milliseconds, added after capping the retry delay.
    jitter_ms: fn() -> Int,
    /// Schedules a session timer message after the requested delay in
    /// milliseconds and returns a cancellation callback. Injectable for tests.
    schedule: fn(Int, Subject(Message), Message) -> fn() -> Nil,
    /// Sends encoded Kraken JSON as a WebSocket text message. Returning an error
    /// closes the socket and triggers reconnection. Injectable for transport tests.
    send_text: fn(connection.TextSender, String) -> Result(Nil, String),
  )
}

/// Schedules a message with `process.send_after` and returns a cancellation
/// callback.
pub fn default_schedule(
  delay_ms: Int,
  target: Subject(Message),
  message: Message,
) -> fn() -> Nil {
  let timer = process.send_after(target, delay_ms, message)
  fn() {
    let _ = process.cancel_timer(timer)
    Nil
  }
}

/// Returns production defaults using the connection adapter's text sender.
///
/// Uses a handshake timeout of 5 seconds and 10-second deadlines for inbound
/// inactivity and the instrument snapshot. Reconnect delays double
/// from 5 to 60 seconds, plus 0–1000 ms of random jitter. The retry delay resets
/// after the connection remains ready for 60 seconds.
pub fn default_config() -> Config {
  Config(
    inactivity_timeout_ms:,
    jitter_ms: fn() { int.random(1001) },
    schedule: default_schedule,
    send_text: connection.send_text,
  )
}

/// Messages handled by the Kraken session to track client interest and manage
/// connection recovery.
pub type Message {
  /// Replaces the ticker interests held by the given process.
  ReplaceTickerInterests(owner: Pid, symbols: Set(String))

  /// Reports the exit of a connection worker or an owner of ticker interest.
  ProcessExited(process.Down)

  /// Wraps a connection or timer event with its connection attempt number.
  /// Events from a different connection attempt are ignored.
  GenerationEvent(generation: Int, event: Event)

  /// Carries a trapped exit reason, including OTP supervisor shutdown.
  LinkedExit(process.ExitReason)
}

/// Connection notifications and timer expirations for one connection attempt.
/// Wrapped in `GenerationEvent` so events from different attempts are ignored.
pub type Event {
  /// Forwards a successful handshake, decoded Kraken response, or connection
  /// failure from the connection worker.
  ConnectionEvent(connection.Event)

  /// Signals that the instrument snapshot deadline has been reached.
  /// Triggers reconnection only if instrument discovery is still in progress.
  DiscoveryDeadlineReached

  /// Signals that the connection has remained ready long enough to reset
  /// the retry delay to its configured base.
  StabilityIntervalElapsed

  /// Signals that the retry delay has elapsed. Starts the next connection
  /// attempt only while waiting to reconnect, incrementing its attempt number.
  ReconnectDelayElapsed

  /// Lets a paced or rate-limited ticker send proceed.
  TickerSendReady

  /// The ticker request must have resolved every symbol by this deadline.
  TickerAcknowledgmentDeadline(Int)
}

/// Connection lifecycle and the resources available in each phase.
/// Subscription interest and eligible cached prices survive phase transitions.
type Phase {
  /// Waiting for the worker to establish a WebSocket connection.
  /// A successful handshake starts instrument discovery.
  Connecting(worker: Worker)

  /// The handshake has completed and the instrument snapshot is pending.
  /// Ticker subscriptions are sent after discovery establishes supported pairs.
  Discovering(
    worker: Worker,
    socket: connection.Socket,
    discovery_timer: fn() -> Nil,
  )

  /// Instruments are known and ticker subscriptions can be managed on the socket.
  /// Incoming prices for confirmed subscriptions update the shared price store.
  Ready(
    worker: Worker,
    socket: connection.Socket,
    stability_timer: Option(fn() -> Nil),
    ticker_timer: Option(fn() -> Nil),
  )

  /// The connection has failed and worker shutdown has been requested.
  /// Retains the worker until its monitor confirms exit, then schedules a retry.
  Stopping(worker: Worker)

  /// The previous worker has exited and the retry delay is running.
  /// No worker or socket is retained; the next attempt starts after the delay.
  WaitingToReconnect(reconnect_timer: fn() -> Nil)
}

/// Tracks the process responsible for one WebSocket connection attempt.
/// Its monitor confirms shutdown before the session schedules another attempt.
type Worker {
  Worker(
    /// Identifies the connection worker and allows it to be stopped on failure.
    pid: Pid,
    /// Paired with the PID to recognize this worker's exit notification and
    /// ignore unrelated or stale process notifications.
    monitor: Monitor,
  )
}

/// Startup dependencies reused across connection attempts.
type Context {
  Context(logger: Logger, url: String, config: Config)
}

/// The command subject and read handles returned to a session's caller.
pub type SessionHandle {
  SessionHandle(
    subject: Subject(Message),
    price_store: PriceStore,
    pair_store: PairStore,
  )
}

/// Tracks one process's contribution to the shared ticker subscriptions.
type OwnedInterest {
  OwnedInterest(
    /// Identifies the owner's exit notification for this registration.
    monitor: Monitor,
    /// The ticker symbols for which this owner holds one reference each.
    symbols: Set(String),
  )
}

type State {
  State(
    /// Receives client commands, connection notifications, and timer events.
    self: Subject(Message),
    /// Handle to the session-owned price table, reused across reconnects.
    price_store: PriceStore,
    /// Handle to the session-owned pair table, reused across reconnects.
    pair_store: PairStore,
    /// Current connection phase, including any worker, socket, and active timers.
    phase: Phase,
    /// Zero-based connection attempt number used to discard stale events.
    generation: Int,
    /// Pure ticker subscription, pair membership, and batching state machine.
    subscriptions: Subscriptions,
    /// References released automatically when their owning process exits.
    owned_interests: Dict(Pid, OwnedInterest),
    /// Delay before the next reconnect attempt, in milliseconds before jitter.
    retry_delay_ms: Int,
    /// Monotonic timestamp in milliseconds when the current outage began.
    /// Cleared when the connection becomes ready.
    disconnected_at: Option(Int),
  )
}

/// Starts a Kraken session at `url` using the supplied timing and transport settings.
///
/// Waits for the initial WebSocket handshake, returning a startup error on failure
/// or timeout. After a successful handshake, the session calls `create_store`
/// once and creates its pair store, so it owns both tables. Creation failures
/// are returned as startup errors.
///
/// The successful start result contains the PID, subject, and both store handles.
/// Instrument discovery continues asynchronously; subscription interest received
/// during discovery is retained until the session is ready. Later connection
/// failures trigger automatic retries, preserving subscription interest and
/// cached prices for pairs still listed, with their original timestamps.
pub fn start(
  logger: Logger,
  create_store: fn() -> Result(PriceStore, String),
  url: String,
  config: Config,
) -> actor.StartResult(SessionHandle) {
  let context = Context(logger:, url:, config:)

  actor.new_with_initialiser(connect_timeout_ms + 1000, fn(self) {
    let worker = start_worker(context, self, 0)

    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_monitors(ProcessExited)

    // Preserve the constructor's handshake/error contract and ETS ownership.
    use socket <- result.try(await_initial_connection(selector))
    use price_store <- result.try(
      create_store()
      |> result.map_error(fn(reason) {
        "Could not create Kraken price store\n" <> reason
      }),
    )
    use pair_store <- result.try(
      pair_store.new()
      |> result.map_error(fn(reason) {
        "Could not create Kraken pair store\n" <> reason
      }),
    )

    process.trap_exits(True)
    let selector =
      selector
      |> process.select_trapped_exits(fn(exit) { LinkedExit(exit.reason) })

    State(
      self:,
      price_store:,
      pair_store:,
      phase: Connecting(worker),
      generation: 0,
      subscriptions: subscriptions.new(),
      owned_interests: dict.new(),
      retry_delay_ms: retry_base_ms,
      disconnected_at: None,
    )
    |> begin_discovery(context, _, worker, socket)
    |> actor.initialised
    |> actor.selecting(selector)
    |> actor.returning(SessionHandle(self, price_store, pair_store))
    |> Ok
  })
  |> actor.on_message(fn(state, message) {
    case message {
      LinkedExit(process.Normal) -> actor.continue(state)
      LinkedExit(reason) -> shutdown(state, reason)
      _ -> actor.continue(handle_message(context, state, message))
    }
  })
  |> actor.start
}

fn await_initial_connection(selector) {
  case process.selector_receive(selector, connect_timeout_ms + 500) {
    Ok(GenerationEvent(0, ConnectionEvent(connection.Connected(socket)))) ->
      Ok(socket)
    Ok(GenerationEvent(0, ConnectionEvent(connection.Failed(reason)))) ->
      Error(reason)
    Ok(ProcessExited(down)) -> Error(string.inspect(down))
    Ok(_) -> await_initial_connection(selector)
    Error(_) -> Error("Timed out waiting for Kraken handshake")
  }
}

/// Handles subscription commands, monitored exits, and connection or timer
/// events for the current attempt. Releases references when their owner exits
/// and schedules recovery when the current connection worker exits.
fn handle_message(context: Context, state: State, message: Message) -> State {
  case message {
    ReplaceTickerInterests(owner, symbols) ->
      replace_ticker_interests(state, owner, symbols)
      |> send_ticker_changes(context, _)

    ProcessExited(process.ProcessDown(monitor, pid, reason)) ->
      case active_worker(state.phase) {
        Some(worker) if pid == worker.pid && monitor == worker.monitor -> {
          let state = disconnect(context, state, string.inspect(reason))
          schedule_reconnect(context, state)
        }

        _ ->
          case dict.get(state.owned_interests, pid) {
            Ok(OwnedInterest(monitor: owner_monitor, ..))
              if monitor == owner_monitor
            ->
              replace_ticker_interests(state, pid, set.new())
              |> send_ticker_changes(context, _)

            _ -> state
          }
      }

    ProcessExited(_) -> state

    GenerationEvent(generation, event) -> {
      use <- bool.guard(generation != state.generation, state)
      handle_event(context, state, event)
    }

    LinkedExit(_) -> state
  }
}

fn shutdown(
  state: State,
  reason: process.ExitReason,
) -> actor.Next(State, Message) {
  cancel_phase_timers(state.phase)

  case active_worker(state.phase) {
    Some(worker) -> {
      process.kill(worker.pid)
      let _ =
        process.new_selector()
        |> process.select_specific_monitor(worker.monitor, fn(_) { Nil })
        |> process.selector_receive(1000)
      Nil
    }
    None -> Nil
  }

  case reason {
    process.Normal -> actor.stop()
    process.Killed -> {
      process.trap_exits(False)
      process.kill(process.self())
      actor.stop()
    }
    process.Abnormal(reason) -> {
      process.trap_exits(False)
      process.send_abnormal_exit(process.self(), reason)
      actor.stop()
    }
  }
}

/// Handles connection notifications and timers for the current connection attempt.
/// Called after `handle_message` checks the attempt number. Applies events only
/// in the relevant phase, processing Kraken responses, enforcing the discovery
/// deadline, resetting retry backoff, or starting the next connection attempt.
fn handle_event(context: Context, state: State, event: Event) -> State {
  case event, state.phase {
    ConnectionEvent(event), phase -> {
      case event, phase {
        connection.Connected(socket), Connecting(worker) ->
          begin_discovery(context, state, worker, socket)

        connection.Failed(reason), Connecting(_)
        | connection.Failed(reason), Discovering(..)
        | connection.Failed(reason), Ready(..)
        -> disconnect(context, state, reason)

        connection.Received(message), Discovering(..)
        | connection.Received(message), Ready(..)
        -> receive_message(context, state, message)

        _, _ -> state
      }
    }

    DiscoveryDeadlineReached, Discovering(..) ->
      disconnect(context, state, "Kraken instrument snapshot deadline exceeded")

    StabilityIntervalElapsed, Ready(worker:, socket:, ticker_timer:, ..) ->
      State(
        ..state,
        phase: Ready(worker, socket, None, ticker_timer),
        retry_delay_ms: retry_base_ms,
      )

    ReconnectDelayElapsed, WaitingToReconnect(_) -> {
      let generation = state.generation + 1
      let worker = start_worker(context, state.self, generation)

      State(..state, generation:, phase: Connecting(worker))
    }

    TickerSendReady, Ready(worker:, socket:, stability_timer:, ..) ->
      case subscriptions.send_ready(state.subscriptions) {
        Some(subscriptions) ->
          send_ticker_changes(
            context,
            State(
              ..state,
              phase: Ready(worker, socket, stability_timer, None),
              subscriptions:,
            ),
          )
        None -> state
      }

    TickerAcknowledgmentDeadline(request_id), Ready(..) ->
      case subscriptions.ack_deadline_expired(state.subscriptions, request_id) {
        Some(reason) -> disconnect(context, state, reason)
        None -> state
      }

    _, _ -> state
  }
}

fn receive_message(
  context: Context,
  state: State,
  message: KrakenResponse,
) -> State {
  case message, state.phase {
    InstrumentSnapshot(instruments),
      Discovering(worker, socket, discovery_timer)
    -> {
      let #(subscriptions, changes) =
        subscriptions.apply_instrument_snapshot(
          state.subscriptions,
          instruments,
        )
      apply_pair_changes(state, subscriptions, changes)
      |> finish_discovery(context, _, worker, socket, discovery_timer)
    }

    InstrumentSnapshot(instruments), Ready(..) -> {
      let #(subscriptions, changes) =
        subscriptions.apply_instrument_snapshot(
          state.subscriptions,
          instruments,
        )
      apply_pair_changes(state, subscriptions, changes)
      |> send_ticker_changes(context, _)
    }

    InstrumentUpdate(instruments), Ready(..) -> {
      let #(subscriptions, changes) =
        subscriptions.apply_instrument_update(state.subscriptions, instruments)
      apply_pair_changes(state, subscriptions, changes)
      |> send_ticker_changes(context, _)
    }

    TickerAcknowledged(method, symbol, request_id), Ready(..) ->
      settle_ticker_reply(
        context,
        state,
        method,
        request_id,
        Some(symbol),
        Ok(Nil),
      )

    SubscriptionRejected(method, Some(request_id), symbol, reason), Ready(..) ->
      settle_ticker_reply(
        context,
        state,
        method,
        request_id,
        symbol,
        Error(reason),
      )

    TickerResponse(symbol, price, timestamp), Ready(..) -> {
      case subscriptions.accepts_price(state.subscriptions, symbol) {
        True -> price_store.insert(state.price_store, symbol, price, timestamp)
        False -> Nil
      }
      state
    }

    _, _ -> state
  }
}

/// Starts a connection worker owned by this session and monitors its process.
/// Forwards connection notifications to the session, tagging each with the given
/// connection attempt number so events from older attempts can be ignored.
/// Returns the worker PID and monitor used to detect its exit and begin recovery.
fn start_worker(
  context: Context,
  self: Subject(Message),
  generation: Int,
) -> Worker {
  let pid =
    connection.start(
      process.self(),
      fn(event) {
        process.send(self, GenerationEvent(generation, ConnectionEvent(event)))
      },
      context.logger,
      context.url,
      connect_timeout_ms,
      context.config.inactivity_timeout_ms,
      context.config.send_text,
    )
  Worker(pid, process.monitor(pid))
}

/// Begins instrument discovery after a successful WebSocket handshake.
/// Requests the instrument snapshot, schedules its deadline, and enters
/// `Discovering` with the worker and socket.
/// Keeps the instrument subscription open for updates after the first snapshot.
fn begin_discovery(
  context: Context,
  state: State,
  worker: Worker,
  socket: connection.Socket,
) -> State {
  connection.send(socket, KrakenRequest(request.Subscribe, Instruments, None))

  let discovery_timer =
    schedule_event(
      context,
      state,
      discovery_timeout_ms,
      DiscoveryDeadlineReached,
    )

  State(..state, phase: Discovering(worker, socket, discovery_timer))
}

/// Marks the connection ready after its first instrument snapshot is applied.
/// Requests tickers for supported pairs with client interest, cancels the
/// snapshot deadline, and starts the stability timer for resetting retry backoff.
fn finish_discovery(
  context: Context,
  state: State,
  worker: Worker,
  socket: connection.Socket,
  discovery_timer: fn() -> Nil,
) -> State {
  discovery_timer()

  let restored_symbols =
    subscriptions.pending_subscribe_count(state.subscriptions)

  let stability_timer =
    schedule_event(
      context,
      state,
      stable_connection_ms,
      StabilityIntervalElapsed,
    )

  let downtime_ms = case state.disconnected_at {
    Some(started) -> time.monotonic_time_ms() - started
    None -> 0
  }
  context.logger
  |> logger.with("generation", int.to_string(state.generation))
  |> logger.with("downtime_ms", int.to_string(downtime_ms))
  |> logger.with("restored_symbols", int.to_string(restored_symbols))
  |> logger.info("Kraken connection ready")

  send_ticker_changes(
    context,
    State(
      ..state,
      phase: Ready(worker, socket, Some(stability_timer), None),
      disconnected_at: None,
    ),
  )
}

/// Begins recovery after a connection failure, ignoring repeated calls while
/// stopping or waiting to reconnect. Cancels active phase timers, logs the
/// failure, requests worker termination, and enters `Stopping` until the worker
/// exits. Preserves cached prices and the start of the current outage, and marks
/// all remaining subscriptions as idle for replay on the next connection.
/// The worker's exit notification schedules the retry.
fn disconnect(context: Context, state: State, reason: String) -> State {
  case state.phase {
    Stopping(_) | WaitingToReconnect(_) -> state

    Connecting(worker:) | Discovering(worker:, ..) | Ready(worker:, ..) -> {
      cancel_phase_timers(state.phase)

      context.logger
      |> logger.with("generation", int.to_string(state.generation))
      |> logger.with("reason", reason)
      |> logger.warning("Kraken connection lost")

      process.kill(worker.pid)

      let disconnected_at =
        state.disconnected_at
        |> option.lazy_or(fn() { Some(time.monotonic_time_ms()) })

      State(
        ..state,
        phase: Stopping(worker),
        disconnected_at:,
        subscriptions: subscriptions.reset_connection(state.subscriptions),
      )
    }
  }
}

/// Schedules the next connection attempt after the current retry delay plus
/// jitter, logs the delay, and enters `WaitingToReconnect`. Doubles the delay
/// for the following retry up to `retry_max_ms`; jitter is added after the cap.
/// Called once the previous worker's exit has been observed.
fn schedule_reconnect(context: Context, state: State) -> State {
  let delay = state.retry_delay_ms + context.config.jitter_ms()
  let reconnect_timer =
    schedule_event(context, state, delay, ReconnectDelayElapsed)

  context.logger
  |> logger.with("generation", int.to_string(state.generation))
  |> logger.with("delay_ms", int.to_string(delay))
  |> logger.warning("Retrying Kraken connection")

  State(
    ..state,
    phase: WaitingToReconnect(reconnect_timer),
    retry_delay_ms: int.min(state.retry_delay_ms * 2, retry_max_ms),
  )
}

/// Evicts cached prices for removed pairs before updating published membership.
fn apply_pair_changes(
  state: State,
  subscriptions: Subscriptions,
  changes: Option(PairChanges),
) -> State {
  case changes {
    Some(PairChanges(added:, removed:)) -> {
      // Readers can still see removed symbols until membership is updated.
      set.each(removed, price_store.delete_price(state.price_store, _))
      pair_store.apply_changes(state.pair_store, added:, removed:)
    }
    None -> Nil
  }
  State(..state, subscriptions:)
}

/// Applies the difference between an owner's old and new ticker sets to the
/// shared subscription counts. An empty set releases the owner's remaining
/// references and removes its process monitor.
fn replace_ticker_interests(
  state: State,
  owner: Pid,
  symbols: Set(String),
) -> State {
  // Skip nonempty updates from exited owners to avoid stale subscriptions.
  // Empty updates still release the owner's existing interests.
  use <- bool.guard(!set.is_empty(symbols) && !process.is_alive(owner), state)

  let previous = dict.get(state.owned_interests, owner)
  let previous_symbols = case previous {
    Ok(interest) -> interest.symbols
    Error(Nil) -> set.new()
  }
  use <- bool.guard(previous_symbols == symbols, state)

  let owned_interests = case previous, set.is_empty(symbols) {
    Ok(interest), True -> {
      process.demonitor_process(interest.monitor)
      dict.delete(state.owned_interests, owner)
    }
    Ok(interest), False ->
      dict.insert(
        state.owned_interests,
        owner,
        OwnedInterest(..interest, symbols:),
      )
    Error(Nil), True -> state.owned_interests
    Error(Nil), False ->
      dict.insert(
        state.owned_interests,
        owner,
        OwnedInterest(process.monitor(owner), symbols),
      )
  }

  let subscriptions =
    subscriptions.apply_interest_changes(
      state.subscriptions,
      added: set.difference(symbols, previous_symbols),
      removed: set.difference(previous_symbols, symbols),
    )

  State(..state, owned_interests:, subscriptions:)
}

fn send_ticker_changes(context: Context, state: State) -> State {
  case state.phase {
    Ready(worker:, socket:, stability_timer:, ..) ->
      case subscriptions.next_batch(state.subscriptions) {
        #(
          subscriptions,
          Some(BatchRequest(request_id:, method:, symbols:, ack_timeout_ms:)),
        ) -> {
          connection.send(
            socket,
            KrakenRequest(method, Tickers(symbols), Some(request_id)),
          )
          let deadline =
            schedule_event(
              context,
              state,
              ack_timeout_ms,
              TickerAcknowledgmentDeadline(request_id),
            )
          State(
            ..state,
            phase: Ready(worker, socket, stability_timer, Some(deadline)),
            subscriptions:,
          )
        }
        #(_, None) -> state
      }
    _ -> state
  }
}

fn settle_ticker_reply(
  context: Context,
  state: State,
  method: Method,
  request_id: Int,
  symbol: Option(String),
  reply: Result(Nil, Rejection),
) -> State {
  let ReplyResult(subscriptions:, rejected:, action:) =
    subscriptions.settle_reply(
      state.subscriptions,
      method,
      request_id,
      symbol,
      reply,
    )

  case rejected {
    Some(RejectionLog(method:, request_id:, affected_symbols:, reason:)) ->
      context.logger
      |> logger.with("generation", int.to_string(state.generation))
      |> logger.with("operation", string.inspect(method))
      |> logger.with("request_id", int.to_string(request_id))
      |> logger.with("affected_symbols", int.to_string(affected_symbols))
      |> logger.with("reason", reason)
      |> logger.warning("Kraken rejected ticker request")
    None -> Nil
  }

  let state = State(..state, subscriptions:)
  case action {
    NoAction -> state
    WaitToSend(delay_ms:, rate_limited:) ->
      case state.phase {
        Ready(worker, socket, stability_timer, ticker_timer) -> {
          cancel_timer(ticker_timer)

          case rate_limited {
            Some(RateLimitLog(
              method:,
              request_id:,
              affected_symbols:,
              retry_delay_ms:,
            )) ->
              context.logger
              |> logger.with("generation", int.to_string(state.generation))
              |> logger.with("operation", string.inspect(method))
              |> logger.with("request_id", int.to_string(request_id))
              |> logger.with(
                "affected_symbols",
                int.to_string(affected_symbols),
              )
              |> logger.with("retry_delay_ms", int.to_string(retry_delay_ms))
              |> logger.warning("Kraken ticker message rate exceeded")
            None -> Nil
          }

          let cancel = schedule_event(context, state, delay_ms, TickerSendReady)
          State(
            ..state,
            phase: Ready(worker, socket, stability_timer, Some(cancel)),
          )
        }
        _ -> state
      }
    Disconnect(reason) -> disconnect(context, state, reason)
  }
}

fn active_worker(phase: Phase) -> Option(Worker) {
  case phase {
    Connecting(worker:)
    | Discovering(worker:, ..)
    | Ready(worker:, ..)
    | Stopping(worker:) -> Some(worker)
    WaitingToReconnect(_) -> None
  }
}

fn cancel_phase_timers(phase: Phase) -> Nil {
  case phase {
    Connecting(_) | Stopping(_) -> Nil
    Discovering(discovery_timer:, ..) -> discovery_timer()
    Ready(stability_timer:, ticker_timer:, ..) -> {
      cancel_timer(stability_timer)
      cancel_timer(ticker_timer)
    }
    WaitingToReconnect(reconnect_timer) -> reconnect_timer()
  }
}

/// Enqueues an event after `delay_ms` milliseconds, tagged with the current
/// connection attempt number. Events from an earlier attempt are ignored by
/// `handle_message`, even if already queued when their timer is cancelled.
/// Returns the cancellation callback so the caller can cancel it when needed.
fn schedule_event(
  context: Context,
  state: State,
  delay_ms: Int,
  event: Event,
) -> fn() -> Nil {
  context.config.schedule(
    delay_ms,
    state.self,
    GenerationEvent(state.generation, event),
  )
}

fn cancel_timer(cancel: Option(fn() -> Nil)) -> Nil {
  case cancel {
    Some(cancel) -> cancel()
    None -> Nil
  }
}
