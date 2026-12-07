//// Owns the optional market feed outside the converter's process tree.

import gleam/bool
import gleam/erlang/atom
import gleam/erlang/process.{
  type ExitMessage, type Monitor, type Pid, type Selector, type Subject,
  ExitMessage,
}
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/otp/supervision.{Temporary}
import gleam/result
import gleam/string
import server/integrations/kraken/client.{type KrakenClient}
import server/market_catalog.{type Entry, type MarketCatalog}
import server/market_feed/publisher.{type Publisher}
import server/utils/logger.{type Logger}
import server/utils/single_value_store.{type SingleValueStore, Public}
import server/utils/time

/// Wait before the first retry or after the backoff resets.
const initial_retry_delay_ms = 1000

/// Caps exponential backoff. An owner or pair running for at least this long
/// resets the backoff to `initial_retry_delay_ms`.
const max_retry_delay_ms = 30_000

/// A handle to the feed that outlives its owner and each worker pair.
pub opaque type MarketFeed {
  MarketFeed(caller: Pid, publisher_store: SingleValueStore(PublisherState))
}

type PublisherState {
  /// Available to the catalog starter while the supervisor starts the pair.
  Starting(Publisher)
  /// The pair to check when admitting new WebSocket connections.
  Running(owner: Pid, publisher: Publisher, catalog_pid: Pid)
  /// Withdrawn while the supervisor shuts down the pair.
  ShuttingDown
}

/// Events the caller waits for while the coordinator initializes the store.
type Startup {
  /// The startup reply carries the feed handle or an error.
  Started(Result(MarketFeed, String))

  /// The coordinator's monitor reported an exit. The caller checks for a queued
  /// startup reply before reporting the exit as a startup failure.
  CoordinatorExited(process.Down)
}

/// Exit events received by the feed owner while supervising a worker pair.
type Exit {
  /// The application caller or recovery coordinator exited.
  CallerExited

  /// A linked process exited. The owner checks its PID against the active
  /// pair supervisor before handling the exit.
  SupervisorExited(ExitMessage)
}

/// Starts a catalog with a callback that publishes its entries to the feed.
type CatalogStarter =
  fn(fn(List(Entry)) -> Nil) ->
    Result(actor.Started(MarketCatalog), market_catalog.StartError)

/// Sends `Nil` to the retry subject after the delay in milliseconds and
/// returns a function that cancels the pending send.
type RetryScheduler =
  fn(Int, Subject(Nil)) -> fn() -> Nil

/// Registers a pair supervisor with the coordinator before its workers start.
type PairRegistration {
  PairRegistration(
    /// The feed owner that started the pair supervisor.
    owner: Pid,
    /// The pair supervisor the coordinator must monitor before accepting.
    supervisor: Pid,
    /// Receives `True` if the coordinator accepts or `False` if it rejects.
    reply: Subject(Bool),
  )
}

/// Tracks a pair supervisor so recovery can wait for its exit.
type PairMonitor {
  PairMonitor(
    /// The registered pair supervisor's PID.
    pid: Pid,
    /// The monitor that reports when the supervisor exits.
    monitor: Monitor,
  )
}

/// Configuration and handles shared across feed owner restarts.
type Recovery {
  Recovery(
    /// The feed handle and publication store that survive owner exit.
    feed: MarketFeed,
    /// Watches the application caller so recovery stops on shutdown.
    caller_monitor: Monitor,
    /// Receives requests from pair supervisors before they start workers.
    registrations: Subject(PairRegistration),
    /// Records owner exits and retry activity.
    logger: Logger,
    /// Starts a catalog for each new worker pair.
    start_catalog: CatalogStarter,
    /// Schedules the next owner attempt after backoff.
    schedule_retry: RetryScheduler,
  )
}

/// Events the coordinator handles while monitoring a feed owner.
type RecoveryEvent {
  /// A pair supervisor asks to be monitored before starting its workers.
  RegisterPair(PairRegistration)

  /// The application caller exited, so recovery must stop.
  CallerDown

  /// The active owner exited. The coordinator waits for its pair before retrying.
  OwnerDown(process.ExitReason)

  /// The registered pair supervisor exited.
  PairDown
}

/// Messages handled while the coordinator waits for an exit or a retry.
type RecoveryWait(a) {
  /// A pair registration request that the coordinator rejects during the wait.
  LateRegistration(PairRegistration)

  /// The event that ends the wait.
  Received(a)
}

/// Starts one publisher and catalog using the application's Kraken session.
/// Returns a feed handle while the owner starts the pair in the background.
/// An explicit refresh interval must be positive. Invalid intervals return an
/// error before the feed starts.
/// The owner retries failed pairs and the coordinator retries failed owners.
/// The feed shuts down when the calling process exits.
pub fn start(
  kraken: KrakenClient,
  api_key: String,
  logger: Logger,
  refresh_interval_ms: Option(Int),
) -> Result(MarketFeed, String) {
  case refresh_interval_ms {
    Some(interval) if interval <= 0 ->
      Error("Market catalog refresh interval must be a positive integer")
    _ ->
      start_with_catalog(logger, market_catalog.start_with_listener(
        kraken,
        api_key,
        logger,
        refresh_interval_ms,
        _,
      ))
  }
}

/// Starts the feed with a catalog factory for local provider fixtures.
@internal
pub fn start_with_catalog(
  logger: Logger,
  start_catalog: CatalogStarter,
) -> Result(MarketFeed, String) {
  start_with_retry_scheduler(logger, start_catalog, schedule_retry)
}

/// Starts the feed with an injectable timer for owner retries.
@internal
pub fn start_with_retry_scheduler(
  logger: Logger,
  start_catalog: CatalogStarter,
  schedule_retry: RetryScheduler,
) -> Result(MarketFeed, String) {
  let caller = process.self()
  let startup_reply = process.new_subject()
  let coordinator =
    process.spawn_unlinked(fn() {
      case
        coordinate(caller, startup_reply, logger, start_catalog, schedule_retry)
      {
        Ok(Nil) -> Nil
        Error(reason) -> process.send(startup_reply, Error(reason))
      }
    })

  let monitor = process.monitor(coordinator)
  let selector =
    process.new_selector()
    |> process.select_map(startup_reply, Started)
    |> process.select_specific_monitor(monitor, CoordinatorExited)

  let result = case process.selector_receive(selector, 3000) {
    Ok(Started(result)) -> result
    Ok(CoordinatorExited(down)) ->
      // A fast startup failure may have sent a result before monitoring began.
      case process.receive(startup_reply, 0) {
        Ok(result) -> result
        Error(Nil) ->
          Error(
            "Market feed coordinator exited during startup: "
            <> string.inspect(down),
          )
      }
    Error(Nil) -> {
      process.kill(coordinator)
      Error("Market feed startup timed out")
    }
  }

  process.demonitor_process(monitor)
  result
}

/// Looks up the current publisher while the caller, owner, and workers are
/// alive. A returned publisher still needs a snapshot to serve.
pub fn current_publisher(feed: MarketFeed) -> Option(Publisher) {
  case single_value_store.read(feed.publisher_store) {
    Ok(Some(Running(owner, current, catalog_pid))) ->
      case
        process.is_alive(feed.caller)
        && process.is_alive(owner)
        && process.is_alive(publisher.process_id(current))
        && process.is_alive(catalog_pid)
      {
        True -> Some(current)
        False -> None
      }
    _ -> None
  }
}

fn coordinate(
  caller: Pid,
  startup_reply: Subject(Result(MarketFeed, String)),
  logger: Logger,
  start_catalog: CatalogStarter,
  schedule_retry: RetryScheduler,
) -> Result(Nil, String) {
  let caller_monitor = process.monitor(caller)

  // Child callbacks can finish while the owner dies. Keep their handoff store
  // alive until the coordinator has drained the pair.
  use publisher_store <- result.try(single_value_store.new(Public))
  let feed = MarketFeed(caller:, publisher_store:)
  process.send(startup_reply, Ok(feed))

  recover_owner(
    Recovery(
      feed:,
      caller_monitor:,
      registrations: process.new_subject(),
      logger: logger.with_source(logger, "market_feed"),
      start_catalog:,
      schedule_retry:,
    ),
    initial_retry_delay_ms,
  )

  Ok(Nil)
}

fn recover_owner(recovery: Recovery, retry_delay_ms: Int) -> Nil {
  use <- bool.guard(!process.is_alive(recovery.feed.caller), Nil)

  let coordinator = process.self()
  let started_at = time.monotonic_time_ms()
  let owner = process.spawn_unlinked(fn() { run_owner(recovery, coordinator) })
  let owner_monitor = process.monitor(owner)

  case watch_owner(recovery, owner, owner_monitor, None) {
    Some(#(reason, stopped_at)) -> {
      use <- bool.guard(!process.is_alive(recovery.feed.caller), Nil)

      let delay = retry_delay(stopped_at - started_at, retry_delay_ms)
      recovery.logger
      |> logger.with("reason", string.inspect(reason))
      |> logger.with("retry_delay_ms", int.to_string(delay))
      |> logger.error("Market feed owner exited. Retrying")

      let retry = process.new_subject()
      let cancel_retry = recovery.schedule_retry(delay, retry)
      let retry_owner =
        process.new_selector()
        |> process.select_map(retry, fn(_) { True })
        |> process.select_specific_monitor(recovery.caller_monitor, fn(_) {
          False
        })
        |> wait_rejecting_registrations(recovery.registrations)
      case retry_owner {
        True -> recover_owner(recovery, next_retry_delay(delay))
        False -> cancel_retry()
      }
    }
    None -> Nil
  }
}

fn watch_owner(
  recovery: Recovery,
  owner: Pid,
  owner_monitor: Monitor,
  pair: Option(PairMonitor),
) -> Option(#(process.ExitReason, Int)) {
  let selector = {
    let selector =
      process.new_selector()
      |> process.select_map(recovery.registrations, RegisterPair)
      |> process.select_specific_monitor(recovery.caller_monitor, fn(_) {
        CallerDown
      })
      |> process.select_specific_monitor(owner_monitor, fn(down) {
        OwnerDown(down.reason)
      })

    case pair {
      Some(pair) ->
        process.select_specific_monitor(selector, pair.monitor, fn(_) {
          PairDown
        })
      None -> selector
    }
  }

  case process.selector_receive_forever(selector) {
    RegisterPair(registration) -> {
      let pair = register_pair(recovery.feed.caller, owner, pair, registration)
      watch_owner(recovery, owner, owner_monitor, pair)
    }
    PairDown -> watch_owner(recovery, owner, owner_monitor, None)
    OwnerDown(reason) -> {
      let stopped_at = time.monotonic_time_ms()
      single_value_store.write(recovery.feed.publisher_store, ShuttingDown)
      drain_pair(recovery.registrations, pair)
      Some(#(reason, stopped_at))
    }
    CallerDown -> {
      single_value_store.write(recovery.feed.publisher_store, ShuttingDown)
      // The owner also monitors the caller and shuts its pair down in order.
      wait_for_exit(recovery.registrations, owner_monitor)
      drain_pair(recovery.registrations, pair)
      None
    }
  }
}

fn register_pair(
  caller: Pid,
  owner: Pid,
  pair: Option(PairMonitor),
  registration: PairRegistration,
) -> Option(PairMonitor) {
  let previous_pair_exited = case pair {
    Some(previous) -> !process.is_alive(previous.pid)
    None -> True
  }
  case
    registration.owner == owner
    && process.is_alive(owner)
    && process.is_alive(caller)
    && previous_pair_exited
  {
    True -> {
      // The old supervisor may have exited before its DOWN was selected.
      let _ =
        option.map(pair, fn(pair) { process.demonitor_process(pair.monitor) })
      let monitor = process.monitor(registration.supervisor)
      process.send(registration.reply, True)
      Some(PairMonitor(registration.supervisor, monitor))
    }
    False -> {
      process.send(registration.reply, False)
      pair
    }
  }
}

fn drain_pair(
  registrations: Subject(PairRegistration),
  pair: Option(PairMonitor),
) -> Nil {
  case pair {
    Some(pair) -> wait_for_exit(registrations, pair.monitor)
    None -> Nil
  }
}

fn wait_for_exit(
  registrations: Subject(PairRegistration),
  monitor: Monitor,
) -> Nil {
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> wait_rejecting_registrations(registrations)
}

fn wait_rejecting_registrations(
  selector: Selector(value),
  registrations: Subject(PairRegistration),
) -> value {
  let event =
    selector
    |> process.map_selector(Received)
    |> process.select_map(registrations, LateRegistration)
    |> process.selector_receive_forever

  case event {
    LateRegistration(registration) -> {
      process.send(registration.reply, False)
      wait_rejecting_registrations(selector, registrations)
    }
    Received(value) -> value
  }
}

fn schedule_retry(delay: Int, retry: Subject(Nil)) -> fn() -> Nil {
  let timer = process.send_after(retry, delay, Nil)
  fn() {
    let _ = process.cancel_timer(timer)
    Nil
  }
}

fn retry_delay(elapsed_ms: Int, delay_ms: Int) -> Int {
  case elapsed_ms >= max_retry_delay_ms {
    True -> initial_retry_delay_ms
    False -> delay_ms
  }
}

fn next_retry_delay(delay: Int) -> Int {
  int.min(delay * 2, max_retry_delay_ms)
}

fn run_owner(recovery: Recovery, coordinator: Pid) -> Nil {
  process.trap_exits(True)
  let caller_monitor = process.monitor(recovery.feed.caller)
  let coordinator_monitor = process.monitor(coordinator)
  let caller_exit =
    process.new_selector()
    |> process.select_specific_monitor(caller_monitor, fn(_) { CallerExited })
    |> process.select_specific_monitor(coordinator_monitor, fn(_) {
      CallerExited
    })
  supervise(recovery, caller_exit, initial_retry_delay_ms)
}

/// Runs one supervisor per pair. Startup failures and supervisor exits trigger
/// backoff before the next attempt. Caller exit shuts down the supervisor.
fn supervise(
  recovery: Recovery,
  caller_exit: Selector(Exit),
  retry_delay_ms: Int,
) -> Nil {
  use <- bool.guard(result.is_ok(process.selector_receive(caller_exit, 0)), Nil)

  let pair_started = process.new_subject()
  let supervisor = pair_supervisor(recovery, process.self(), pair_started)
  let started_at = time.monotonic_time_ms()
  let failure = case static_supervisor.start(supervisor) {
    Ok(started) -> {
      // A successful supervisor start has completed both child callbacks.
      let #(current, catalog_pid) = process.receive_forever(pair_started)
      let supervisor_exit =
        process.new_selector()
        |> process.select_trapped_exits(SupervisorExited)

      let exit = case process.selector_receive(caller_exit, 0) {
        Ok(exit) -> exit
        Error(Nil) -> {
          single_value_store.write(
            recovery.feed.publisher_store,
            Running(owner: process.self(), publisher: current, catalog_pid:),
          )
          caller_exit
          |> process.merge_selector(supervisor_exit)
          |> await_exit(started.pid)
        }
      }

      case exit {
        CallerExited -> {
          process.send_abnormal_exit(started.pid, atom.create("shutdown"))
          let _ = await_exit(supervisor_exit, started.pid)
          None
        }
        SupervisorExited(exit) -> Some(string.inspect(exit.reason))
      }
    }
    Error(error) -> Some(string.inspect(error))
  }

  case failure {
    Some(reason) -> {
      use <- bool.guard(
        result.is_ok(process.selector_receive(caller_exit, 0)),
        Nil,
      )
      recovery.logger
      |> logger.with("reason", reason)
      |> logger.error("Market feed supervisor failed. Retrying")

      let delay =
        retry_delay(time.monotonic_time_ms() - started_at, retry_delay_ms)
      case process.selector_receive(caller_exit, delay) {
        Ok(_) -> Nil
        Error(Nil) -> supervise(recovery, caller_exit, next_retry_delay(delay))
      }
    }
    None -> Nil
  }
}

fn pair_supervisor(
  recovery: Recovery,
  owner: Pid,
  pair_started: Subject(#(Publisher, Pid)),
) -> static_supervisor.Builder {
  let publisher_child =
    supervision.worker(fn() {
      let reply = process.new_subject()
      process.send(
        recovery.registrations,
        PairRegistration(owner, process.self(), reply),
      )
      use <- bool.guard(
        process.receive(reply, 1000) != Ok(True),
        Error(actor.InitFailed("Market feed pair registration failed")),
      )

      use started <- result.try(publisher.start())
      single_value_store.write(
        recovery.feed.publisher_store,
        Starting(started.data),
      )
      Ok(started)
    })
    |> supervision.restart(Temporary)
    |> supervision.significant(True)

  let catalog_child =
    supervision.worker(fn() {
      case single_value_store.read(recovery.feed.publisher_store) {
        Ok(Some(Starting(current))) -> {
          let start_catalog = recovery.start_catalog
          use started <- result.try(
            start_catalog(publisher.publish(current, _))
            |> result.map_error(fn(error) {
              actor.InitFailed(
                "Market catalog startup failed\n" <> string.inspect(error),
              )
            }),
          )
          process.send(pair_started, #(current, started.pid))
          Ok(started)
        }
        _ -> Error(actor.InitFailed("Market publisher unavailable"))
      }
    })
    |> supervision.restart(Temporary)
    |> supervision.significant(True)

  // Start the publisher first so the catalog captures its handle. Either
  // worker exiting shuts down the pair so the owner can apply backoff.
  static_supervisor.new(static_supervisor.OneForOne)
  |> static_supervisor.auto_shutdown(static_supervisor.AnySignificant)
  |> static_supervisor.add(publisher_child)
  |> static_supervisor.add(catalog_child)
}

fn await_exit(exits: Selector(Exit), supervisor_pid: Pid) -> Exit {
  case process.selector_receive_forever(exits) {
    SupervisorExited(ExitMessage(pid, _)) if pid != supervisor_pid ->
      await_exit(exits, supervisor_pid)
    exit -> exit
  }
}
