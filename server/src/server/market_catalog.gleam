//// Maintains a shared snapshot of the top 100 crypto assets by CoinMarketCap
//// rank, with USD quotes when available.
////
//// The catalog requests ticker updates for its currency pairs through the
//// shared Kraken session. The session stores the latest price and timestamp
//// for each subscribed pair as updates arrive over Kraken's WebSocket.
////
//// The catalog rebuilds the snapshot every ten seconds and after accepting new
//// CoinMarketCap listings, using the stored Kraken prices and CoinMarketCap
//// fallback quotes. A separate monitored worker fetches the listings so the
//// catalog can keep publishing while a request is pending.

import gleam/erlang/atom
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/otp/actor
import gleam/result
import gleam/set.{type Set}
import gleam/string
import server/integrations/coin_market_cap/client.{
  type CmcRequestError, type CmcResponse, CmcApiError, CmcApiSuccess,
} as cmc_client
import server/integrations/coin_market_cap/cmc_crypto_currency_listing.{
  type CmcCryptoCurrencyListing,
}
import server/integrations/kraken/client.{type KrakenClient} as kraken_client
import server/integrations/kraken/price_store.{type PriceEntry}
import server/integrations/kraken/symbol.{type KrakenSymbol} as kraken_symbol
import server/utils/logger.{type Logger}
import server/utils/single_value_store.{type SingleValueStore, Protected}
import server/utils/time
import shared/currency.{type Currency, Crypto}
import shared/numbers/positive_float.{type PositiveFloat}
import shared/rates/rate_response.{type Source, CoinMarketCap, Kraken}

const expected_listing_count = 100

const usd_id = 2781

/// Request timeout in milliseconds for the CoinMarketCap listings endpoint.
const cmc_timeout_ms = 3000

/// Default delay in milliseconds from the end of one CoinMarketCap fetch
/// attempt to the start of the next.
const default_cmc_interval_ms = 300_000

/// Delay in milliseconds before the next periodic refresh from Kraken's cache.
const kraken_interval_ms = 10_000

/// Age in milliseconds through which a Kraken quote takes precedence. Beyond
/// this age, a strictly newer CoinMarketCap quote takes precedence.
const kraken_preference_ms = 60_000

/// A shareable handle to one catalog process and its latest snapshot.
pub opaque type MarketCatalog {
  MarketCatalog(
    pid: Pid,
    subject: Subject(Message),
    store: SingleValueStore(List(Entry)),
  )
}

/// Ranked crypto metadata with a quote when either provider has a usable price.
pub type Entry {
  Entry(currency: Currency, quote: Option(Quote))
}

/// USD price per unit of the asset, with the provider's original Unix
/// millisecond timestamp.
pub type Quote {
  Quote(price: PositiveFloat, source: Source, timestamp: Int)
}

/// An error returned while starting the market catalog.
pub type StartError {
  /// The supplied CoinMarketCap refresh interval is zero or negative.
  InvalidRefreshInterval
  /// The catalog actor failed to start. Carries the underlying actor error,
  /// which can include a failure to create the snapshot table.
  ActorStartFailed(actor.StartError)
}

/// An error returned by `snapshot` when a catalog handle can no longer be read.
pub type SnapshotError {
  /// The catalog's snapshot table has been deleted as part of actor exit.
  Stopped
}

/// Schedules a callback after the given milliseconds and returns a cancellation
/// function. The callback only enqueues an actor message.
type Scheduler =
  fn(Int, fn() -> Nil) -> CancelTimer

type CancelTimer =
  fn() -> Nil

type ListingsResponse =
  Result(CmcResponse(List(CmcCryptoCurrencyListing)), CmcRequestError)

/// Provider functions and wall clock for running with deterministic fixtures.
@internal
pub type Dependencies {
  Dependencies(
    fetch_listings: fn() -> ListingsResponse,
    supports_symbol: fn(String) -> Bool,
    get_price: fn(String) -> Result(PriceEntry, Nil),
    replace_ticker_interests: fn(Set(String)) -> Nil,
    now_ms: fn() -> Int,
    on_publish: fn(List(Entry)) -> Nil,
  )
}

/// Messages handled by the market catalog actor.
type Message {
  /// Starts a CoinMarketCap listings fetch if no fetch worker is active.
  FetchListings

  /// Carries the worker's PID and fetch result. The actor saves the result
  /// until the worker exits.
  ListingsFetched(Pid, ListingsResponse)

  /// Signals that the monitored worker exited. The actor completes the fetch
  /// attempt and schedules the next one.
  WorkerExited(process.Down)

  /// Refreshes the snapshot using Kraken's cached prices and schedules the
  /// next refresh.
  RefreshKraken

  /// Requests graceful shutdown. The actor cancels timers, stops any active
  /// fetch worker, and asks Kraken to release the catalog's ticker interests.
  Stop

  /// Carries a trapped exit reason, including OTP supervisor shutdown.
  LinkedExit(process.ExitReason)
}

/// Tracks the CoinMarketCap listings fetch from scheduling through worker exit.
type ListingsFetchState {
  /// Waits for the first queued fetch or the next scheduled refresh. A
  /// scheduled refresh carries its timer's cancellation callback.
  Waiting(cancel: Option(CancelTimer))

  /// Tracks the active worker by PID and monitor. The actor keeps the response
  /// when it arrives and completes the attempt once the worker exits.
  Fetching(pid: Pid, monitor: Monitor, response: Option(ListingsResponse))
}

/// A listing with its CoinMarketCap fallback prepared once per accepted fetch.
type Listing {
  Listing(currency: Currency, fallback: Option(Quote))
}

type State {
  State(
    catalog: MarketCatalog,
    listings: List(Listing),
    listings_fetch: ListingsFetchState,
    cancel_kraken_refresh: CancelTimer,
  )
}

/// Starts a catalog linked to the caller, using the supplied Kraken session.
/// The first listings request runs after initialisation. The optional interval
/// is in milliseconds and defaults to five minutes between attempts.
pub fn start(
  kraken: KrakenClient,
  cmc_api_key: String,
  logger: Logger,
  cmc_refresh_interval_ms: Option(Int),
) -> Result(MarketCatalog, StartError) {
  start_with_listener(
    kraken,
    cmc_api_key,
    logger,
    cmc_refresh_interval_ms,
    fn(_) { Nil },
  )
  |> result.map(fn(started) { started.data })
}

/// Starts a catalog and calls the listener after each complete snapshot write.
/// The listener runs in the catalog actor and should enqueue its work.
pub fn start_with_listener(
  kraken: KrakenClient,
  cmc_api_key: String,
  logger: Logger,
  cmc_refresh_interval_ms: Option(Int),
  on_publish: fn(List(Entry)) -> Nil,
) -> Result(actor.Started(MarketCatalog), StartError) {
  let dependencies =
    Dependencies(
      fetch_listings: fn() {
        cmc_client.get_latest_crypto_currency_listings(
          cmc_api_key,
          Some(expected_listing_count),
          usd_id,
          cmc_timeout_ms,
        )
      },
      supports_symbol: kraken_client.supports_symbol(kraken, _),
      get_price: kraken_client.get_price(kraken, _),
      replace_ticker_interests: kraken_client.replace_ticker_interests(
        kraken,
        _,
      ),
      now_ms: time.system_time_ms,
      on_publish:,
    )

  dependencies
  |> start_with_dependencies(logger, cmc_refresh_interval_ms, None)
}

/// Starts a catalog with injected provider functions and optional scheduling.
@internal
pub fn start_with_dependencies(
  dependencies: Dependencies,
  logger: Logger,
  cmc_refresh_interval_ms: Option(Int),
  scheduler: Option(Scheduler),
) -> Result(actor.Started(MarketCatalog), StartError) {
  let interval = option.unwrap(cmc_refresh_interval_ms, default_cmc_interval_ms)
  case interval > 0 {
    True ->
      actor.new_with_initialiser(1000, initialise(_, scheduler))
      |> actor.on_message(fn(state, message) {
        handle_message(
          state,
          message,
          dependencies,
          logger.with_source(logger, "market_catalog"),
          interval,
          scheduler,
        )
      })
      |> actor.start
      |> result.map_error(ActorStartFailed)

    False -> Error(InvalidRefreshInterval)
  }
}

fn initialise(subject: Subject(Message), scheduler: Option(Scheduler)) {
  use store <- result.try(single_value_store.new(Protected))
  let catalog = MarketCatalog(process.self(), subject, store)
  process.trap_exits(True)
  let selector =
    process.new_selector()
    |> process.select(subject)
    |> process.select_monitors(WorkerExited)
    |> process.select_trapped_exits(fn(exit) { LinkedExit(exit.reason) })

  process.send(subject, FetchListings)

  State(
    catalog:,
    listings: [],
    listings_fetch: Waiting(None),
    cancel_kraken_refresh: schedule(
      subject,
      kraken_interval_ms,
      RefreshKraken,
      scheduler,
    ),
  )
  |> actor.initialised
  |> actor.selecting(selector)
  |> actor.returning(catalog)
  |> Ok
}

/// Reads the last published snapshot from any process. Returns `Ok(None)`
/// before the first complete load and `Error(Stopped)` after table deletion.
pub fn snapshot(
  catalog: MarketCatalog,
) -> Result(Option(List(Entry)), SnapshotError) {
  catalog.store
  |> single_value_store.read
  |> result.replace_error(Stopped)
}

/// Waits for catalog exit and ETS cleanup. On graceful shutdown the catalog
/// stops its fetch worker and sends the Kraken release before exiting. Kraken
/// applies the release asynchronously. Calling stop on an exited handle returns.
pub fn stop(catalog: MarketCatalog) -> Nil {
  let monitor = process.monitor(catalog.pid)
  process.send(catalog.subject, Stop)
  await_exit(monitor)
}

fn handle_message(
  state: State,
  message: Message,
  dependencies: Dependencies,
  logger: Logger,
  interval: Int,
  scheduler: Option(Scheduler),
) -> actor.Next(State, Message) {
  case message, state.listings_fetch {
    Stop, _ -> shutdown(state, dependencies, process.Normal)
    LinkedExit(process.Normal), _ -> actor.continue(state)
    LinkedExit(reason), _ -> shutdown(state, dependencies, reason)
    RefreshKraken, _ -> {
      refresh_snapshot(state, dependencies)
      let cancel =
        schedule(
          state.catalog.subject,
          kraken_interval_ms,
          RefreshKraken,
          scheduler,
        )
      actor.continue(State(..state, cancel_kraken_refresh: cancel))
    }

    FetchListings, Waiting(_) -> {
      let owner = state.catalog.pid
      let subject = state.catalog.subject
      let #(pid, monitor) =
        spawn_monitor(fn() {
          // The fetch may block, so a separate process watches its owner.
          let worker = process.self()
          let _ = process.spawn_unlinked(fn() { watch_fetch(owner, worker) })
          let response = dependencies.fetch_listings()
          process.send(subject, ListingsFetched(worker, response))
        })
      actor.continue(
        State(..state, listings_fetch: Fetching(pid, monitor, None)),
      )
    }

    ListingsFetched(pid, response), Fetching(worker, monitor, _)
      if pid == worker
    ->
      actor.continue(
        State(
          ..state,
          listings_fetch: Fetching(worker, monitor, Some(response)),
        ),
      )

    WorkerExited(process.ProcessDown(monitor, pid, reason)),
      Fetching(worker, active_monitor, response)
      if pid == worker && monitor == active_monitor
    -> {
      // The local worker sends its result before exit. Finish on DOWN so there
      // is one completion per attempt even if it exits before sending a result.
      let state = case response {
        Some(response) ->
          apply_listings_response(state, dependencies, logger, response)
        None -> {
          log_fetch_failure(
            logger,
            "fetch worker exited: " <> string.inspect(reason),
          )
          state
        }
      }
      let cancel =
        schedule(state.catalog.subject, interval, FetchListings, scheduler)
      actor.continue(State(..state, listings_fetch: Waiting(Some(cancel))))
    }

    _, _ -> actor.continue(state)
  }
}

fn shutdown(
  state: State,
  dependencies: Dependencies,
  reason: process.ExitReason,
) -> actor.Next(State, Message) {
  state.cancel_kraken_refresh()

  case state.listings_fetch {
    Waiting(Some(cancel)) -> cancel()
    Waiting(None) -> Nil
    Fetching(pid, monitor, _) -> {
      process.kill(pid)
      await_exit(monitor)
    }
  }

  dependencies.replace_ticker_interests(set.new())
  case reason {
    process.Normal -> actor.stop()
    process.Killed -> exit(atom.create("killed"))
    process.Abnormal(reason) -> exit(reason)
  }
}

/// Waits for an exit notification from either the catalog actor or its fetch
/// worker. If the catalog's notification arrives first, kills the worker even
/// if the provider request is blocked.
fn watch_fetch(owner: Pid, worker: Pid) -> Nil {
  let owner_exit = process.monitor(owner)
  let worker_exit = process.monitor(worker)

  process.new_selector()
  |> process.select_specific_monitor(owner_exit, fn(_) { process.kill(worker) })
  |> process.select_specific_monitor(worker_exit, fn(_) { Nil })
  |> process.selector_receive_forever
}

/// Replaces the catalog listings and publishes a fresh snapshot when a
/// CoinMarketCap response passes validation. Logs failures and keeps the last
/// accepted listings and snapshot.
fn apply_listings_response(
  state: State,
  dependencies: Dependencies,
  logger: Logger,
  response: ListingsResponse,
) -> State {
  let listings = case response {
    Ok(CmcApiSuccess(_, listings)) -> validate_listings(listings)
    Ok(CmcApiError(status, _)) ->
      Error("CoinMarketCap API error " <> int.to_string(status.error_code))
    Error(error) -> Error(string.inspect(error))
  }

  case listings {
    Ok(listings) -> {
      let state = State(..state, listings:)
      refresh_snapshot(state, dependencies)
      state
    }
    Error(reason) -> {
      log_fetch_failure(logger, reason)
      state
    }
  }
}

/// Requires the expected number of listings, with distinct positive IDs and
/// positive ranks. Sorts by rank, then ID, and prepares a USD fallback quote
/// for each listing with a usable price.
fn validate_listings(
  listings: List(CmcCryptoCurrencyListing),
) -> Result(List(Listing), String) {
  let ids =
    listings
    |> list.map(fn(listing) { listing.id })
    |> set.from_list

  let has_expected_listing_count =
    list.length(listings) == expected_listing_count
  let has_expected_unique_id_count = set.size(ids) == expected_listing_count
  let has_positive_ids_and_ranks =
    list.all(listings, fn(listing) { listing.id > 0 && listing.cmc_rank > 0 })

  case
    has_expected_listing_count
    && has_expected_unique_id_count
    && has_positive_ids_and_ranks
  {
    True ->
      listings
      |> list.sort(fn(left, right) {
        int.compare(left.cmc_rank, right.cmc_rank)
        |> order.break_tie(int.compare(left.id, right.id))
      })
      |> list.map(fn(listing) {
        Listing(
          Crypto(
            listing.id,
            listing.name,
            listing.symbol,
            Some(listing.cmc_rank),
          ),
          cmc_quote(listing),
        )
      })
      |> Ok

    False -> Error("expected 100 distinct positive IDs with positive ranks")
  }
}

/// Builds a snapshot from the last accepted listings, choosing between cached
/// Kraken prices and CoinMarketCap fallbacks. Reconciles the catalog's Kraken
/// ticker interests and publishes the complete snapshot in one write.
/// Publication begins after the first valid listings response.
fn refresh_snapshot(state: State, dependencies: Dependencies) -> Nil {
  case state.listings {
    [] -> Nil
    listings -> {
      let now_ms = dependencies.now_ms()
      let #(symbols, entries) =
        list.map_fold(listings, set.new(), fn(symbols, listing) {
          let Listing(currency:, fallback:) = listing

          let kraken_symbol =
            kraken_symbol.new(
              #(currency.id, usd_id),
              dependencies.supports_symbol,
            )

          case kraken_symbol {
            Ok(pair) -> {
              let symbol = kraken_symbol.to_string(pair)
              let quote = kraken_quote(dependencies, pair, symbol)
              #(
                set.insert(symbols, symbol),
                Entry(currency, select_quote(quote, fallback, now_ms)),
              )
            }
            Error(Nil) -> #(symbols, Entry(currency, fallback))
          }
        })
      dependencies.replace_ticker_interests(symbols)
      single_value_store.write(state.catalog.store, entries)
      dependencies.on_publish(entries)
    }
  }
}

fn cmc_quote(listing: CmcCryptoCurrencyListing) -> Option(Quote) {
  let quote = {
    use quote <- result.try(
      list.find(listing.quote, fn(quote) { quote.id == usd_id }),
    )
    use price <- result.try(option.to_result(quote.price, Nil))
    use price <- result.map(positive_float.new(price))
    Quote(price:, source: CoinMarketCap, timestamp: quote.last_updated)
  }
  option.from_result(quote)
}

fn kraken_quote(
  dependencies: Dependencies,
  pair: KrakenSymbol,
  symbol: String,
) -> Option(Quote) {
  let quote = {
    use entry <- result.try(dependencies.get_price(symbol))
    use price <- result.map(kraken_symbol.apply_price_direction(
      pair,
      entry.price,
    ))
    Quote(price, Kraken, entry.timestamp)
  }
  option.from_result(quote)
}

/// Uses the sole available quote, or returns `None` if both are absent.
/// When both are available, prefers Kraken unless its quote is older than
/// `kraken_preference_ms` and the CoinMarketCap quote is strictly newer.
fn select_quote(
  kraken: Option(Quote),
  fallback: Option(Quote),
  now_ms: Int,
) -> Option(Quote) {
  case kraken, fallback {
    Some(live), Some(cmc)
      if now_ms - live.timestamp > kraken_preference_ms
      && cmc.timestamp > live.timestamp
    -> fallback
    Some(_), _ -> kraken
    None, _ -> fallback
  }
}

fn schedule(
  subject: Subject(Message),
  delay: Int,
  message: Message,
  scheduler: Option(Scheduler),
) -> CancelTimer {
  case scheduler {
    Some(schedule) -> schedule(delay, fn() { process.send(subject, message) })
    None -> {
      let timer = process.send_after(subject, delay, message)
      fn() {
        let _ = process.cancel_timer(timer)
        Nil
      }
    }
  }
}

fn await_exit(monitor: Monitor) -> Nil {
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive_forever
}

fn log_fetch_failure(logger: Logger, reason: String) -> Nil {
  logger
  |> logger.with("reason", reason)
  |> logger.warning("CoinMarketCap catalog refresh failed")
}

@external(erlang, "erlang", "spawn_monitor")
fn spawn_monitor(run: fn() -> Nil) -> #(Pid, Monitor)

// Preserve the exit reason while the actor is trapping exits.
@external(erlang, "erlang", "exit")
fn exit(reason: reason) -> actor.Next(State, Message)
