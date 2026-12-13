//// Owns the optional market feed and its OTP supervision subtree.
////
//// - `OptionalFeedSupervisor` (`OneForAll`) isolates feed startup and restart
////   budgets from sibling services (such as Mist). It supervises `FeedFactory`
////   and a `Transient` `FeedLauncher` that waits for any draining feed subtree
////   before launching `MarketFeedSupervisor` asynchronously and logs if its
////   restart budget is exhausted.
//// - `MarketFeedSupervisor` (`OneForAll`, `intensity: 3, period: 60`)
////   supervises `PairFactory` and `FeedWorker`. `PairFactory` runs each
////   `PairSupervisor` as `Temporary` and `FeedWorker` waits for any draining
////   pair before starting a replacement, so old publisher/catalog pairs always
////   drain completely before any replacement starts—even after a factory crash.
////   On shutdown, OTP stops `FeedWorker` first (deleting its ETS store
////   immediately so `/ws/market` returns 503) and then drains `PairFactory`
////   while Kraken is still alive.
//// - `FeedWorker` owns the named `Protected` publisher lookup store and retries
////   failed `PairSupervisor` (`OneForOne`, `AnySignificant`) instances via
////   `PairFactory` with 1–30s exponential backoff.

import gleam/bool
import gleam/erlang/process.{
  type ExitMessage, type Monitor, type Name, type Pid, type Subject, ExitMessage,
}
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/factory_supervisor as factory
import gleam/otp/static_supervisor.{
  type Supervisor, AnySignificant, OneForAll, OneForOne,
}
import gleam/otp/supervision.{
  type ChildSpecification, Permanent, Temporary, Transient,
}
import gleam/result
import gleam/string
import server/integrations/kraken/client.{type KrakenClient}
import server/market_catalog.{type Entry}
import server/market_feed/publisher.{type Publisher}
import server/utils/logger.{type Logger}
import server/utils/single_value_store.{type SingleValueStore, Protected, Public}
import server/utils/time

/// Wait before the first pair retry or after backoff resets.
const initial_retry_delay_ms = 1000

/// Caps exponential backoff. A pair running for at least this long resets
/// the backoff to `initial_retry_delay_ms`.
const max_retry_delay_ms = 30_000

/// Restart intensity for the feed worker supervisor.
const default_worker_restart_intensity = 3

/// Restart period in seconds for the feed worker supervisor.
const default_worker_restart_period_s = 60

/// Shutdown timeout for `PairSupervisor` under `PairFactory`, exceeding
/// sequential teardown of `MarketCatalog` (5s) and `Publisher` (5s).
const pair_shutdown_timeout_ms = 12_000

/// Internal sentinel returned by `start_pair_supervisor` when a previous
/// pair is still draining and holds a pair registration name.
const pair_draining_error = "Previous market feed pair is still draining"

/// Pre-allocated names for the market feed supervision subtree.
/// Allocate once at application startup and reuse across supervisor restarts
/// to avoid creating new Erlang atoms on restart.
pub opaque type Names {
  Names(
    publisher: single_value_store.Name(PublisherState),
    feed_factory: Name(factory.Message(Nil, Supervisor)),
    pair_factory: Name(factory.Message(Pid, PairHandle)),
    worker: Name(WorkerMessage),
    pair_supervisor: Name(Nil),
    pair_catalog: Name(Nil),
  )
}

/// Allocates the names used by the market feed supervision subtree.
pub fn new_names() -> Names {
  Names(
    publisher: single_value_store.new_name("market_feed_publisher"),
    feed_factory: process.new_name("market_feed_factory"),
    pair_factory: process.new_name("market_feed_pair_factory"),
    worker: process.new_name("market_feed_worker"),
    pair_supervisor: process.new_name("market_feed_pair_supervisor"),
    pair_catalog: process.new_name("market_feed_pair_catalog"),
  )
}

/// A handle to the market feed lookup that survives worker restarts, supervisor
/// budget exhaustion, and shared-service rebuilds.
pub opaque type MarketFeed {
  MarketFeed(store: SingleValueStore(PublisherState))
}

type PublisherState {
  /// The active pair checked when admitting new WebSocket connections.
  Running(worker: Pid, publisher: Publisher, catalog_pid: Pid)
  /// No live pair is ready while `worker` owns the store.
  Unavailable(worker: Pid)
}

type PairHandle {
  PairHandle(publisher: Publisher, catalog_pid: Pid)
}

type PairStartEvent {
  PairReady(PairHandle)
  PairDraining
}

/// Configuration for the supervised market feed subtree.
@internal
pub type Config {
  Config(
    /// Starts a catalog registered under the supplied process name, with a
    /// callback that publishes its entries to the feed.
    start_catalog: fn(Name(Nil), fn(List(Entry)) -> Nil) ->
      Result(actor.Started(Nil), market_catalog.StartError),
    /// Logger used by the feed launcher and worker for startup failures,
    /// retries, and supervisor stops.
    logger: Logger,
    /// Sends `Nil` to the retry subject after the delay in milliseconds and
    /// returns a function that cancels the pending send.
    schedule_retry: fn(Int, Subject(Nil)) -> fn() -> Nil,
    /// Maximum number of feed worker restarts allowed within
    /// `worker_restart_period_s` before the feed supervisor stops.
    worker_restart_intensity: Int,
    /// Rolling window in seconds for `worker_restart_intensity`.
    worker_restart_period_s: Int,
    /// Optional override for starting the feed worker child. When `None`, the
    /// normal feed worker starts; injectable for tests that simulate worker
    /// startup failures.
    on_start_worker: Option(fn() -> actor.StartResult(Nil)),
  )
}

type LauncherPhase {
  LauncherIdle
  WaitingForDrain(pid: Pid, monitor: Monitor)
  WatchingFeed(pid: Pid, monitor: Monitor)
}

type LauncherMessage {
  Launch
  MonitoredProcessDown(process.Down)
}

type LauncherState {
  LauncherState(names: Names, logger: Logger, phase: LauncherPhase)
}

type WorkerPhase {
  Idle
  WaitingForOldPair(pid: Pid, monitor: Monitor)
  RunningPair(pair_pid: Pid, pair_monitor: Monitor, started_at: Int)
  WaitingToRetry(cancel: fn() -> Nil)
}

type WorkerMessage {
  StartPair
  PairDown(process.Down)
  LinkedExit(ExitMessage)
}

type WorkerState {
  WorkerState(
    parent: Pid,
    self: Subject(WorkerMessage),
    store: SingleValueStore(PublisherState),
    names: Names,
    retry_trigger: Subject(Nil),
    config: Config,
    retry_delay_ms: Int,
    phase: WorkerPhase,
  )
}

/// Returns a stable `MarketFeed` lookup handle backed by the named ETS table
/// owned by `FeedWorker`. Survives worker restarts and budget exhaustion.
pub fn lookup_feed(names: Names) -> MarketFeed {
  MarketFeed(store: single_value_store.named(names.publisher))
}

/// Looks up the current publisher while its worker, publisher, and catalog are
/// all alive. A returned publisher still needs a snapshot to serve.
pub fn current_publisher(feed: MarketFeed) -> Option(Publisher) {
  case single_value_store.read(feed.store) {
    Ok(Some(Running(worker:, publisher: current, catalog_pid:))) ->
      case
        process.is_alive(worker)
        && process.is_alive(publisher.process_id(current))
        && process.is_alive(catalog_pid)
      {
        True -> Some(current)
        False -> None
      }

    _ -> None
  }
}

/// Looks up the current `FeedWorker` PID for tests.
@internal
pub fn worker_pid(feed: MarketFeed) -> Option(Pid) {
  case single_value_store.read(feed.store) {
    Ok(Some(Running(worker:, ..))) | Ok(Some(Unavailable(worker:))) ->
      case process.is_alive(worker) {
        True -> Some(worker)
        False -> None
      }

    _ -> None
  }
}

/// Builds the `OptionalFeedSupervisor` child specification for production use.
///
/// If the refresh interval is invalid or the feed subtree fails to start, the
/// error is logged and sibling services (such as Mist) remain healthy.
pub fn supervised_optional(
  names: Names,
  kraken: KrakenClient,
  api_key: String,
  feed_logger: Logger,
  catalog_logger: Logger,
  refresh_interval_ms: Option(Int),
) -> ChildSpecification(Supervisor) {
  case refresh_interval_ms {
    Some(interval) if interval <= 0 ->
      supervision.supervisor(fn() {
        log_start_error(
          feed_logger,
          "Market catalog refresh interval must be a positive integer",
        )
        static_supervisor.new(OneForOne)
        |> static_supervisor.start
      })

    _ ->
      Config(
        start_catalog: fn(name, on_publish) {
          market_catalog.start(
            kraken,
            api_key,
            catalog_logger,
            refresh_interval_ms,
            Some(name),
            on_publish,
          )
        },
        logger: feed_logger,
        schedule_retry:,
        worker_restart_intensity: default_worker_restart_intensity,
        worker_restart_period_s: default_worker_restart_period_s,
        on_start_worker: None,
      )
      |> supervised_optional_with_config(names)
  }
}

/// Builds `OptionalFeedSupervisor` with injectable dependencies and restart
/// tolerances for tests.
@internal
pub fn supervised_optional_with_config(
  config: Config,
  names: Names,
) -> ChildSpecification(Supervisor) {
  let feed_factory =
    factory.supervisor_child(fn(_) { start_feed_supervisor(names, config) })
    |> factory.named(names.feed_factory)
    |> factory.restart_tolerance(intensity: 0, period: 1)
    |> factory.supervised

  let launcher =
    supervision.worker(fn() { start_feed_launcher(names, config.logger) })
    |> supervision.restart(Transient)

  static_supervisor.new(OneForAll)
  |> static_supervisor.add(feed_factory)
  |> static_supervisor.add(launcher)
  |> static_supervisor.supervised
}

/// Starts a standalone supervised market feed for tests and callers that do
/// not embed it in `server/application`. Shuts down cleanly when the returned
/// supervisor PID receives `shutdown`.
@internal
pub fn start_supervised_with_config(
  names: Names,
  config: Config,
) -> actor.StartResult(MarketFeed) {
  let sup_builder =
    static_supervisor.new(OneForOne)
    |> static_supervisor.add(supervised_optional_with_config(config, names))

  use started <- result.try(static_supervisor.start(sup_builder))
  Ok(actor.Started(pid: started.pid, data: lookup_feed(names)))
}

// -----------------------------------------------------------------------------
// FeedLauncher & MarketFeedSupervisor
// -----------------------------------------------------------------------------

fn start_feed_launcher(
  names: Names,
  feed_logger: Logger,
) -> actor.StartResult(Nil) {
  actor.new_with_initialiser(1000, fn(self) {
    process.send(self, Launch)
    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_monitors(MonitoredProcessDown)

    LauncherState(names:, logger: feed_logger, phase: LauncherIdle)
    |> actor.initialised
    |> actor.selecting(selector)
    |> actor.returning(Nil)
    |> Ok
  })
  |> actor.on_message(handle_launcher_message)
  |> actor.start
}

fn handle_launcher_message(
  state: LauncherState,
  message: LauncherMessage,
) -> actor.Next(LauncherState, LauncherMessage) {
  case message {
    Launch ->
      case state.phase {
        LauncherIdle -> launch_feed(state)
        WaitingForDrain(..) | WatchingFeed(..) -> actor.continue(state)
      }

    MonitoredProcessDown(process.ProcessDown(monitor, pid, reason)) ->
      case state.phase {
        WaitingForDrain(pid: watched_pid, monitor: watched_monitor)
          if watched_pid == pid && watched_monitor == monitor
        -> launch_feed(LauncherState(..state, phase: LauncherIdle))

        WatchingFeed(pid: watched_pid, monitor: watched_monitor)
          if watched_pid == pid && watched_monitor == monitor
        -> {
          state.logger
          |> logger.with("reason", string.inspect(reason))
          |> logger.error(
            "Market feed supervisor stopped; market feed unavailable until restart",
          )
          actor.stop()
        }

        _ -> actor.continue(state)
      }

    MonitoredProcessDown(_) -> actor.continue(state)
  }
}

fn launch_feed(
  state: LauncherState,
) -> actor.Next(LauncherState, LauncherMessage) {
  case draining_feed_pid(state.names) {
    Some(old_pid) -> wait_for_feed_drain(state, old_pid)
    None -> {
      let feed_factory = factory.get_by_name(state.names.feed_factory)
      case factory.start_child(feed_factory, Nil) {
        Ok(started) -> {
          let monitor = process.monitor(started.pid)
          actor.continue(
            LauncherState(
              ..state,
              phase: WatchingFeed(pid: started.pid, monitor:),
            ),
          )
        }
        Error(error) ->
          case draining_feed_pid(state.names) {
            Some(old_pid) -> wait_for_feed_drain(state, old_pid)
            None -> {
              log_start_error(state.logger, string.inspect(error))
              actor.stop()
            }
          }
      }
    }
  }
}

fn wait_for_feed_drain(
  state: LauncherState,
  old_pid: Pid,
) -> actor.Next(LauncherState, LauncherMessage) {
  let monitor = process.monitor(old_pid)
  actor.continue(
    LauncherState(..state, phase: WaitingForDrain(pid: old_pid, monitor:)),
  )
}

fn log_start_error(feed_logger: Logger, reason: String) -> Nil {
  feed_logger
  |> logger.with("reason", reason)
  |> logger.error("Could not start market feed")
  Nil
}

fn start_feed_supervisor(
  names: Names,
  config: Config,
) -> actor.StartResult(Supervisor) {
  // gleam_otp's factory.restart_strategy ignores supervisor_child, so use
  // worker_child with an explicit shutdown timeout to keep PairSupervisor
  // Temporary and route abnormal pair exits through FeedWorker backoff.
  let pair_factory =
    factory.worker_child(fn(worker) {
      start_pair_supervisor(worker, names, config.start_catalog)
    })
    |> factory.named(names.pair_factory)
    |> factory.restart_strategy(Temporary)
    |> factory.timeout(pair_shutdown_timeout_ms)
    |> factory.restart_tolerance(intensity: 0, period: 1)
    |> factory.supervised

  let worker_child =
    supervision.worker(fn() {
      case config.on_start_worker {
        Some(start_worker) -> start_worker()
        None -> start_feed_worker(names, config)
      }
    })
    |> supervision.restart(Permanent)

  static_supervisor.new(OneForAll)
  |> static_supervisor.restart_tolerance(
    intensity: config.worker_restart_intensity,
    period: config.worker_restart_period_s,
  )
  |> static_supervisor.add(pair_factory)
  |> static_supervisor.add(worker_child)
  |> static_supervisor.start
}

// -----------------------------------------------------------------------------
// FeedWorker & PairSupervisor
// -----------------------------------------------------------------------------

fn start_feed_worker(names: Names, config: Config) -> actor.StartResult(Nil) {
  let parent = process.self()

  actor.new_with_initialiser(1000, fn(self) {
    process.trap_exits(True)
    use store <- result.try(single_value_store.new_named(
      names.publisher,
      Protected,
    ))
    single_value_store.write(store, Unavailable(process.self()))
    let retry_trigger = process.new_subject()
    process.send(self, StartPair)

    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_map(retry_trigger, fn(_) { StartPair })
      |> process.select_monitors(PairDown)
      |> process.select_trapped_exits(LinkedExit)

    WorkerState(
      parent:,
      self:,
      store:,
      names:,
      retry_trigger:,
      config:,
      retry_delay_ms: initial_retry_delay_ms,
      phase: Idle,
    )
    |> actor.initialised
    |> actor.selecting(selector)
    |> actor.returning(Nil)
    |> Ok
  })
  |> actor.named(names.worker)
  |> actor.on_message(handle_worker_message)
  |> actor.start
}

fn handle_worker_message(
  state: WorkerState,
  message: WorkerMessage,
) -> actor.Next(WorkerState, WorkerMessage) {
  case message {
    StartPair ->
      case state.phase {
        Idle | WaitingToRetry(_) -> start_pair(state)
        WaitingForOldPair(..) | RunningPair(..) -> actor.continue(state)
      }

    PairDown(process.ProcessDown(monitor, pid, reason)) ->
      case state.phase {
        WaitingForOldPair(pid: old_pid, monitor: old_monitor)
          if old_pid == pid && old_monitor == monitor
        ->
          case check_parent_exit(state.parent) {
            Some(exit_reason) -> stop_with_reason(exit_reason)
            None -> start_pair(WorkerState(..state, phase: Idle))
          }

        RunningPair(pair_pid:, pair_monitor:, started_at:)
          if pair_pid == pid && pair_monitor == monitor
        -> {
          single_value_store.write(state.store, Unavailable(process.self()))
          case check_parent_exit(state.parent) {
            Some(exit_reason) -> stop_with_reason(exit_reason)
            None ->
              schedule_next_retry(state, started_at, string.inspect(reason))
          }
        }
        _ -> actor.continue(state)
      }

    PairDown(_) -> actor.continue(state)

    LinkedExit(ExitMessage(pid, reason)) if pid == state.parent -> {
      case state.phase {
        WaitingToRetry(cancel:) -> cancel()
        Idle | WaitingForOldPair(..) | RunningPair(..) -> Nil
      }
      stop_with_reason(reason)
    }

    LinkedExit(_) -> actor.continue(state)
  }
}

fn start_pair(state: WorkerState) -> actor.Next(WorkerState, WorkerMessage) {
  case check_parent_exit(state.parent) {
    Some(reason) -> stop_with_reason(reason)
    None ->
      case draining_pair_pid(state.names) {
        Some(old_pid) -> wait_for_old_pair(state, old_pid)
        None -> start_pair_attempt(state)
      }
  }
}

fn wait_for_old_pair(
  state: WorkerState,
  old_pid: Pid,
) -> actor.Next(WorkerState, WorkerMessage) {
  let monitor = process.monitor(old_pid)
  actor.continue(
    WorkerState(..state, phase: WaitingForOldPair(pid: old_pid, monitor:)),
  )
}

fn start_pair_attempt(
  state: WorkerState,
) -> actor.Next(WorkerState, WorkerMessage) {
  let started_at = time.monotonic_time_ms()
  let pair_factory = factory.get_by_name(state.names.pair_factory)

  case factory.start_child(pair_factory, process.self()) {
    Ok(actor.Started(
      pid: pair_pid,
      data: PairHandle(publisher: current, catalog_pid:),
    )) -> {
      let pair_monitor = process.monitor(pair_pid)
      case check_parent_exit(state.parent) {
        Some(reason) -> {
          process.demonitor_process(pair_monitor)
          stop_with_reason(reason)
        }
        None -> {
          case
            process.is_alive(pair_pid)
            && process.is_alive(publisher.process_id(current))
            && process.is_alive(catalog_pid)
          {
            True ->
              single_value_store.write(
                state.store,
                Running(
                  worker: process.self(),
                  publisher: current,
                  catalog_pid:,
                ),
              )
            False -> Nil
          }
          actor.continue(
            WorkerState(
              ..state,
              phase: RunningPair(pair_pid:, pair_monitor:, started_at:),
            ),
          )
        }
      }
    }

    Error(error) ->
      case check_parent_exit(state.parent) {
        Some(reason) -> stop_with_reason(reason)
        None ->
          case error {
            actor.InitFailed(reason) if reason == pair_draining_error ->
              case draining_pair_pid(state.names) {
                Some(old_pid) -> wait_for_old_pair(state, old_pid)
                None -> {
                  process.send(state.self, StartPair)
                  actor.continue(WorkerState(..state, phase: Idle))
                }
              }
            _ -> schedule_next_retry(state, started_at, string.inspect(error))
          }
      }
  }
}

fn schedule_next_retry(
  state: WorkerState,
  started_at: Int,
  failure_reason: String,
) -> actor.Next(WorkerState, WorkerMessage) {
  state.config.logger
  |> logger.with("reason", failure_reason)
  |> logger.error("Market feed supervisor failed. Retrying")

  let delay =
    retry_delay(time.monotonic_time_ms() - started_at, state.retry_delay_ms)
  let cancel = state.config.schedule_retry(delay, state.retry_trigger)
  actor.continue(
    WorkerState(
      ..state,
      retry_delay_ms: next_retry_delay(delay),
      phase: WaitingToRetry(cancel:),
    ),
  )
}

fn start_pair_supervisor(
  worker: Pid,
  names: Names,
  start_catalog: fn(Name(Nil), fn(List(Entry)) -> Nil) ->
    Result(actor.Started(Nil), market_catalog.StartError),
) -> actor.StartResult(PairHandle) {
  use <- bool.guard(
    !process.is_alive(worker),
    Error(actor.InitFailed("Market feed worker exited before pair startup")),
  )
  use <- bool.guard(
    draining_pair_pid(names) != None,
    Error(actor.InitFailed(pair_draining_error)),
  )
  use handoff <- result.try(
    single_value_store.new(Public)
    |> result.map_error(fn(reason) {
      actor.InitFailed("Market feed handoff store failed: " <> reason)
    }),
  )
  let pair_event = process.new_subject()

  let publisher_child =
    supervision.worker(fn() {
      use <- bool.guard(
        !process.is_alive(worker),
        Error(actor.InitFailed("Market feed worker exited before pair startup")),
      )
      use <- bool.lazy_guard(
        process.register(process.self(), names.pair_supervisor) == Error(Nil),
        fn() { signal_pair_draining(pair_event) },
      )
      use started <- result.try(publisher.start())
      single_value_store.write(handoff, started.data)
      Ok(started)
    })
    |> supervision.restart(Temporary)
    |> supervision.significant(True)

  let catalog_child =
    supervision.worker(fn() {
      case single_value_store.read(handoff) {
        Ok(Some(current)) -> {
          use <- bool.lazy_guard(
            process.named(names.pair_catalog) != Error(Nil),
            fn() { signal_pair_draining(pair_event) },
          )
          case
            start_catalog(names.pair_catalog, publisher.publish(current, _))
          {
            Ok(started) -> {
              process.send(
                pair_event,
                PairReady(PairHandle(current, started.pid)),
              )
              Ok(started)
            }
            Error(market_catalog.AlreadyRegistered) ->
              signal_pair_draining(pair_event)
            Error(error) ->
              case process.named(names.pair_catalog) {
                Ok(_) -> signal_pair_draining(pair_event)
                Error(Nil) ->
                  Error(actor.InitFailed(
                    "Market catalog startup failed\n" <> string.inspect(error),
                  ))
              }
          }
        }
        _ -> Error(actor.InitFailed("Market publisher unavailable"))
      }
    })
    |> supervision.restart(Temporary)
    |> supervision.significant(True)

  // Start the publisher first so the catalog captures its handle. Either
  // worker exiting shuts down the pair so FeedWorker can apply backoff.
  let result =
    static_supervisor.new(OneForOne)
    |> static_supervisor.auto_shutdown(AnySignificant)
    |> static_supervisor.add(publisher_child)
    |> static_supervisor.add(catalog_child)
    |> static_supervisor.start

  single_value_store.delete(handoff)

  case result {
    Ok(started) -> {
      let assert PairReady(handle) = process.receive_forever(pair_event)
      Ok(actor.Started(pid: started.pid, data: handle))
    }
    Error(error) ->
      case process.receive(pair_event, 0) {
        Ok(PairDraining) -> Error(actor.InitFailed(pair_draining_error))
        _ -> Error(error)
      }
  }
}

fn signal_pair_draining(
  pair_event: Subject(PairStartEvent),
) -> actor.StartResult(a) {
  process.send(pair_event, PairDraining)
  Error(actor.InitFailed(pair_draining_error))
}

fn draining_feed_pid(names: Names) -> Option(Pid) {
  first_named([
    process.named(names.pair_factory),
    process.named(names.worker),
    process.named(names.pair_supervisor),
    process.named(names.pair_catalog),
  ])
}

fn draining_pair_pid(names: Names) -> Option(Pid) {
  first_named([
    process.named(names.pair_supervisor),
    process.named(names.pair_catalog),
  ])
}

fn first_named(results: List(Result(Pid, Nil))) -> Option(Pid) {
  case results {
    [] -> None
    [Ok(pid), ..] -> Some(pid)
    [Error(Nil), ..rest] -> first_named(rest)
  }
}

fn check_parent_exit(parent: Pid) -> Option(process.ExitReason) {
  let selector =
    process.new_selector()
    |> process.select_trapped_exits(fn(exit) { exit })

  case process.selector_receive(selector, 0) {
    Ok(ExitMessage(pid, reason)) if pid == parent -> Some(reason)
    Ok(ExitMessage(_, _)) -> check_parent_exit(parent)
    Error(Nil) -> None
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

fn stop_with_reason(
  reason: process.ExitReason,
) -> actor.Next(WorkerState, WorkerMessage) {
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
