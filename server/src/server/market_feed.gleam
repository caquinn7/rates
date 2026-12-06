//// Owns the optional market feed outside the converter's process tree.

import gleam/bool
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Selector, type Subject, ExitMessage}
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

/// Wait before the first supervisor retry or after the backoff resets.
const initial_retry_delay_ms = 1000

/// Caps exponential backoff. A supervisor that runs for at least this long
/// resets the backoff to `initial_retry_delay_ms`.
const max_retry_delay_ms = 30_000

/// A handle to the feed owner that outlives each catalog and publisher pair.
pub opaque type MarketFeed {
  MarketFeed(publisher_store: SingleValueStore(PublisherState))
}

type PublisherState {
  /// Available to the catalog starter while the supervisor starts the pair.
  Starting(Publisher)
  /// The pair to check when admitting new WebSocket connections.
  Running(publisher: Publisher, catalog_pid: Pid)
  /// Withdrawn while the supervisor shuts down the pair.
  ShuttingDown
}

/// Events the caller waits for while the feed owner initializes its store.
type Startup {
  /// The owner's startup reply carries the feed handle or an error.
  Started(Result(MarketFeed, String))

  /// The owner's monitor reported an exit. The caller checks for a queued
  /// startup reply before reporting the exit as a startup failure.
  OwnerExited(process.Down)
}

type Exit {
  CallerExited
  SupervisorExited(process.ExitMessage)
}

type CatalogStarter =
  fn(fn(List(Entry)) -> Nil) ->
    Result(actor.Started(MarketCatalog), market_catalog.StartError)

/// Starts one publisher and catalog using the application's Kraken session.
/// Returns a feed handle while the owner starts the pair in the background.
/// If either worker exits, the owner restarts the pair with backoff.
/// The feed shuts down when the calling process exits.
pub fn start(
  kraken: KrakenClient,
  api_key: String,
  logger: Logger,
  refresh_interval_ms: Option(Int),
) -> Result(MarketFeed, String) {
  start_with_catalog(logger, fn(on_publish) {
    market_catalog.start_with_listener(
      kraken,
      api_key,
      logger,
      refresh_interval_ms,
      on_publish,
    )
  })
}

/// Starts the feed with a catalog factory for local provider fixtures.
@internal
pub fn start_with_catalog(
  logger: Logger,
  start_catalog: CatalogStarter,
) -> Result(MarketFeed, String) {
  let caller = process.self()
  let startup_reply = process.new_subject()
  let owner =
    process.spawn_unlinked(fn() {
      case run(caller, startup_reply, logger, start_catalog) {
        Ok(Nil) -> Nil
        Error(reason) -> process.send(startup_reply, Error(reason))
      }
    })

  let monitor = process.monitor(owner)
  let selector =
    process.new_selector()
    |> process.select_map(startup_reply, Started)
    |> process.select_specific_monitor(monitor, OwnerExited)

  let result = case process.selector_receive(selector, 3000) {
    Ok(Started(result)) -> result
    Ok(OwnerExited(down)) ->
      // A fast startup failure may have sent a result before monitoring began.
      case process.receive(startup_reply, 0) {
        Ok(result) -> result
        Error(Nil) ->
          Error(
            "Market feed owner exited during startup: " <> string.inspect(down),
          )
      }
    Error(Nil) -> {
      process.kill(owner)
      Error("Market feed startup timed out")
    }
  }

  process.demonitor_process(monitor)
  result
}

/// Looks up the current publisher while both workers are alive. A returned
/// publisher still needs a snapshot to serve.
pub fn current_publisher(feed: MarketFeed) -> Option(Publisher) {
  case single_value_store.read(feed.publisher_store) {
    Ok(Some(Running(current, catalog_pid))) ->
      case
        process.is_alive(publisher.process_id(current))
        && process.is_alive(catalog_pid)
      {
        True -> Some(current)
        False -> None
      }
    _ -> None
  }
}

fn run(
  caller: Pid,
  startup_reply: Subject(Result(MarketFeed, String)),
  logger: Logger,
  start_catalog: CatalogStarter,
) -> Result(Nil, String) {
  process.trap_exits(True)
  let caller_monitor = process.monitor(caller)
  let caller_exit =
    process.new_selector()
    |> process.select_specific_monitor(caller_monitor, fn(_) { CallerExited })
  // The publisher starter writes from the supervisor process. The feed owner
  // keeps the store alive across supervisor restarts.
  use publisher_store <- result.try(single_value_store.new(Public))
  let feed = MarketFeed(publisher_store)
  process.send(startup_reply, Ok(feed))
  supervise(
    feed,
    start_catalog,
    caller_exit,
    logger.with_source(logger, "market_feed"),
    initial_retry_delay_ms,
  )
  Ok(Nil)
}

/// Runs one supervisor per pair. Startup failures and supervisor exits trigger
/// backoff before the next attempt. Caller exit shuts down the supervisor.
fn supervise(
  feed: MarketFeed,
  start_catalog: CatalogStarter,
  caller_exit: Selector(Exit),
  logger: Logger,
  retry_delay_ms: Int,
) -> Nil {
  use <- bool.guard(result.is_ok(process.selector_receive(caller_exit, 0)), Nil)

  let pair_started = process.new_subject()
  let supervisor = pair_supervisor(feed, start_catalog, pair_started)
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
            feed.publisher_store,
            Running(publisher: current, catalog_pid:),
          )
          caller_exit
          |> process.merge_selector(supervisor_exit)
          |> await_exit(started.pid)
        }
      }

      case exit {
        CallerExited -> {
          // Reject new upgrades while the catalog shuts down ahead of the publisher.
          single_value_store.write(feed.publisher_store, ShuttingDown)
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
      logger
      |> logger.with("reason", reason)
      |> logger.error("Market feed supervisor failed. Retrying")

      let delay = case
        time.monotonic_time_ms() - started_at >= max_retry_delay_ms
      {
        True -> initial_retry_delay_ms
        False -> retry_delay_ms
      }
      case process.selector_receive(caller_exit, delay) {
        Ok(_) -> Nil
        Error(Nil) ->
          supervise(
            feed,
            start_catalog,
            caller_exit,
            logger,
            int.min(delay * 2, max_retry_delay_ms),
          )
      }
    }
    None -> Nil
  }
}

fn pair_supervisor(
  feed: MarketFeed,
  start_catalog: CatalogStarter,
  pair_started: Subject(#(Publisher, Pid)),
) -> static_supervisor.Builder {
  let publisher_child =
    supervision.worker(fn() {
      use started <- result.try(publisher.start())
      single_value_store.write(feed.publisher_store, Starting(started.data))
      Ok(started)
    })
    |> supervision.restart(Temporary)
    |> supervision.significant(True)

  let catalog_child =
    supervision.worker(fn() {
      case single_value_store.read(feed.publisher_store) {
        Ok(Some(Starting(current))) -> {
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
