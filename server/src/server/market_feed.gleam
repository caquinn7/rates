//// Owns the optional market feed outside the converter's process tree.

import gleam/erlang/process.{type Pid, type Subject}
import gleam/function
import gleam/option.{type Option}
import gleam/otp/actor
import gleam/result
import gleam/string
import server/integrations/kraken/client.{type KrakenClient}
import server/market_catalog.{type Entry, type MarketCatalog}
import server/market_feed/publisher.{type Publisher}
import server/utils/logger.{type Logger}

/// Events the caller waits for while the market feed owner starts its children.
type Startup {
  /// The owner's startup reply carries the publisher handle or an error.
  /// On success, the publisher may still be waiting for the first snapshot.
  Started(Result(Publisher, String))

  /// The owner's monitor reported an exit. The caller checks for a queued
  /// startup reply before reporting the exit as a startup failure.
  OwnerExited(process.Down)
}

type CatalogStarter =
  fn(fn(List(Entry)) -> Nil) ->
    Result(actor.Started(MarketCatalog), market_catalog.StartError)

/// Starts one publisher and catalog using the application's Kraken session.
/// Startup waits for the processes to initialise. The first listings fetch
/// runs in the background.
pub fn start(
  kraken: KrakenClient,
  api_key: String,
  logger: Logger,
  refresh_interval_ms: Option(Int),
) -> Result(Publisher, String) {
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
) -> Result(Publisher, String) {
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

fn run(
  application: Pid,
  startup_reply: Subject(Result(Publisher, String)),
  logger: Logger,
  start_catalog: CatalogStarter,
) -> Result(Nil, String) {
  process.trap_exits(True)
  let application_monitor = process.monitor(application)

  use publisher <- result.try(
    publisher.start()
    |> result.map_error(fn(error) {
      "Could not start market publisher: " <> string.inspect(error)
    }),
  )
  let publisher_monitor = process.monitor(publisher.pid)
  use catalog <- result.try(
    publisher.publish(publisher.data, _)
    |> start_catalog
    |> result.map_error(fn(error) {
      publisher.stop(publisher.data)
      "Could not start market catalog: " <> string.inspect(error)
    }),
  )
  let catalog_monitor = process.monitor(catalog.pid)
  process.send(startup_reply, Ok(publisher.data))

  let down =
    process.new_selector()
    |> process.select_specific_monitor(application_monitor, function.identity)
    |> process.select_specific_monitor(publisher_monitor, function.identity)
    |> process.select_specific_monitor(catalog_monitor, function.identity)
    |> process.selector_receive_forever

  // TODO: Use a dedicated one-for-all supervisor to restart the catalog
  // and publisher together. Have the router resolve the current publisher
  // on each upgrade so reconnects can recover.
  case down {
    process.ProcessDown(monitor, _, reason) if monitor == catalog_monitor ->
      log_market_feed_stopped(logger, "catalog", reason)
    process.ProcessDown(monitor, _, reason) if monitor == publisher_monitor ->
      log_market_feed_stopped(logger, "publisher", reason)
    _ -> Nil
  }

  // Stop the publisher first so readiness disappears and all sockets
  // close even if the catalog still has an active provider fetch.
  publisher.stop(publisher.data)
  market_catalog.stop(catalog.data)
  Ok(Nil)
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
  |> logger.error("Market feed stopped. Manual server restart required")
}
