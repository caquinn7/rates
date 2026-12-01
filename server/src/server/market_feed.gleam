//// Owns the optional market feed outside the converter's process tree.

import gleam/bool
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import server/integrations/kraken/client.{type KrakenClient}
import server/market_catalog.{type Entry, type MarketCatalog}
import server/market_feed/publisher.{type Publisher}
import server/utils/logger.{type Logger}
import server/utils/single_value_store.{type SingleValueStore}
import server/utils/time

/// Wait before the first retry or after the backoff resets.
const initial_retry_delay_ms = 1000

/// Caps exponential backoff. An attempt lasting at least this long resets
/// the backoff to `initial_retry_delay_ms`.
const max_retry_delay_ms = 30_000

/// A handle to the feed owner that outlives each catalog and publisher pair.
pub opaque type MarketFeed {
  MarketFeed(publisher_store: SingleValueStore(Option(Publisher)))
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
  ApplicationExited
  ChildExited(process.ExitMessage)
}

type CatalogStarter =
  fn(fn(List(Entry)) -> Nil) ->
    Result(actor.Started(MarketCatalog), market_catalog.StartError)

/// Starts one publisher and catalog using the application's Kraken session.
/// Returns a feed handle while the owner starts the pair in the background.
/// The owner restarts both children together if either exits.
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
  let application = process.self()
  let startup_reply = process.new_subject()
  let owner =
    process.spawn_unlinked(fn() {
      case run(application, startup_reply, logger, start_catalog) {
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

/// Looks up the current publisher. During startup or a restart there may be
/// no publisher. A returned publisher still needs its first snapshot to serve.
pub fn current_publisher(feed: MarketFeed) -> Option(Publisher) {
  feed.publisher_store
  |> single_value_store.read
  |> result.unwrap(None)
  |> option.flatten
}

fn run(
  application: Pid,
  startup_reply: Subject(Result(MarketFeed, String)),
  logger: Logger,
  start_catalog: CatalogStarter,
) -> Result(Nil, String) {
  process.trap_exits(True)
  let application_monitor = process.monitor(application)
  let exits =
    process.new_selector()
    |> process.select_specific_monitor(application_monitor, fn(_) {
      ApplicationExited
    })
    |> process.select_trapped_exits(ChildExited)
  use publisher_store <- result.try(single_value_store.new())
  let feed = MarketFeed(publisher_store)
  process.send(startup_reply, Ok(feed))
  supervise(feed, exits, logger, start_catalog, initial_retry_delay_ms)
  Ok(Nil)
}

/// Runs the catalog and publisher as a pair. Retries startup failures and
/// restarts both after either child exits, using bounded exponential backoff.
/// The loop ends when the application exits, including during backoff.
fn supervise(
  feed: MarketFeed,
  exits: process.Selector(Exit),
  logger: Logger,
  start_catalog: CatalogStarter,
  retry_delay_ms: Int,
) -> Nil {
  let started_at = time.monotonic_time_ms()
  let should_restart = case run_pair(feed, exits, logger, start_catalog) {
    Ok(ApplicationExited) -> False
    Ok(ChildExited(_)) -> True
    Error(reason) -> {
      logger
      |> logger.with_source("market_feed")
      |> logger.with("reason", reason)
      |> logger.error("Market feed startup failed. Retrying")
      True
    }
  }
  use <- bool.guard(!should_restart, Nil)

  let delay = case time.monotonic_time_ms() - started_at >= max_retry_delay_ms {
    True -> initial_retry_delay_ms
    False -> retry_delay_ms
  }
  case wait_to_restart(exits, time.monotonic_time_ms() + delay) {
    True ->
      supervise(
        feed,
        exits,
        logger,
        start_catalog,
        int.min(delay * 2, max_retry_delay_ms),
      )
    False -> Nil
  }
}

/// Starts the publisher and catalog, then registers the publisher for lookup.
/// If the catalog fails to start, stops the publisher before returning the error.
/// On an application or child exit, clears the publisher handle, stops the
/// pair, and returns the exit that triggered shutdown.
fn run_pair(
  feed: MarketFeed,
  exits: process.Selector(Exit),
  logger: Logger,
  start_catalog: CatalogStarter,
) -> Result(Exit, String) {
  use publisher <- result.try(
    publisher.start()
    |> result.map_error(fn(error) {
      "Could not start market publisher: " <> string.inspect(error)
    }),
  )
  use catalog <- result.try(
    publisher.publish(publisher.data, _)
    |> start_catalog
    |> result.map_error(fn(error) {
      publisher.stop(publisher.data)
      "Could not start market catalog: " <> string.inspect(error)
    }),
  )
  single_value_store.write(feed.publisher_store, Some(publisher.data))
  let exit = await_pair_exit(exits, publisher.pid, catalog.pid)
  single_value_store.write(feed.publisher_store, None)

  case exit {
    ChildExited(process.ExitMessage(pid, reason)) if pid == catalog.pid ->
      log_market_feed_stopped(logger, "catalog", reason)
    ChildExited(process.ExitMessage(_, reason)) ->
      log_market_feed_stopped(logger, "publisher", reason)
    ApplicationExited -> Nil
  }

  // Stop the publisher first so readiness disappears and all sockets
  // close even if the catalog still has an active provider fetch.
  publisher.stop(publisher.data)
  market_catalog.stop(catalog.data)
  Ok(exit)
}

/// Both children link to the owner. A delayed exit from an earlier pair has
/// a different PID and cannot bring down their replacement.
fn await_pair_exit(
  exits: process.Selector(Exit),
  publisher: Pid,
  catalog: Pid,
) -> Exit {
  case process.selector_receive_forever(exits) {
    ChildExited(process.ExitMessage(pid, _))
      if pid != publisher && pid != catalog
    -> await_pair_exit(exits, publisher, catalog)
    exit -> exit
  }
}

/// Allows the application to shut down during backoff and drains exit signals
/// from stopped children without extending the retry deadline.
fn wait_to_restart(exits: process.Selector(Exit), deadline: Int) -> Bool {
  let remaining = int.max(0, deadline - time.monotonic_time_ms())
  case process.selector_receive(exits, remaining) {
    Ok(ApplicationExited) -> False
    Ok(ChildExited(_)) -> wait_to_restart(exits, deadline)
    Error(Nil) -> True
  }
}

fn log_market_feed_stopped(
  logger: Logger,
  child: String,
  reason: process.ExitReason,
) -> Nil {
  logger
  |> logger.with_source("market_feed")
  |> logger.with("process", child)
  |> logger.with("reason", string.inspect(reason))
  |> logger.error("Market feed process exited. Restarting the feed pair")
}
