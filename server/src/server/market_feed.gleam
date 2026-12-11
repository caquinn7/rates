//// Owns the optional market feed and its OTP supervision subtree.
////
//// The feed separates a runtime-owned `FeedRegistry` from the supervised feed
//// worker subtree:
//// - `FeedRegistry` owns the `Protected` publisher lookup table so HTTP/WebSocket
////   routes hold a stable `MarketFeed` handle across worker restarts and budget
////   exhaustion. It withdraws stale publishers immediately, serializes old pair
////   teardown before any replacement pair starts, and logs when the feed
////   supervisor exhausts its restart budget.
//// - `OptionalFeedSupervisor` isolates feed startup and restart budgets from
////   sibling services (such as Mist). Its `FeedFactory` runs one `Temporary`
////   `MarketFeedSupervisor` (`intensity: 3, period: 60`) supervising a
////   `Permanent` `FeedWorker`.
//// - `FeedWorker` traps OTP shutdown exits and supervises one `PairSupervisor`
////   (`OneForOne`, `AnySignificant`) containing the `Publisher` and
////   `MarketCatalog`, retrying failed pairs with 1–30s exponential backoff.

import gleam/bool
import gleam/erlang/atom
import gleam/erlang/process.{
  type ExitMessage, type Monitor, type Name, type Pid, type Subject, ExitMessage,
}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/factory_supervisor as factory
import gleam/otp/static_supervisor.{type Supervisor, OneForOne}
import gleam/otp/supervision.{
  type ChildSpecification, Permanent, Temporary, Transient,
}
import gleam/result
import gleam/string
import server/integrations/kraken/client.{type KrakenClient}
import server/market_catalog.{type Entry, type MarketCatalog}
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

/// Shutdown timeout for `FeedWorker` and `FeedRegistry`, allowing sequential
/// teardown of `MarketCatalog` (5s) and `Publisher` (5s).
const feed_shutdown_timeout_ms = 12_000

/// Pre-allocated process names for the market feed supervision subtree.
/// Allocate once at application startup and reuse across supervisor restarts
/// to avoid creating new Erlang atoms on restart.
pub opaque type Names {
  Names(
    registry: process.Name(RegistryMessage),
    factory: process.Name(factory.Message(Nil, Supervisor)),
  )
}

/// Allocates the process names used by `FeedRegistry` and `FeedFactory`.
pub fn new_names() -> Names {
  Names(
    registry: process.new_name("market_feed_registry"),
    factory: process.new_name("market_feed_factory"),
  )
}

/// A handle to the market feed lookup that survives worker restarts and
/// supervisor budget exhaustion.
pub opaque type MarketFeed {
  MarketFeed(publisher_store: SingleValueStore(PublisherState))
}

type PublisherState {
  /// The active pair checked when admitting new WebSocket connections.
  Running(worker: Pid, publisher: Publisher, catalog_pid: Pid)
  /// Withdrawn while a pair shuts down or no live pair is ready.
  Unavailable
}

/// Starts a catalog with a callback that publishes its entries to the feed.
pub type CatalogStarter =
  fn(fn(List(Entry)) -> Nil) ->
    Result(actor.Started(MarketCatalog), market_catalog.StartError)

/// Sends `Nil` to the retry subject after the delay in milliseconds and
/// returns a function that cancels the pending send.
@internal
pub type RetryScheduler =
  fn(Int, Subject(Nil)) -> fn() -> Nil

/// Messages handled by the `FeedRegistry` actor.
type RegistryMessage {
  /// Returns the stable `MarketFeed` lookup handle backed by this registry's
  /// ETS table.
  GetFeed(reply: Subject(MarketFeed))

  /// Registers a newly started `FeedWorker`. Deferred until any previous pair
  /// supervisor has fully exited.
  ClaimWorker(worker: Pid, reply: Subject(Bool))

  /// Registers a `PairSupervisor` before its workers start. Rejected if the
  /// worker is no longer active or a previous pair is still alive.
  RegisterPair(worker: Pid, supervisor: Pid, reply: Subject(Bool))

  /// Publishes a live publisher/catalog pair for `/ws/market` admission.
  PublishRunning(worker: Pid, publisher: Publisher, catalog_pid: Pid)

  /// Withdraws the current publisher for the given worker before pair drain.
  Withdraw(worker: Pid)

  /// Starts monitoring the `MarketFeedSupervisor` and its parent `FeedFactory`
  /// so budget exhaustion is distinguished from normal runtime shutdown.
  WatchSupervisor(supervisor_pid: Pid, factory_pid: Pid)

  /// Monitored exit of the active worker, pair supervisor, or feed supervisor.
  ProcessExited(process.Down)

  /// Trapped exit from the parent supervisor on shutdown.
  RegistryLinkedExit(process.ExitReason)
}

/// Configuration for the supervised market feed subtree.
@internal
pub type Config {
  Config(
    start_catalog: CatalogStarter,
    logger: Logger,
    schedule_retry: RetryScheduler,
    worker_restart_intensity: Int,
    worker_restart_period_s: Int,
    on_start_worker: Option(fn() -> actor.StartResult(Nil)),
  )
}

type WatchedProcess {
  WatchedProcess(pid: Pid, monitor: Monitor)
}

type WatchedSupervisor {
  WatchedSupervisor(pid: Pid, monitor: Monitor, factory_pid: Pid)
}

type PendingClaim {
  PendingClaim(worker: Pid, monitor: Monitor, reply: Subject(Bool))
}

type RegistryState {
  RegistryState(
    publisher_store: SingleValueStore(PublisherState),
    logger: Logger,
    active_worker: Option(WatchedProcess),
    active_pair: Option(WatchedProcess),
    watched_supervisor: Option(WatchedSupervisor),
    pending_claims: List(PendingClaim),
  )
}

/// Events handled by `FeedWorker` while supervising a `PairSupervisor`.
type WorkerEvent {
  /// The parent supervisor requested shutdown.
  ShutdownRequested(process.ExitReason)

  /// A linked process exited; matched against the active `PairSupervisor`.
  LinkedProcessExited(ExitMessage)

  /// Scheduled retry delay elapsed.
  RetryReady
}

/// Looks up the current publisher while its worker, publisher, and catalog are
/// all alive. A returned publisher still needs a snapshot to serve.
pub fn current_publisher(feed: MarketFeed) -> Option(Publisher) {
  case single_value_store.read(feed.publisher_store) {
    Ok(Some(Running(worker, current, catalog_pid))) ->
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

/// Returns a child specification for the `FeedRegistry` actor registered under
/// `names`.
///
/// The registry owns the `Protected` ETS lookup table for `MarketFeed` and
/// should be started before both `OptionalFeedSupervisor` and `Mist`.
pub fn supervised_registry(
  names: Names,
  logger: Logger,
) -> ChildSpecification(MarketFeed) {
  supervision.worker(fn() { start_registry(names.registry, logger) })
  |> supervision.restart(Permanent)
  |> supervision.timeout(feed_shutdown_timeout_ms)
}

fn start_registry(
  name: Name(RegistryMessage),
  logger: Logger,
) -> actor.StartResult(MarketFeed) {
  let feed_logger = logger.with_source(logger, "market_feed")

  actor.new_with_initialiser(1000, fn(self) {
    process.trap_exits(True)
    use publisher_store <- result.try(single_value_store.new(Protected))
    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_monitors(ProcessExited)
      |> process.select_trapped_exits(fn(exit) {
        RegistryLinkedExit(exit.reason)
      })

    RegistryState(
      publisher_store:,
      logger: feed_logger,
      active_worker: None,
      active_pair: None,
      watched_supervisor: None,
      pending_claims: [],
    )
    |> actor.initialised
    |> actor.selecting(selector)
    |> actor.returning(MarketFeed(publisher_store:))
    |> Ok
  })
  |> actor.named(name)
  |> actor.on_message(handle_registry_message)
  |> actor.start
}

/// Reads the stable `MarketFeed` handle from the running `FeedRegistry`
/// registered under `names`. Panics if the registry is not running or does not
/// reply within five seconds.
pub fn lookup_feed(names: Names) -> MarketFeed {
  let subject = process.named_subject(names.registry)
  process.call(subject, 5000, GetFeed)
}

/// Builds the `OptionalFeedSupervisor` child specification for production use.
///
/// If the refresh interval is invalid or the feed subtree fails to start, the
/// bootstrap worker logs an error and exits normally so sibling services (such
/// as Mist) remain healthy.
pub fn supervised_optional(
  names: Names,
  kraken: KrakenClient,
  api_key: String,
  logger: Logger,
  refresh_interval_ms: Option(Int),
) -> ChildSpecification(Supervisor) {
  case refresh_interval_ms {
    Some(interval) if interval <= 0 -> {
      let feed_logger = logger.with_source(logger, "market_feed")
      let bootstrap =
        supervision.worker(fn() {
          actor.new_with_initialiser(1000, fn(self) {
            process.send(self, Nil)
            Nil
            |> actor.initialised
            |> actor.returning(Nil)
            |> Ok
          })
          |> actor.on_message(fn(_, _msg: Nil) {
            feed_logger
            |> logger.with(
              "reason",
              "Market catalog refresh interval must be a positive integer",
            )
            |> logger.error("Could not start market feed")
            actor.stop()
          })
          |> actor.start
        })
        |> supervision.restart(Transient)

      static_supervisor.new(OneForOne)
      |> static_supervisor.add(bootstrap)
      |> static_supervisor.supervised
    }

    _ ->
      Config(
        start_catalog: market_catalog.start(
          kraken,
          api_key,
          logger,
          refresh_interval_ms,
          _,
        ),
        logger:,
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
  let feed_logger = logger.with_source(config.logger, "market_feed")

  let feed_factory =
    factory.supervisor_child(fn(_) {
      start_feed_supervisor(names.registry, config)
    })
    |> factory.named(names.factory)
    |> factory.restart_strategy(Temporary)
    |> factory.supervised

  let bootstrap =
    supervision.worker(fn() {
      start_feed_bootstrap(names.registry, names.factory, feed_logger)
    })
    |> supervision.restart(Transient)

  static_supervisor.new(OneForOne)
  |> static_supervisor.add(feed_factory)
  |> static_supervisor.add(bootstrap)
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
    |> static_supervisor.add(supervised_registry(names, config.logger))
    |> static_supervisor.add(supervised_optional_with_config(config, names))

  use started <- result.try(static_supervisor.start(sup_builder))
  let feed = lookup_feed(names)
  Ok(actor.Started(pid: started.pid, data: feed))
}

fn start_feed_bootstrap(
  registry_name: Name(RegistryMessage),
  factory_name: Name(factory.Message(Nil, Supervisor)),
  feed_logger: Logger,
) -> actor.StartResult(Nil) {
  actor.new_with_initialiser(1000, fn(self) {
    process.send(self, Nil)
    Nil
    |> actor.initialised
    |> actor.returning(Nil)
    |> Ok
  })
  |> actor.on_message(fn(_, _msg: Nil) {
    let feed_factory = factory.get_by_name(factory_name)
    case factory.start_child(feed_factory, Nil) {
      Ok(started) -> {
        let registry = process.named_subject(registry_name)
        case process.named(factory_name) {
          Ok(factory_pid) ->
            process.send(
              registry,
              WatchSupervisor(supervisor_pid: started.pid, factory_pid:),
            )
          Error(Nil) -> Nil
        }
      }
      Error(error) -> {
        feed_logger
        |> logger.with("reason", string.inspect(error))
        |> logger.error("Could not start market feed")
      }
    }
    actor.stop()
  })
  |> actor.start
}

fn start_feed_supervisor(
  registry_name: Name(RegistryMessage),
  config: Config,
) -> actor.StartResult(Supervisor) {
  let worker_child =
    supervision.worker(fn() {
      case config.on_start_worker {
        Some(start_worker) -> start_worker()
        None -> start_feed_worker(registry_name, config)
      }
    })
    |> supervision.restart(Permanent)
    |> supervision.timeout(feed_shutdown_timeout_ms)

  static_supervisor.new(OneForOne)
  |> static_supervisor.restart_tolerance(
    intensity: config.worker_restart_intensity,
    period: config.worker_restart_period_s,
  )
  |> static_supervisor.add(worker_child)
  |> static_supervisor.start
}

// -----------------------------------------------------------------------------
// FeedRegistry
// -----------------------------------------------------------------------------

fn handle_registry_message(
  state: RegistryState,
  message: RegistryMessage,
) -> actor.Next(RegistryState, RegistryMessage) {
  case message {
    GetFeed(reply) -> {
      process.send(reply, MarketFeed(publisher_store: state.publisher_store))
      actor.continue(state)
    }

    ClaimWorker(worker, reply) ->
      actor.continue(handle_claim_worker(state, worker, reply))

    RegisterPair(worker, supervisor, reply) ->
      actor.continue(handle_register_pair(state, worker, supervisor, reply))

    PublishRunning(worker, current, catalog_pid) -> {
      case is_active_worker(state.active_worker, worker) {
        True ->
          single_value_store.write(
            state.publisher_store,
            Running(worker:, publisher: current, catalog_pid:),
          )
        False -> Nil
      }
      actor.continue(state)
    }

    Withdraw(worker) -> {
      case is_active_worker(state.active_worker, worker) {
        True -> single_value_store.write(state.publisher_store, Unavailable)
        False -> Nil
      }
      actor.continue(state)
    }

    WatchSupervisor(supervisor_pid, factory_pid) -> {
      let _ =
        option.map(state.watched_supervisor, fn(w) {
          process.demonitor_process(w.monitor)
        })
      let monitor = process.monitor(supervisor_pid)
      actor.continue(
        RegistryState(
          ..state,
          watched_supervisor: Some(WatchedSupervisor(
            pid: supervisor_pid,
            monitor:,
            factory_pid:,
          )),
        ),
      )
    }

    ProcessExited(process.ProcessDown(monitor, pid, reason)) ->
      actor.continue(handle_registry_down(state, monitor, pid, reason))

    ProcessExited(_) -> actor.continue(state)

    RegistryLinkedExit(process.Normal) -> actor.continue(state)

    RegistryLinkedExit(reason) -> shutdown_registry(state, reason)
  }
}

fn handle_claim_worker(
  state: RegistryState,
  worker: Pid,
  reply: Subject(Bool),
) -> RegistryState {
  case process.is_alive(worker) {
    False -> {
      process.send(reply, False)
      state
    }
    True -> {
      let state = clear_dead_pair(state)
      case state.active_pair {
        None -> activate_worker(state, worker, reply)
        Some(_) -> {
          let monitor = process.monitor(worker)
          RegistryState(
            ..state,
            pending_claims: list.append(state.pending_claims, [
              PendingClaim(worker:, monitor:, reply:),
            ]),
          )
        }
      }
    }
  }
}

fn activate_worker(
  state: RegistryState,
  worker: Pid,
  reply: Subject(Bool),
) -> RegistryState {
  let _ =
    option.map(state.active_worker, fn(previous) {
      process.demonitor_process(previous.monitor)
    })
  let monitor = process.monitor(worker)
  process.send(reply, True)
  RegistryState(..state, active_worker: Some(WatchedProcess(worker, monitor)))
}

fn handle_register_pair(
  state: RegistryState,
  worker: Pid,
  supervisor: Pid,
  reply: Subject(Bool),
) -> RegistryState {
  let state = clear_dead_pair(state)
  case
    is_active_worker(state.active_worker, worker)
    && process.is_alive(worker)
    && option.is_none(state.active_pair)
  {
    True -> {
      let monitor = process.monitor(supervisor)
      process.send(reply, True)
      RegistryState(
        ..state,
        active_pair: Some(WatchedProcess(supervisor, monitor)),
      )
    }
    False -> {
      process.send(reply, False)
      state
    }
  }
}

fn handle_registry_down(
  state: RegistryState,
  monitor: Monitor,
  pid: Pid,
  reason: process.ExitReason,
) -> RegistryState {
  let state = case state.active_worker {
    Some(active) if active.pid == pid && active.monitor == monitor -> {
      single_value_store.write(state.publisher_store, Unavailable)
      RegistryState(..state, active_worker: None)
    }
    _ -> state
  }

  let state = case state.active_pair {
    Some(pair) if pair.pid == pid && pair.monitor == monitor -> {
      single_value_store.write(state.publisher_store, Unavailable)
      RegistryState(..state, active_pair: None)
      |> admit_next_pending_claim
    }
    _ -> state
  }

  let state = case state.watched_supervisor {
    Some(watched) if watched.pid == pid && watched.monitor == monitor -> {
      single_value_store.write(state.publisher_store, Unavailable)
      // When FeedFactory is still alive, the feed supervisor exited on its own
      // (for example after exhausting its restart budget) rather than as part
      // of normal RuntimeSupervisor teardown.
      case process.is_alive(watched.factory_pid) {
        True -> {
          state.logger
          |> logger.with("reason", string.inspect(reason))
          |> logger.error(
            "Market feed supervisor stopped; market feed unavailable until restart",
          )
          Nil
        }
        False -> Nil
      }
      RegistryState(..state, watched_supervisor: None)
    }
    _ -> state
  }

  // Drop any pending claim whose worker exited while waiting for pair drain.
  let pending_claims =
    list.filter(state.pending_claims, fn(claim) {
      !pid_matches(claim, pid, monitor)
    })

  RegistryState(..state, pending_claims:)
}

fn pid_matches(claim: PendingClaim, pid: Pid, monitor: Monitor) -> Bool {
  claim.worker == pid && claim.monitor == monitor
}

fn admit_next_pending_claim(state: RegistryState) -> RegistryState {
  case state.pending_claims {
    [] -> state
    [claim, ..rest] -> {
      process.demonitor_process(claim.monitor)
      let state = RegistryState(..state, pending_claims: rest)
      case process.is_alive(claim.worker) {
        True -> activate_worker(state, claim.worker, claim.reply)
        False -> {
          process.send(claim.reply, False)
          admit_next_pending_claim(state)
        }
      }
    }
  }
}

fn clear_dead_pair(state: RegistryState) -> RegistryState {
  case state.active_pair {
    Some(pair) ->
      case process.is_alive(pair.pid) {
        True -> state
        False -> {
          process.demonitor_process(pair.monitor)
          RegistryState(..state, active_pair: None)
        }
      }
    None -> state
  }
}

fn is_active_worker(active: Option(WatchedProcess), worker: Pid) -> Bool {
  case active {
    Some(watched) -> watched.pid == worker
    None -> False
  }
}

fn shutdown_registry(
  state: RegistryState,
  reason: process.ExitReason,
) -> actor.Next(RegistryState, RegistryMessage) {
  single_value_store.write(state.publisher_store, Unavailable)
  list.each(state.pending_claims, fn(claim) {
    process.demonitor_process(claim.monitor)
    process.send(claim.reply, False)
  })
  case state.active_pair {
    Some(pair) -> {
      let _ =
        process.new_selector()
        |> process.select_specific_monitor(pair.monitor, fn(_) { Nil })
        |> process.selector_receive(feed_shutdown_timeout_ms)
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

// -----------------------------------------------------------------------------
// FeedWorker & PairSupervisor
// -----------------------------------------------------------------------------

fn start_feed_worker(
  registry_name: Name(RegistryMessage),
  config: Config,
) -> actor.StartResult(Nil) {
  let parent = process.self()
  let ack = process.new_subject()
  let feed_logger = logger.with_source(config.logger, "market_feed")

  let pid =
    process.spawn(fn() {
      process.trap_exits(True)
      // Acknowledge startup immediately so supervisor startup never blocks on
      // old pair teardown or CMC catalog fetches.
      process.send(ack, Nil)
      run_worker(parent, registry_name, feed_logger, config)
    })

  let monitor = process.monitor(pid)
  let result =
    process.new_selector()
    |> process.select_map(ack, Ok)
    |> process.select_specific_monitor(monitor, fn(down) {
      Error(actor.InitExited(down.reason))
    })
    |> process.selector_receive(1000)
  process.demonitor_process(monitor)

  case result {
    Ok(Ok(Nil)) -> Ok(actor.Started(pid:, data: Nil))
    Ok(Error(err)) -> Error(err)
    Error(Nil) -> {
      process.kill(pid)
      Error(actor.InitTimeout)
    }
  }
}

fn run_worker(
  parent: Pid,
  registry_name: Name(RegistryMessage),
  feed_logger: Logger,
  config: Config,
) -> Nil {
  let registry = process.named_subject(registry_name)
  let self = process.self()
  let claim_reply = process.new_subject()
  process.send(registry, ClaimWorker(self, claim_reply))

  let claimed = await_worker_claim(parent, claim_reply)

  case claimed {
    Ok(True) ->
      supervise_pairs(
        parent,
        registry,
        feed_logger,
        config,
        initial_retry_delay_ms,
      )
    Ok(False) -> Nil
    Error(reason) -> worker_exit_with(reason)
  }
}

fn await_worker_claim(
  parent: Pid,
  claim_reply: Subject(Bool),
) -> Result(Bool, process.ExitReason) {
  let selector =
    process.new_selector()
    |> process.select_map(claim_reply, fn(granted) { Ok(Some(granted)) })
    |> process.select_trapped_exits(fn(exit) {
      case exit.pid == parent {
        True -> Error(exit.reason)
        False -> Ok(None)
      }
    })

  case process.selector_receive_forever(selector) {
    Ok(Some(granted)) -> Ok(granted)
    Ok(None) -> await_worker_claim(parent, claim_reply)
    Error(reason) -> Error(reason)
  }
}

fn supervise_pairs(
  parent: Pid,
  registry: Subject(RegistryMessage),
  feed_logger: Logger,
  config: Config,
  retry_delay_ms: Int,
) -> Nil {
  case check_parent_exit(parent) {
    Some(reason) -> {
      process.send(registry, Withdraw(process.self()))
      worker_exit_with(reason)
    }
    None -> {
      let started_at = time.monotonic_time_ms()
      let outcome = case single_value_store.new(Public) {
        Error(reason) -> Ok("Market feed handoff store failed: " <> reason)
        Ok(handoff) -> {
          let pair_started = process.new_subject()
          let supervisor =
            pair_supervisor(
              registry,
              process.self(),
              config.start_catalog,
              handoff,
              pair_started,
            )
          let result = case static_supervisor.start(supervisor) {
            Ok(started) -> {
              // Handoff is complete once both child start callbacks return.
              single_value_store.delete(handoff)
              let #(current, catalog_pid) =
                process.receive_forever(pair_started)
              case check_parent_exit(parent) {
                Some(reason) -> {
                  drain_pair_supervisor(registry, started.pid)
                  Error(reason)
                }
                None -> {
                  process.send(
                    registry,
                    PublishRunning(process.self(), current, catalog_pid),
                  )
                  case await_pair_or_parent_exit(parent, started.pid) {
                    ShutdownRequested(reason) -> {
                      drain_pair_supervisor(registry, started.pid)
                      Error(reason)
                    }
                    LinkedProcessExited(exit) -> {
                      process.send(registry, Withdraw(process.self()))
                      Ok(string.inspect(exit.reason))
                    }
                    RetryReady -> Ok("unexpected retry")
                  }
                }
              }
            }
            Error(error) -> {
              single_value_store.delete(handoff)
              process.send(registry, Withdraw(process.self()))
              Ok(string.inspect(error))
            }
          }
          result
        }
      }

      case outcome {
        Error(reason) -> worker_exit_with(reason)
        Ok(failure_reason) ->
          case check_parent_exit(parent) {
            Some(reason) -> worker_exit_with(reason)
            None -> {
              feed_logger
              |> logger.with("reason", failure_reason)
              |> logger.error("Market feed supervisor failed. Retrying")

              let delay =
                retry_delay(
                  time.monotonic_time_ms() - started_at,
                  retry_delay_ms,
                )
              let retry = process.new_subject()
              let cancel_retry = config.schedule_retry(delay, retry)
              case await_retry_or_parent_exit(parent, retry) {
                ShutdownRequested(reason) -> {
                  cancel_retry()
                  worker_exit_with(reason)
                }
                RetryReady ->
                  supervise_pairs(
                    parent,
                    registry,
                    feed_logger,
                    config,
                    next_retry_delay(delay),
                  )
                LinkedProcessExited(_) ->
                  supervise_pairs(
                    parent,
                    registry,
                    feed_logger,
                    config,
                    next_retry_delay(delay),
                  )
              }
            }
          }
      }
    }
  }
}

fn drain_pair_supervisor(
  registry: Subject(RegistryMessage),
  supervisor_pid: Pid,
) -> Nil {
  // Withdraw before waiting for catalog cleanup so /ws/market returns 503
  // immediately during shutdown.
  process.send(registry, Withdraw(process.self()))
  process.send_abnormal_exit(supervisor_pid, atom.create("shutdown"))
  await_supervisor_exit(supervisor_pid)
}

fn pair_supervisor(
  registry: Subject(RegistryMessage),
  worker: Pid,
  start_catalog: CatalogStarter,
  publisher_handoff: SingleValueStore(Publisher),
  pair_started: Subject(#(Publisher, Pid)),
) -> static_supervisor.Builder {
  let publisher_child =
    supervision.worker(fn() {
      let reply = process.new_subject()
      process.send(registry, RegisterPair(worker, process.self(), reply))
      use <- bool.guard(
        process.receive(reply, 1000) != Ok(True),
        Error(actor.InitFailed("Market feed pair registration failed")),
      )

      use started <- result.try(publisher.start())
      single_value_store.write(publisher_handoff, started.data)
      Ok(started)
    })
    |> supervision.restart(Temporary)
    |> supervision.significant(True)

  let catalog_child =
    supervision.worker(fn() {
      case single_value_store.read(publisher_handoff) {
        Ok(Some(current)) -> {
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
  // worker exiting shuts down the pair so FeedWorker can apply backoff.
  static_supervisor.new(OneForOne)
  |> static_supervisor.auto_shutdown(static_supervisor.AnySignificant)
  |> static_supervisor.add(publisher_child)
  |> static_supervisor.add(catalog_child)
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

fn await_pair_or_parent_exit(parent: Pid, supervisor_pid: Pid) -> WorkerEvent {
  let selector =
    process.new_selector()
    |> process.select_trapped_exits(fn(exit) { exit })

  case process.selector_receive_forever(selector) {
    ExitMessage(pid, reason) if pid == parent -> ShutdownRequested(reason)
    ExitMessage(pid, _) as exit if pid == supervisor_pid ->
      LinkedProcessExited(exit)
    ExitMessage(_, _) -> await_pair_or_parent_exit(parent, supervisor_pid)
  }
}

fn await_supervisor_exit(supervisor_pid: Pid) -> Nil {
  let selector =
    process.new_selector()
    |> process.select_trapped_exits(fn(exit) { exit })

  case process.selector_receive_forever(selector) {
    ExitMessage(pid, _) if pid == supervisor_pid -> Nil
    ExitMessage(_, _) -> await_supervisor_exit(supervisor_pid)
  }
}

fn await_retry_or_parent_exit(parent: Pid, retry: Subject(Nil)) -> WorkerEvent {
  let selector =
    process.new_selector()
    |> process.select_map(retry, fn(_) { RetryReady })
    |> process.select_trapped_exits(fn(exit) {
      case exit.pid == parent {
        True -> ShutdownRequested(exit.reason)
        False -> LinkedProcessExited(exit)
      }
    })

  case process.selector_receive_forever(selector) {
    LinkedProcessExited(_) -> await_retry_or_parent_exit(parent, retry)
    event -> event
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

fn worker_exit_with(reason: process.ExitReason) -> Nil {
  case reason {
    process.Normal -> Nil
    process.Killed -> {
      process.trap_exits(False)
      process.kill(process.self())
    }
    process.Abnormal(reason) -> {
      process.trap_exits(False)
      process.send_abnormal_exit(process.self(), reason)
    }
  }
}
