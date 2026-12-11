//// Maintains a Kraken session across WebSocket connections. Only connection
//// workers are replaced on failure; the session retains its protected ETS tables
//// and client reference counts.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Pid, type Subject, type Timer}
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/set.{type Set}
import gleam/string
import server/integrations/kraken/internal/connection.{type SendText}
import server/integrations/kraken/internal/request.{
  type Method, Instruments, KrakenRequest, Tickers,
}
import server/integrations/kraken/internal/response.{
  type InstrumentPair, type KrakenResponse, type Rejection, AlreadyUnsubscribed,
  InstrumentSnapshot, InstrumentUpdate, OtherRejection, RateLimited,
  SubscriptionRejected, TickerAcknowledged, TickerResponse,
}
import server/integrations/kraken/pair_store.{type PairStore}
import server/integrations/kraken/price_store.{type PriceStore}
import server/utils/logger.{type Logger}
import server/utils/time

/// Timing and transport settings for the Kraken session.
///
/// All durations are in milliseconds. `default_config` provides production
/// defaults; timings and injected functions can be overridden for tests.
pub type Config {
  Config(
    /// Timeout passed to each WebSocket handshake attempt. Initial failures are
    /// returned to the caller; failures after startup trigger reconnection.
    connect_timeout_ms: Int,
    /// Maximum silence after the handshake or the most recent inbound text
    /// message. A missed deadline closes the socket and triggers reconnection.
    inactivity_timeout_ms: Int,
    /// Maximum wait for the instrument snapshot after the handshake.
    /// A missed deadline triggers reconnection.
    discovery_timeout_ms: Int,
    /// Time the connection must remain ready after instrument discovery before
    /// resetting the retry delay to `retry_base_ms`.
    stable_connection_ms: Int,
    /// Initial reconnect delay before jitter. Doubled on each retry until
    /// `retry_max_ms` is reached.
    retry_base_ms: Int,
    /// Maximum reconnect delay before jitter is added. The total scheduled
    /// delay can exceed this limit by the amount of jitter.
    retry_max_ms: Int,
    /// Called once per scheduled retry to produce extra delay. Must return a
    /// nonnegative number of milliseconds, added after capping the retry delay.
    jitter_ms: fn() -> Int,
    /// Minimum interval between ticker subscription changes on one connection.
    ticker_send_interval_ms: Int,
    /// Deadline for all remaining symbols in a sent ticker request.
    ticker_ack_timeout_ms: Int,
    /// Initial pause after a ticker request exceeds Kraken's message rate.
    ticker_cooldown_base_ms: Int,
    /// Upper bound for the pause after repeated rate-limit rejections.
    ticker_cooldown_max_ms: Int,
    /// Sends encoded Kraken JSON as a WebSocket text message. Returning an error
    /// closes the socket and triggers reconnection. Injectable for transport tests.
    send_text: SendText,
  )
}

/// Returns production defaults using the connection adapter's text sender.
///
/// Uses a handshake timeout of 5 seconds and 10-second deadlines for inbound
/// inactivity and the instrument snapshot. Reconnect delays double
/// from 5 to 60 seconds, plus 0–1000 ms of random jitter. The retry delay resets
/// after the connection remains ready for 60 seconds.
pub fn default_config() -> Config {
  Config(
    connect_timeout_ms: 5000,
    inactivity_timeout_ms: 10_000,
    discovery_timeout_ms: 10_000,
    stable_connection_ms: 60_000,
    retry_base_ms: 5000,
    retry_max_ms: 60_000,
    jitter_ms: fn() { int.random(1001) },
    ticker_send_interval_ms: 100,
    ticker_ack_timeout_ms: 5000,
    ticker_cooldown_base_ms: 1000,
    ticker_cooldown_max_ms: 30_000,
    send_text: connection.send_text,
  )
}

/// Messages handled by the Kraken session to track client interest and manage
/// connection recovery.
pub type Message {
  /// Adds one client's interest in a symbol, retaining it through reconnects.
  /// The first interest is subscribed upstream once the symbol is eligible
  /// and the session is ready.
  Subscribe(String)

  /// Removes one client's interest in a symbol. Sends an upstream unsubscribe
  /// when the last reference to a requested ticker is removed.
  Unsubscribe(String)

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
  TickerSendReady(Reference)

  /// The ticker request must have resolved every symbol by this deadline.
  TickerAcknowledgmentDeadline(Int)
}

/// Connection lifecycle and the resources available in each phase.
/// Subscription interest and eligible cached prices survive phase transitions.
type Phase {
  /// Waiting for the worker to establish a WebSocket connection.
  /// A successful handshake starts instrument discovery.
  Connecting(Worker)

  /// The handshake has completed and the instrument snapshot is pending.
  /// Ticker subscriptions are sent after discovery establishes supported pairs.
  Discovering(Worker, connection.Socket)

  /// Instruments are known and ticker subscriptions can be managed on the socket.
  /// Incoming prices for confirmed subscriptions update the shared price store.
  Ready(Worker, connection.Socket)

  /// The connection has failed and worker shutdown has been requested.
  /// Retains the worker until its monitor confirms exit, then schedules a retry.
  Stopping(Worker)

  /// The previous worker has exited and the retry delay is running.
  /// No worker or socket is retained; the next attempt starts after the delay.
  WaitingToReconnect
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

/// Client interest and the current upstream status for one ticker.
type TickerSubscription {
  TickerSubscription(
    /// Number of clients interested in this symbol. Upstream state can outlive
    /// the final reference until the ticker is removed.
    reference_count: Int,
    status: TickerStatus,
  )
}

/// The upstream subscription state for a ticker on the current connection.
type TickerStatus {
  /// The symbol has no upstream subscription or outstanding request.
  Idle
  /// The subscribe request awaits a reply. If the pair relisted after the
  /// request was sent, a rejection lets the session try again.
  Subscribing(relisted: Bool)
  /// Kraken has acknowledged the subscription.
  Confirmed
  /// The ticker still exists upstream while its removal awaits a reply.
  Unsubscribing
  /// Kraken rejected the subscribe. Retry after interest or eligibility changes.
  Declined
}

/// Symbols still awaiting replies for one request on the current connection.
type TickerBatch {
  TickerBatch(
    method: Method,
    awaiting: Set(String),
    deadline: Timer,
    failed: Bool,
  )
}

/// Controls when the session can send its next ticker subscribe or unsubscribe
/// request on the current connection.
type TickerSendGate {
  /// Allows the next eligible ticker request to be sent.
  SendReady

  /// Pauses ticker requests for the normal send interval or a rate-limit cooldown.
  WaitingToSend(
    /// Identifies this wait so the session can ignore expiry messages from
    /// replaced timers.
    wait_id: Reference,
    /// Cancels the wait when it is replaced or the connection closes.
    timer: Timer,
    /// Whether the wait is a rate-limit cooldown. Further rate-limit rejections
    /// share the active cooldown.
    cooling_down: Bool,
  )
}

/// Ticker request state for the current WebSocket connection.
type TickerRequests {
  TickerRequests(
    /// Batches still awaiting symbol replies, keyed by request ID.
    pending: Dict(Int, TickerBatch),
    /// Whether ticker requests can be sent or are waiting for a timer.
    gate: TickerSendGate,
    /// Duration in milliseconds to use when the next cooldown starts.
    next_cooldown_ms: Int,
    /// The lowest request ID whose batch can reset backoff by completing
    /// successfully. Set when cooldown starts and cleared when backoff resets.
    retry_from: Option(Int),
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
    /// Current connection phase, including any worker and socket handles.
    phase: Phase,
    /// Zero-based connection attempt number used to discard stale events.
    generation: Int,
    /// Eligible symbols from the latest instrument data, kept across reconnects.
    /// `None` until the first instrument snapshot.
    supported_symbols: Option(Set(String)),
    /// Client interest and upstream status, keyed by symbol.
    subscriptions: Dict(String, TickerSubscription),
    /// References released automatically when their owning process exits.
    owned_interests: Dict(Pid, OwnedInterest),
    /// Snapshot deadline during discovery or backoff reset timer while ready.
    phase_timer: Option(Timer),
    /// Delay before the next reconnect attempt, in milliseconds before jitter.
    retry_delay_ms: Int,
    /// ID for the next ticker request. The sequence spans reconnects.
    next_request_id: Int,
    ticker_requests: TickerRequests,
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

  actor.new_with_initialiser(config.connect_timeout_ms + 1000, fn(self) {
    let worker = start_worker(context, self, 0)

    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_monitors(ProcessExited)

    // Preserve the constructor's handshake/error contract and ETS ownership.
    use socket <- result.try(await_initial_connection(selector, config))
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

    let state =
      State(
        self:,
        price_store:,
        pair_store:,
        phase: Connecting(worker),
        generation: 0,
        supported_symbols: None,
        subscriptions: dict.new(),
        owned_interests: dict.new(),
        phase_timer: None,
        retry_delay_ms: config.retry_base_ms,
        next_request_id: 0,
        ticker_requests: new_ticker_requests(config),
        disconnected_at: None,
      )

    process.trap_exits(True)
    let selector =
      selector
      |> process.select_trapped_exits(fn(exit) { LinkedExit(exit.reason) })

    state
    |> begin_discovery(config, worker, socket)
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

fn await_initial_connection(selector, config: Config) {
  case process.selector_receive(selector, config.connect_timeout_ms + 500) {
    Ok(GenerationEvent(0, ConnectionEvent(connection.Connected(socket)))) ->
      Ok(socket)
    Ok(GenerationEvent(0, ConnectionEvent(connection.Failed(reason)))) ->
      Error(reason)
    Ok(ProcessExited(down)) -> Error(string.inspect(down))
    Ok(_) -> await_initial_connection(selector, config)
    Error(_) -> Error("Timed out waiting for Kraken handshake")
  }
}

/// Handles subscription commands, monitored exits, and connection or timer
/// events for the current attempt. Releases references when their owner exits
/// and schedules recovery when the current connection worker exits.
fn handle_message(context: Context, state: State, message: Message) -> State {
  case message {
    Subscribe(symbol) ->
      add_interest(state, symbol)
      |> send_ticker_changes(context, _)

    Unsubscribe(symbol) ->
      remove_interest(state, symbol)
      |> send_ticker_changes(context, _)

    ReplaceTickerInterests(owner, symbols) ->
      replace_ticker_interests(state, owner, symbols)
      |> send_ticker_changes(context, _)

    ProcessExited(process.ProcessDown(monitor, pid, reason)) ->
      case state.phase {
        Connecting(worker)
          | Discovering(worker, _)
          | Ready(worker, _)
          | Stopping(worker)
          if pid == worker.pid && monitor == worker.monitor
        -> {
          let state = disconnect(context, state, string.inspect(reason))
          schedule_reconnect(context, state)
        }

        _ ->
          case dict.get(state.owned_interests, pid) {
            Ok(OwnedInterest(owner_monitor, _)) if monitor == owner_monitor ->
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
  cancel_timer(state.phase_timer)
  cancel_ticker_send(state.ticker_requests.gate)
  dict.each(state.ticker_requests.pending, fn(_, batch) {
    cancel_timer(Some(batch.deadline))
  })

  case state.phase {
    Connecting(worker)
    | Discovering(worker, _)
    | Ready(worker, _)
    | Stopping(worker) -> {
      process.kill(worker.pid)
      let _ =
        process.new_selector()
        |> process.select_specific_monitor(worker.monitor, fn(_) { Nil })
        |> process.selector_receive(1000)
      Nil
    }
    WaitingToReconnect -> Nil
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
          begin_discovery(state, context.config, worker, socket)

        connection.Failed(reason), Connecting(_)
        | connection.Failed(reason), Discovering(_, _)
        | connection.Failed(reason), Ready(_, _)
        -> disconnect(context, state, reason)

        connection.Received(message), Discovering(_, _)
        | connection.Received(message), Ready(_, _)
        -> receive_message(context, state, message)

        _, _ -> state
      }
    }

    DiscoveryDeadlineReached, Discovering(_, _) ->
      disconnect(context, state, "Kraken instrument snapshot deadline exceeded")

    StabilityIntervalElapsed, Ready(_, _) ->
      State(
        ..state,
        retry_delay_ms: context.config.retry_base_ms,
        phase_timer: None,
      )

    ReconnectDelayElapsed, WaitingToReconnect -> {
      let generation = state.generation + 1
      let worker = start_worker(context, state.self, generation)

      State(..state, generation:, phase: Connecting(worker))
    }

    TickerSendReady(wait_id), Ready(_, _) -> {
      let requests = state.ticker_requests
      case requests.gate {
        WaitingToSend(current_wait_id, _, _) if current_wait_id == wait_id ->
          State(
            ..state,
            ticker_requests: TickerRequests(..requests, gate: SendReady),
          )
          |> send_ticker_changes(context, _)
        _ -> state
      }
    }

    TickerAcknowledgmentDeadline(req_id), Ready(_, _) -> {
      use <- bool.guard(
        !dict.has_key(state.ticker_requests.pending, req_id),
        state,
      )

      disconnect(
        context,
        state,
        "Kraken ticker acknowledgment deadline exceeded for request "
          <> int.to_string(req_id),
      )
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
    InstrumentSnapshot(instruments), Discovering(worker, socket) -> {
      let symbols = list.fold(instruments, set.new(), apply_instrument)
      finish_discovery(context, replace_pairs(state, symbols), worker, socket)
    }

    InstrumentSnapshot(instruments), Ready(_, _) ->
      replace_pairs(state, list.fold(instruments, set.new(), apply_instrument))
      |> send_ticker_changes(context, _)

    InstrumentUpdate(instruments), Ready(_, _) -> {
      let current = option.unwrap(state.supported_symbols, set.new())
      replace_pairs(state, list.fold(instruments, current, apply_instrument))
      |> send_ticker_changes(context, _)
    }

    TickerAcknowledged(method, symbol, req_id), Ready(_, _) ->
      settle_ticker_reply(context, state, method, req_id, Some(symbol), Ok(Nil))

    SubscriptionRejected(method, Some(req_id), symbol, reason), Ready(_, _) ->
      settle_ticker_reply(context, state, method, req_id, symbol, Error(reason))

    TickerResponse(symbol, price, timestamp), Ready(_, _) -> {
      case supports(state, symbol), dict.get(state.subscriptions, symbol) {
        True, Ok(TickerSubscription(count, Confirmed)) if count > 0 ->
          price_store.insert(state.price_store, symbol, price, timestamp)
        _, _ -> Nil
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
      context.config.connect_timeout_ms,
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
  state: State,
  config: Config,
  worker: Worker,
  socket: connection.Socket,
) -> State {
  connection.send(socket, KrakenRequest(request.Subscribe, Instruments, None))

  let discovery =
    schedule_event(state, config.discovery_timeout_ms, DiscoveryDeadlineReached)

  State(
    ..state,
    phase: Discovering(worker, socket),
    phase_timer: Some(discovery),
  )
}

/// Marks the connection ready after its first instrument snapshot is applied.
/// Requests tickers for supported pairs with client interest, cancels the
/// snapshot deadline, and starts the stability timer for resetting retry backoff.
fn finish_discovery(
  context: Context,
  state: State,
  worker: Worker,
  socket: connection.Socket,
) -> State {
  let state = State(..state, phase: Ready(worker, socket))
  let #(replay_symbols, _) = ticker_changes(state)

  cancel_timer(state.phase_timer)

  let stability_timer =
    schedule_event(
      state,
      context.config.stable_connection_ms,
      StabilityIntervalElapsed,
    )

  let downtime_ms = case state.disconnected_at {
    Some(started) -> time.monotonic_time_ms() - started
    None -> 0
  }
  context.logger
  |> logger.with("generation", int.to_string(state.generation))
  |> logger.with("downtime_ms", int.to_string(downtime_ms))
  |> logger.with("restored_symbols", int.to_string(list.length(replay_symbols)))
  |> logger.info("Kraken connection ready")

  State(..state, disconnected_at: None, phase_timer: Some(stability_timer))
  |> send_ticker_changes(context, _)
}

/// Begins recovery after a connection failure, ignoring repeated calls while
/// stopping or waiting to reconnect. Cancels the phase timer, logs the failure,
/// requests worker termination, and enters `Stopping` until the worker exits.
/// Preserves cached prices and the start of the current outage, and marks all
/// remaining subscriptions as idle for replay on the next connection.
/// The worker's exit notification schedules the retry.
fn disconnect(context: Context, state: State, reason: String) -> State {
  case state.phase {
    Stopping(_) | WaitingToReconnect -> state

    Connecting(worker) | Discovering(worker, _) | Ready(worker, _) -> {
      cancel_timer(state.phase_timer)
      cancel_ticker_send(state.ticker_requests.gate)
      dict.each(state.ticker_requests.pending, fn(_, batch) {
        cancel_timer(Some(batch.deadline))
      })

      context.logger
      |> logger.with("generation", int.to_string(state.generation))
      |> logger.with("reason", reason)
      |> logger.warning("Kraken connection lost")

      process.kill(worker.pid)

      let disconnected_at =
        state.disconnected_at
        |> option.lazy_or(fn() { Some(time.monotonic_time_ms()) })

      let subscriptions =
        state.subscriptions
        |> dict.filter(fn(_, subscription) { subscription.reference_count > 0 })
        |> dict.map_values(fn(_, subscription) {
          TickerSubscription(..subscription, status: Idle)
        })

      State(
        ..state,
        phase: Stopping(worker),
        phase_timer: None,
        disconnected_at:,
        subscriptions:,
        ticker_requests: new_ticker_requests(context.config),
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
  let _ = schedule_event(state, delay, ReconnectDelayElapsed)

  context.logger
  |> logger.with("generation", int.to_string(state.generation))
  |> logger.with("delay_ms", int.to_string(delay))
  |> logger.warning("Retrying Kraken connection")

  State(
    ..state,
    phase: WaitingToReconnect,
    retry_delay_ms: int.min(
      state.retry_delay_ms * 2,
      context.config.retry_max_ms,
    ),
  )
}

/// Publishes the first pair registry and subsequent membership changes.
/// Evicts cached prices for removed pairs before changing published membership.
/// Interest survives pair removal. A relisted pair can be subscribed again
/// even if Kraken declined a previous request for it.
fn replace_pairs(state: State, symbols: Set(String)) -> State {
  // Metadata-only updates leave membership alone.
  use <- bool.guard(state.supported_symbols == Some(symbols), state)

  let previous = option.unwrap(state.supported_symbols, set.new())
  let added = set.difference(symbols, previous)
  let removed = set.difference(previous, symbols)

  // Readers can still see removed symbols until membership is updated.
  set.each(removed, price_store.delete_price(state.price_store, _))

  let state =
    update_ticker_status(state, added, fn(status) {
      case status {
        Declined -> Idle
        Subscribing(_) -> Subscribing(relisted: True)
        _ -> status
      }
    })

  pair_store.apply_changes(state.pair_store, added:, removed:)
  State(..state, supported_symbols: Some(symbols))
}

/// Applies one pair from a snapshot or update to the set of supported symbols.
/// Removes the pair for `delisted` and includes it for every other status.
fn apply_instrument(symbols: Set(String), pair: InstrumentPair) -> Set(String) {
  case pair.status {
    "delisted" -> set.delete(symbols, pair.symbol)
    _ -> set.insert(symbols, pair.symbol)
  }
}

/// Checks whether a symbol belongs to the latest known pair registry.
/// Returns `False` before the first snapshot.
fn supports(state: State, symbol: String) -> Bool {
  case state.supported_symbols {
    Some(symbols) -> set.contains(symbols, symbol)
    None -> False
  }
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

  let state = State(..state, owned_interests:)
  let state =
    set.fold(set.difference(symbols, previous_symbols), state, add_interest)
  set.fold(set.difference(previous_symbols, symbols), state, remove_interest)
}

/// Counts a subscriber's interest even if the pair was delisted between lookup
/// and `Subscribe`, so its matching `Unsubscribe` removes that same interest.
fn add_interest(state: State, symbol: String) -> State {
  let subscriptions =
    dict.upsert(state.subscriptions, symbol, fn(subscription) {
      case subscription {
        Some(TickerSubscription(count, status)) ->
          TickerSubscription(count + 1, status)
        None -> TickerSubscription(1, Idle)
      }
    })

  State(..state, subscriptions:)
}

fn remove_interest(state: State, symbol: String) -> State {
  case dict.get(state.subscriptions, symbol) {
    Ok(TickerSubscription(count, status)) if count > 0 ->
      put_subscription(state, symbol, TickerSubscription(count - 1, status))
    _ -> state
  }
}

fn put_subscription(
  state: State,
  symbol: String,
  subscription: TickerSubscription,
) -> State {
  let subscriptions = case subscription {
    TickerSubscription(0, Idle) | TickerSubscription(0, Declined) ->
      dict.delete(state.subscriptions, symbol)
    _ -> dict.insert(state.subscriptions, symbol, subscription)
  }
  State(..state, subscriptions:)
}

fn new_ticker_requests(config: Config) -> TickerRequests {
  TickerRequests(dict.new(), SendReady, config.ticker_cooldown_base_ms, None)
}

/// Compares current eligible interest with Kraken's last confirmed state.
/// An in-flight operation settles before another can be sent for that symbol.
fn ticker_changes(state: State) -> #(List(String), List(String)) {
  dict.fold(state.subscriptions, #([], []), fn(changes, symbol, subscription) {
    let #(adds, removes) = changes
    let wanted = subscription.reference_count > 0 && supports(state, symbol)
    case subscription.status, wanted {
      Idle, True -> #([symbol, ..adds], removes)
      Confirmed, False -> #(adds, [symbol, ..removes])
      _, _ -> changes
    }
  })
}

fn send_ticker_changes(context: Context, state: State) -> State {
  case state.phase, state.ticker_requests.gate {
    Ready(_, socket), SendReady -> {
      case ticker_changes(state) {
        #([], []) -> state
        #([], removes) ->
          send_ticker_batch(
            context,
            state,
            socket,
            request.Unsubscribe,
            removes,
          )
        #(adds, _) ->
          send_ticker_batch(context, state, socket, request.Subscribe, adds)
      }
    }
    _, _ -> state
  }
}

fn send_ticker_batch(
  context: Context,
  state: State,
  socket: connection.Socket,
  method: Method,
  symbols: List(String),
) -> State {
  let req_id = state.next_request_id
  let symbols = list.sort(symbols, string.compare)
  connection.send(socket, KrakenRequest(method, Tickers(symbols), Some(req_id)))

  let deadline =
    schedule_event(
      state,
      context.config.ticker_ack_timeout_ms,
      TickerAcknowledgmentDeadline(req_id),
    )
  let status = case method {
    request.Subscribe -> Subscribing(relisted: False)
    request.Unsubscribe -> Unsubscribing
  }
  let awaiting = set.from_list(symbols)
  let state = update_ticker_status(state, awaiting, fn(_) { status })
  let requests = state.ticker_requests

  State(
    ..state,
    next_request_id: req_id + 1,
    ticker_requests: TickerRequests(
      ..requests,
      pending: dict.insert(
        requests.pending,
        req_id,
        TickerBatch(method:, awaiting:, deadline:, failed: False),
      ),
    ),
  )
  |> wait_for_ticker_send(context.config.ticker_send_interval_ms, False)
}

fn update_ticker_status(
  state: State,
  symbols: Set(String),
  update: fn(TickerStatus) -> TickerStatus,
) -> State {
  set.fold(symbols, state, fn(state, symbol) {
    case dict.get(state.subscriptions, symbol) {
      Ok(subscription) ->
        put_subscription(
          state,
          symbol,
          TickerSubscription(
            ..subscription,
            status: update(subscription.status),
          ),
        )
      Error(Nil) -> state
    }
  })
}

/// Resolves only the matching members of the batch. A failure without a
/// symbol applies to the portion that has not yet received a reply.
fn settle_ticker_reply(
  context: Context,
  state: State,
  method: Method,
  req_id: Int,
  symbol: Option(String),
  reply: Result(Nil, Rejection),
) -> State {
  let requests = state.ticker_requests
  case dict.get(requests.pending, req_id) {
    Ok(batch) if batch.method == method -> {
      let affected = case symbol {
        Some(symbol) ->
          set.intersection(batch.awaiting, set.from_list([symbol]))
        None -> batch.awaiting
      }
      use <- bool.guard(set.is_empty(affected), state)

      let failed = case reply {
        Error(RateLimited) | Error(OtherRejection(_)) -> True
        _ -> batch.failed
      }

      let state =
        record_ticker_reply(
          context.config,
          state,
          req_id,
          TickerBatch(
            ..batch,
            awaiting: set.difference(batch.awaiting, affected),
            failed:,
          ),
        )
      let state =
        update_ticker_status(state, affected, fn(status) {
          case method, reply, status {
            request.Subscribe, Ok(Nil), _ -> Confirmed
            request.Subscribe, Error(RateLimited), _
            | request.Subscribe, Error(_), Subscribing(relisted: True)
            -> Idle
            request.Subscribe, Error(_), _ -> Declined
            request.Unsubscribe, Ok(Nil), _
            | request.Unsubscribe, Error(AlreadyUnsubscribed), _
            -> Idle
            request.Unsubscribe, Error(_), _ -> Confirmed
          }
        })

      case reply {
        Ok(Nil) | Error(AlreadyUnsubscribed) ->
          send_ticker_changes(context, state)
        Error(RateLimited) ->
          begin_ticker_cooldown(
            context,
            state,
            method,
            req_id,
            set.size(affected),
          )
        Error(OtherRejection(reason)) -> {
          context.logger
          |> logger.with("generation", int.to_string(state.generation))
          |> logger.with("operation", string.inspect(method))
          |> logger.with("request_id", int.to_string(req_id))
          |> logger.with("affected_symbols", int.to_string(set.size(affected)))
          |> logger.with("reason", reason)
          |> logger.warning("Kraken rejected ticker request")

          let #(_, removals) = ticker_changes(state)
          let affected_ticker_needs_removal =
            list.any(removals, set.contains(affected, _))

          case method == request.Unsubscribe && affected_ticker_needs_removal {
            True ->
              disconnect(
                context,
                state,
                "Kraken rejected a required ticker unsubscribe: " <> reason,
              )
            False -> send_ticker_changes(context, state)
          }
        }
      }
    }
    _ -> state
  }
}

fn record_ticker_reply(
  config: Config,
  state: State,
  req_id: Int,
  batch: TickerBatch,
) -> State {
  let requests = state.ticker_requests
  let requests = case set.is_empty(batch.awaiting) {
    True -> {
      cancel_timer(Some(batch.deadline))
      let requests =
        TickerRequests(
          ..requests,
          pending: dict.delete(requests.pending, req_id),
        )
      case requests.retry_from {
        Some(first_retry) if req_id >= first_retry && !batch.failed ->
          TickerRequests(
            ..requests,
            next_cooldown_ms: config.ticker_cooldown_base_ms,
            retry_from: None,
          )
        _ -> requests
      }
    }
    False ->
      TickerRequests(
        ..requests,
        pending: dict.insert(requests.pending, req_id, batch),
      )
  }
  State(..state, ticker_requests: requests)
}

fn begin_ticker_cooldown(
  context: Context,
  state: State,
  method: Method,
  req_id: Int,
  affected: Int,
) -> State {
  let requests = state.ticker_requests
  case requests.gate {
    WaitingToSend(_, _, True) -> state
    _ -> {
      let delay = requests.next_cooldown_ms
      context.logger
      |> logger.with("generation", int.to_string(state.generation))
      |> logger.with("operation", string.inspect(method))
      |> logger.with("request_id", int.to_string(req_id))
      |> logger.with("affected_symbols", int.to_string(affected))
      |> logger.with("retry_delay_ms", int.to_string(delay))
      |> logger.warning("Kraken ticker message rate exceeded")

      State(
        ..state,
        ticker_requests: TickerRequests(
          ..requests,
          next_cooldown_ms: int.min(
            delay * 2,
            context.config.ticker_cooldown_max_ms,
          ),
          retry_from: Some(state.next_request_id),
        ),
      )
      |> wait_for_ticker_send(delay, True)
    }
  }
}

fn wait_for_ticker_send(
  state: State,
  delay_ms: Int,
  cooling_down: Bool,
) -> State {
  let requests = state.ticker_requests
  cancel_ticker_send(requests.gate)
  let wait_id = reference.new()
  let timer = schedule_event(state, delay_ms, TickerSendReady(wait_id))
  State(
    ..state,
    ticker_requests: TickerRequests(
      ..requests,
      gate: WaitingToSend(wait_id, timer, cooling_down),
    ),
  )
}

fn cancel_ticker_send(gate: TickerSendGate) -> Nil {
  case gate {
    SendReady -> Nil
    WaitingToSend(_, timer, _) -> cancel_timer(Some(timer))
  }
}

/// Enqueues an event after `delay_ms` milliseconds, tagged with the current
/// connection attempt number. Events from an earlier attempt are ignored by
/// `handle_message`, even if already queued when their timer is cancelled.
/// Returns the timer handle so the caller can cancel it when needed.
fn schedule_event(state: State, delay_ms: Int, event: Event) -> Timer {
  process.send_after(
    state.self,
    delay_ms,
    GenerationEvent(state.generation, event),
  )
}

fn cancel_timer(timer: Option(Timer)) -> Nil {
  case timer {
    Some(timer) -> {
      let _ = process.cancel_timer(timer)
      Nil
    }
    None -> Nil
  }
}
