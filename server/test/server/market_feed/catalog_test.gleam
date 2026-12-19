import exception
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/httpc
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/set.{type Set}
import glight
import server/integrations/coin_market_cap/client.{
  type CmcRequestError, type CmcResponse, CmcApiError, CmcApiSuccess, CmcStatus,
  HttpError, JsonDecodeError,
} as cmc
import server/integrations/coin_market_cap/cmc_crypto_currency_listing.{
  type CmcCryptoCurrencyListing, CmcCryptoCurrencyListing, CmcListingQuote,
}
import server/integrations/kraken/price_store.{type PriceEntry, PriceEntry}
import server/market_feed/catalog.{Dependencies}
import server/market_feed/entry.{type Entry, Quote}
import server/support/cmc_listings.{complete_listings, listing}
import server/utils/logger.{type LogEntry}
import shared/currency.{Crypto}
import shared/numbers/positive_float
import shared/rates/rate_response.{CoinMarketCap, Kraken}

const bitcoin_id = 1

const litecoin_id = 2

const xrp_id = 52

const dogecoin_id = 74

const ethereum_id = 1027

const solana_id = 5426

const kraken_refresh_ms = 10_000

const default_cmc_refresh_ms = 300_000

const cmc_refresh_override_ms = 60_000

type ListingsFetch {
  ListingsFetch(
    worker: Pid,
    reply: Subject(
      Result(CmcResponse(List(CmcCryptoCurrencyListing)), CmcRequestError),
    ),
  )
}

type Fixture {
  Fixture(
    fetches: Subject(ListingsFetch),
    publications: Subject(List(Entry)),
    interests: Subject(#(Pid, Set(String))),
    timers: Subject(#(Int, fn() -> Nil)),
    cancellations: Subject(Int),
    warnings: Subject(LogEntry),
    market: Subject(MarketMessage),
  )
}

type Market {
  Market(now_ms: Int, prices: Dict(String, Option(PriceEntry)))
}

type MarketMessage {
  Read(Subject(Market))
  SetMarket(Subject(Nil), Market)
}

pub fn starts_unready_then_publishes_the_complete_ranked_catalog_test() {
  use _catalog, fixture <- with_catalog(None)
  let refresh_kraken = await_timer(fixture, kraken_refresh_ms)

  // The initial fetch is blocked until the test sends its reply.
  let initial_fetch = receive(fixture.fetches)
  refresh_kraken()
  let _ = await_timer(fixture, kraken_refresh_ms)
  assert process.receive(fixture.publications, 0) == Error(Nil)

  let listings =
    complete_listings([
      listing(bitcoin_id, 2, [usd_quote(Some(100.0), 120_000)]),
      listing(ethereum_id, 1, []),
      listing(xrp_id, 2, [usd_quote(Some(0.0), 120_000)]),
      listing(litecoin_id, 3, [usd_quote(Some(-1.0), 120_000)]),
      listing(dogecoin_id, 4, [usd_quote(None, 120_000)]),
      listing(solana_id, 5, [CmcListingQuote(2790, "EUR", Some(20.0), 120_000)]),
    ])
  // Reverse the provider order to exercise rank sorting and the ID tie-breaker.
  process.send(initial_fetch.reply, success(list.reverse(listings)))

  let _ = await_timer(fixture, default_cmc_refresh_ms)
  let entries = receive(fixture.publications)
  assert list.length(entries) == 100
  let assert [first, second, third, ..] = entries
  assert first.currency == Crypto(ethereum_id, "1027", "1027", Some(1))
  assert second.currency.id == bitcoin_id
  assert third.currency.id == xrp_id
  assert quote_for(entries, bitcoin_id)
    == Some(Quote(positive(100.0), CoinMarketCap, 120_000))

  // Missing and unusable USD quotes leave the corresponding assets unpriced.
  [ethereum_id, xrp_id, litecoin_id, dogecoin_id, solana_id]
  |> list.each(fn(id) {
    assert quote_for(entries, id) == None
  })
  assert process.receive(fixture.fetches, 0) == Error(Nil)
}

pub fn invalid_refreshes_preserve_the_snapshot_until_the_next_complete_response_test() {
  use _catalog, fixture <- with_catalog(Some(cmc_refresh_override_ms))
  let refresh_kraken = await_timer(fixture, kraken_refresh_ms)
  let initial_fetch = receive(fixture.fetches)
  let bitcoin = listing(bitcoin_id, 1, [])
  let valid_listings = complete_listings([bitcoin])
  let assert [_, second_listing, ..remaining_listings] = valid_listings
  process.send(initial_fetch.reply, success(valid_listings))

  let first_refresh = await_timer(fixture, cmc_refresh_override_ms)
  let original_entries = receive(fixture.publications)

  // Use the real decoder to produce the error the catalog receives.
  let malformed_quote_timestamp =
    "{
    \"status\": {\"error_code\": 0},
    \"data\": [{
      \"id\": 1,
      \"name\": \"Bitcoin\",
      \"symbol\": \"BTC\",
      \"slug\": \"bitcoin\",
      \"cmc_rank\": 1,
      \"last_updated\": \"2026-11-28T18:23:18.031Z\",
      \"quote\": [{
        \"id\": 2781,
        \"symbol\": \"USD\",
        \"price\": 42,
        \"last_updated\": \"invalid\"
      }]
    }]
  }"
  let assert Error(json.UnableToDecode([error]) as decode_error) =
    json.parse(
      malformed_quote_timestamp,
      cmc.cmc_response_decoder(
        decode.list(cmc_crypto_currency_listing.decoder()),
      ),
    )
  assert error.path == ["data", "0", "quote", "0", "last_updated"]

  let failed_responses = [
    // These responses have 99 and 101 otherwise valid listings.
    success([second_listing, ..remaining_listings]),
    success([listing(960_000, 101, []), ..valid_listings]),
    // Keep 100 rows while varying the ID or rank validation case.
    success([bitcoin, bitcoin, ..remaining_listings]),
    success([
      CmcCryptoCurrencyListing(..bitcoin, id: 0),
      second_listing,
      ..remaining_listings
    ]),
    success([
      CmcCryptoCurrencyListing(..bitcoin, id: -1),
      second_listing,
      ..remaining_listings
    ]),
    success([
      CmcCryptoCurrencyListing(..bitcoin, cmc_rank: 0),
      second_listing,
      ..remaining_listings
    ]),
    Error(JsonDecodeError(decode_error)),
    Error(HttpError(httpc.ResponseTimeout)),
    Ok(CmcApiError(CmcStatus(1008, Some("quota exhausted")), None)),
  ]

  // Each failure should avoid publishing and schedule a retry.
  let retry_after_failures =
    list.fold(failed_responses, first_refresh, fn(retry, response) {
      retry()
      let fetch = receive(fixture.fetches)
      process.send(fetch.reply, response)
      let _ = receive(fixture.warnings)
      let next_retry = await_timer(fixture, cmc_refresh_override_ms)
      assert process.receive(fixture.publications, 0) == Error(Nil)
      next_retry
    })

  // Periodic Kraken refreshes still publish the last accepted listings.
  refresh_kraken()
  let _ = await_timer(fixture, kraken_refresh_ms)
  assert receive(fixture.publications) == original_entries

  // The first complete response after the failures replaces the old membership.
  retry_after_failures()
  let recovery_fetch = receive(fixture.fetches)
  process.send(
    recovery_fetch.reply,
    success(complete_listings([listing(ethereum_id, 1, [])])),
  )
  let _ = await_timer(fixture, cmc_refresh_override_ms)
  let assert [entry, ..] = receive(fixture.publications)
  assert entry.currency.id == ethereum_id
}

pub fn refreshes_kraken_through_a_blocked_fetch_and_recovers_after_worker_exit_test() {
  use catalog, fixture <- with_catalog(Some(cmc_refresh_override_ms))
  let refresh_kraken = await_timer(fixture, kraken_refresh_ms)
  let initial_fetch = receive(fixture.fetches)
  let listings =
    complete_listings([
      listing(bitcoin_id, 1, [usd_quote(Some(10.0), 120_000)]),
      listing(ethereum_id, 2, []),
      listing(xrp_id, 3, [usd_quote(Some(2.0), 120_000)]),
      listing(litecoin_id, 4, [usd_quote(Some(5.0), 120_000)]),
    ])

  // Kraken's BTC quote still wins at exactly 60 seconds. ETH needs a reciprocal.
  // XRP falls back to CoinMarketCap because its reciprocal would overflow.
  set_market(fixture, 160_000, [
    #("BTC/USD", Some(PriceEntry(positive(11.0), 100_000))),
    #("USD/ETH", Some(PriceEntry(positive(0.25), 100_001))),
    #("USD/XRP", Some(PriceEntry(positive(1.0e-310), 100_002))),
    #("LTC/USD", Some(PriceEntry(positive(6.0), 120_001))),
  ])
  process.send(initial_fetch.reply, success(listings))
  let refresh_cmc = await_timer(fixture, cmc_refresh_override_ms)
  assert receive(fixture.interests)
    == #(
      catalog.pid,
      set.from_list(["BTC/USD", "USD/ETH", "USD/XRP", "LTC/USD"]),
    )
  let entries = receive(fixture.publications)
  assert quote_for(entries, bitcoin_id)
    == Some(Quote(positive(11.0), Kraken, 100_000))
  assert quote_for(entries, ethereum_id)
    == Some(Quote(positive(4.0), Kraken, 100_001))
  assert quote_for(entries, xrp_id)
    == Some(Quote(positive(2.0), CoinMarketCap, 120_000))

  // Leave the second fetch blocked while Kraken continues refreshing.
  refresh_cmc()
  let blocked_fetch = receive(fixture.fetches)

  // Kraken refreshes while that fetch is blocked. BTC switches to the newer
  // fallback, LTC keeps its newer Kraken quote, and XRP's pair disappears.
  set_market(fixture, 180_002, [
    #("BTC/USD", Some(PriceEntry(positive(11.0), 100_000))),
    #("USD/ETH", Some(PriceEntry(positive(0.25), 100_001))),
    #("LTC/USD", Some(PriceEntry(positive(6.0), 120_001))),
  ])
  refresh_kraken()
  let refresh_kraken = await_timer(fixture, kraken_refresh_ms)
  assert receive(fixture.interests)
    == #(catalog.pid, set.from_list(["BTC/USD", "USD/ETH", "LTC/USD"]))
  let entries = receive(fixture.publications)
  assert quote_for(entries, bitcoin_id)
    == Some(Quote(positive(10.0), CoinMarketCap, 120_000))
  assert quote_for(entries, ethereum_id)
    == Some(Quote(positive(4.0), Kraken, 100_001))
  assert quote_for(entries, litecoin_id)
    == Some(Quote(positive(6.0), Kraken, 120_001))

  // When ETH/USD appears, the catalog replaces its interest in the reverse pair.
  set_market(fixture, 180_003, [
    #("ETH/USD", Some(PriceEntry(positive(9.0), 180_003))),
    #("USD/ETH", Some(PriceEntry(positive(0.25), 100_001))),
  ])
  refresh_kraken()
  let refresh_kraken = await_timer(fixture, kraken_refresh_ms)
  assert receive(fixture.interests)
    == #(catalog.pid, set.from_list(["ETH/USD"]))
  let entries = receive(fixture.publications)
  assert quote_for(entries, bitcoin_id)
    == Some(Quote(positive(10.0), CoinMarketCap, 120_000))
  assert quote_for(entries, ethereum_id)
    == Some(Quote(positive(9.0), Kraken, 180_003))
  assert process.receive(fixture.fetches, 0) == Error(Nil)

  // Simulate a worker that exits without returning a CoinMarketCap response.
  process.kill(blocked_fetch.worker)
  let _ = receive(fixture.warnings)
  let retry_cmc = await_timer(fixture, cmc_refresh_override_ms)
  assert process.receive(fixture.publications, 0) == Error(Nil)

  // Kraken still updates during the retry delay, and the old fallback survives.
  set_market(fixture, 180_004, [
    #("ETH/USD", Some(PriceEntry(positive(10.0), 180_004))),
  ])
  refresh_kraken()
  let _ = await_timer(fixture, kraken_refresh_ms)
  assert receive(fixture.interests)
    == #(catalog.pid, set.from_list(["ETH/USD"]))
  let entries = receive(fixture.publications)
  assert quote_for(entries, ethereum_id)
    == Some(Quote(positive(10.0), Kraken, 180_004))
  assert quote_for(entries, bitcoin_id)
    == Some(Quote(positive(10.0), CoinMarketCap, 120_000))

  // A successful retry replaces the fallback and drops ETH from the catalog.
  retry_cmc()
  let recovery_fetch = receive(fixture.fetches)
  process.send(
    recovery_fetch.reply,
    success(
      complete_listings([
        listing(bitcoin_id, 1, [usd_quote(Some(12.0), 180_004)]),
      ]),
    ),
  )
  let _ = await_timer(fixture, cmc_refresh_override_ms)
  assert receive(fixture.interests) == #(catalog.pid, set.new())
  let entries = receive(fixture.publications)
  assert quote_for(entries, bitcoin_id)
    == Some(Quote(positive(12.0), CoinMarketCap, 180_004))
}

pub fn shutdown_waits_for_blocked_worker_and_cleans_up_test() {
  use catalog, fixture <- with_catalog(None)
  let _ = await_timer(fixture, kraken_refresh_ms)
  let blocked_fetch = receive(fixture.fetches)
  assert process.is_alive(blocked_fetch.worker)

  shutdown_catalog(catalog.pid)
  assert !process.is_alive(blocked_fetch.worker)
  assert !process.is_alive(catalog.pid)
  assert receive(fixture.cancellations) == kraken_refresh_ms
  assert receive(fixture.interests) == #(catalog.pid, set.new())
}

pub fn normal_linked_exit_leaves_the_catalog_running_test() {
  use catalog, fixture <- with_catalog(None)
  let refresh_kraken = await_timer(fixture, kraken_refresh_ms)
  let blocked_fetch = receive(fixture.fetches)

  let _ =
    process.spawn_unlinked(fn() {
      let assert True = process.link(catalog.pid)
      process.send_exit(catalog.pid)
      // The catalog receives both signals from the same process in order.
      refresh_kraken()
    })

  let _ = await_timer(fixture, kraken_refresh_ms)
  assert process.is_alive(blocked_fetch.worker)
}

pub fn abnormal_linked_exit_cleans_up_and_preserves_the_reason_test() {
  let reason = atom.create("linked_peer_failed")
  let assert process.Abnormal(actual) =
    catalog_exit_after_linked_peer_exits(fn(peer) {
      process.send_abnormal_exit(peer, reason)
    })
  assert decode.run(actual, atom.decoder()) == Ok(reason)
}

pub fn killed_linked_peer_cleans_up_and_preserves_the_reason_test() {
  assert catalog_exit_after_linked_peer_exits(process.kill) == process.Killed
}

fn catalog_exit_after_linked_peer_exits(
  exit_peer: fn(Pid) -> Nil,
) -> process.ExitReason {
  use catalog, fixture <- with_catalog(None)
  let _ = await_timer(fixture, kraken_refresh_ms)
  let initial_fetch = receive(fixture.fetches)
  set_market(fixture, 160_000, [#("BTC/USD", None)])
  process.send(
    initial_fetch.reply,
    success(complete_listings([listing(bitcoin_id, 1, [])])),
  )
  let refresh_listings = await_timer(fixture, default_cmc_refresh_ms)
  assert receive(fixture.interests)
    == #(catalog.pid, set.from_list(["BTC/USD"]))

  refresh_listings()
  let blocked_fetch = receive(fixture.fetches)
  use <- exception.defer(fn() { process.kill(blocked_fetch.worker) })

  process.unlink(catalog.pid)
  let catalog_exit =
    process.new_selector()
    |> process.select_specific_monitor(process.monitor(catalog.pid), fn(down) {
      down.reason
    })
  let linked = process.new_subject()
  let peer =
    process.spawn_unlinked(fn() {
      let assert True = process.link(catalog.pid)
      process.send(linked, Nil)
      process.sleep_forever()
    })
  use <- exception.defer(fn() { process.kill(peer) })
  let Nil = receive(linked)

  exit_peer(peer)
  let assert Ok(reason) = process.selector_receive(catalog_exit, 1000)
  assert !process.is_alive(blocked_fetch.worker)
  assert receive(fixture.cancellations) == kraken_refresh_ms
  assert receive(fixture.interests) == #(catalog.pid, set.new())
  reason
}

pub fn catalog_death_terminates_its_blocked_fetch_before_restart_test() {
  use catalog, fixture <- with_catalog(None)
  let ListingsFetch(worker, _) = receive(fixture.fetches)
  // Clean up the blocked worker even if the assertion below fails.
  use <- exception.defer(fn() { process.kill(worker) })
  let worker_exit =
    process.new_selector()
    |> process.select_specific_monitor(process.monitor(worker), fn(_) { Nil })

  // Unlink the test process so a forced catalog exit leaves the test running.
  process.unlink(catalog.pid)
  process.kill(catalog.pid)
  assert process.selector_receive(worker_exit, 1000) == Ok(Nil)
  assert !process.is_alive(catalog.pid)

  use _restarted, restart_fixture <- with_catalog(None)
  let _ = await_timer(restart_fixture, kraken_refresh_ms)
  let restart_fetch = receive(restart_fixture.fetches)
  process.send(restart_fetch.reply, success(complete_listings([])))
  let _ = await_timer(restart_fixture, default_cmc_refresh_ms)
  let entries = receive(restart_fixture.publications)
  assert list.length(entries) == 100
}

pub fn rejects_nonpositive_refresh_intervals_test() {
  let dependencies =
    Dependencies(
      fetch_listings: fn() { panic as "Unexpected fetch" },
      supports_symbol: fn(_) { False },
      get_price: fn(_) { Error(Nil) },
      replace_ticker_interests: fn(_) { Nil },
      now_ms: fn() { 0 },
      on_publish: fn(_) { Nil },
    )
  [0, -60_000]
  |> list.each(fn(value) {
    assert catalog.start_with_dependencies(
        dependencies,
        logger.noop(),
        Some(value),
        None,
        None,
      )
      == Error(catalog.InvalidRefreshInterval)
  })
}

pub fn rejects_already_registered_name_until_previous_catalog_exits_test() {
  let dependencies =
    Dependencies(
      fetch_listings: fn() { process.receive_forever(process.new_subject()) },
      supports_symbol: fn(_) { False },
      get_price: fn(_) { Error(Nil) },
      replace_ticker_interests: fn(_) { Nil },
      now_ms: fn() { 0 },
      on_publish: fn(_) { Nil },
    )
  let name = process.new_name("market_catalog_collision_test")
  let assert Ok(first) =
    catalog.start_with_dependencies(
      dependencies,
      logger.noop(),
      None,
      Some(name),
      None,
    )
  use <- exception.defer(fn() {
    case process.is_alive(first.pid) {
      True -> shutdown_catalog(first.pid)
      False -> Nil
    }
  })

  assert process.named(name) == Ok(first.pid)
  assert catalog.start_with_dependencies(
      dependencies,
      logger.noop(),
      None,
      Some(name),
      None,
    )
    == Error(catalog.AlreadyRegistered)

  shutdown_catalog(first.pid)
  let assert Ok(second) =
    catalog.start_with_dependencies(
      dependencies,
      logger.noop(),
      None,
      Some(name),
      None,
    )
  use <- exception.defer(fn() { shutdown_catalog(second.pid) })
  assert process.named(name) == Ok(second.pid)
  assert second.pid != first.pid
}

fn with_catalog(interval, run) {
  let assert Ok(market) =
    actor.new(Market(0, dict.new()))
    |> actor.on_message(fn(state, message) {
      case message {
        Read(reply) -> {
          process.send(reply, state)
          actor.continue(state)
        }
        SetMarket(reply, state) -> {
          process.send(reply, Nil)
          actor.continue(state)
        }
      }
    })
    |> actor.start

  let fixture =
    Fixture(
      fetches: process.new_subject(),
      publications: process.new_subject(),
      interests: process.new_subject(),
      timers: process.new_subject(),
      cancellations: process.new_subject(),
      warnings: process.new_subject(),
      market: market.data,
    )
  let dependencies =
    Dependencies(
      fetch_listings: fn() {
        let reply = process.new_subject()
        process.send(fixture.fetches, ListingsFetch(process.self(), reply))
        process.selector_receive_forever(process.select(
          process.new_selector(),
          reply,
        ))
      },
      supports_symbol: fn(symbol) {
        // A pair can be supported before it has a price in the cache.
        dict.has_key(read_market(fixture).prices, symbol)
      },
      get_price: fn(symbol) {
        case dict.get(read_market(fixture).prices, symbol) {
          Ok(Some(entry)) -> Ok(entry)
          _ -> Error(Nil)
        }
      },
      replace_ticker_interests: fn(symbols) {
        process.send(fixture.interests, #(process.self(), symbols))
      },
      now_ms: fn() { read_market(fixture).now_ms },
      on_publish: process.send(fixture.publications, _),
    )
  let logger =
    logger.factory_with_sink(glight.Warning, process.send(fixture.warnings, _))
    |> logger.with_source("market_catalog")
  let scheduler = fn(delay, callback) {
    process.send(fixture.timers, #(delay, callback))
    fn() { process.send(fixture.cancellations, delay) }
  }
  let assert Ok(catalog) =
    catalog.start_with_dependencies(
      dependencies,
      logger,
      interval,
      None,
      Some(scheduler),
    )
  use <- exception.defer(fn() {
    shutdown_catalog(catalog.pid)
    process.unlink(market.pid)
    process.kill(market.pid)
  })
  run(catalog, fixture)
}

fn shutdown_catalog(pid: Pid) -> Nil {
  process.unlink(pid)
  let monitor = process.monitor(pid)
  process.send_abnormal_exit(pid, atom.create("shutdown"))
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(1000)
  Nil
}

fn read_market(fixture: Fixture) -> Market {
  process.call(fixture.market, 1000, Read)
}

fn set_market(
  fixture: Fixture,
  now_ms: Int,
  prices: List(#(String, Option(PriceEntry))),
) {
  process.call(fixture.market, 1000, SetMarket(
    _,
    Market(now_ms, dict.from_list(prices)),
  ))
}

fn receive(subject: Subject(a)) -> a {
  let assert Ok(value) = process.receive(subject, 1000)
  value
}

// Observe the scheduled timer without firing it. After a refresh, this also
// tells the test the actor has finished processing that refresh.
fn await_timer(fixture: Fixture, delay: Int) -> fn() -> Nil {
  let #(actual, fire) = receive(fixture.timers)
  assert actual == delay
  fire
}

fn quote_for(entries: List(Entry), id: Int) {
  let assert Ok(entry) =
    list.find(entries, fn(entry) { entry.currency.id == id })
  entry.quote
}

fn usd_quote(price, timestamp) {
  CmcListingQuote(2781, "USD", price, timestamp)
}

fn positive(price) {
  positive_float.from_float_unsafe(price)
}

fn success(
  listings,
) -> Result(CmcResponse(List(CmcCryptoCurrencyListing)), CmcRequestError) {
  Ok(CmcApiSuccess(CmcStatus(0, None), listings))
}
