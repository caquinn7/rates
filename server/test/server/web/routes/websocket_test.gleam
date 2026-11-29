import exception
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/http/request
import gleam/httpc
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor.{type StartError, type Started, InitTimeout}
import gleam/result
import gleam/string
import glight
import mist
import server/currencies/currency_repository.{CurrencyRepository}
import server/currencies/currency_symbol_cache
import server/integrations/coin_market_cap/client.{
  type CmcRequestError, type CmcResponse, CmcApiSuccess, CmcStatus, HttpError,
}
import server/integrations/coin_market_cap/cmc_conversion.{
  type CmcConversion, CmcConversion, QuoteItem,
}
import server/integrations/coin_market_cap/cmc_crypto_currency_listing.{
  type CmcCryptoCurrencyListing, CmcCryptoCurrencyListing,
}
import server/integrations/kraken/internal/session as kraken_session
import server/integrations/kraken/pair_store
import server/integrations/kraken/price_store
import server/integrations/kraken/symbol as kraken_symbol
import server/market_catalog
import server/market_feed
import server/market_feed/publisher.{type Publisher}
import server/rates/internal/cmc_rate_handler.{type RequestCmcConversion}
import server/rates/internal/kraken_interface.{
  type KrakenInterface, KrakenInterface,
}
import server/rates/subscriber.{type RateSubscriber, type SubscriptionResult}
import server/rates/subscriber_config
import server/rates/subscriber_factory.{type SubscriberFactory}
import server/services.{Services}
import server/support/cmc_listings
import server/support/kraken_fixture
import server/support/market_socket_fixture
import server/utils/logger.{type LogEntry, type Logger, LogEntry}
import server/utils/retry
import server/utils/time
import server/web/router
import server/web/routes/websocket
import shared/currency.{Crypto, Fiat}
import shared/numbers/positive_float
import shared/rates/rate_request.{RateRequest}
import shared/rates/rate_response.{CoinMarketCap, RateResponse}
import shared/subscriptions/subscription_id.{type SubscriptionId}
import shared/subscriptions/subscription_request.{SubscriptionRequest}
import shared/websocket_request
import shared/websocket_response.{
  type WebsocketResponse, CurrencyNotFound, ProtocolError, RateUnavailable,
  SubscriptionFailed, SubscriptionUpdate,
}
import stratus

type BrowserMessage {
  Send(String)
  Close
}

const bitcoin_id = 1

const ethereum_id = 1027

const usd_id = 2781

pub fn closing_one_browser_preserves_shared_symbol_until_last_browser_closes_test() {
  use kraken, requests <- kraken_fixture.with_kraken
  use url, subscribers <- with_application(kraken.data)
  use first, first_replies <- with_browser(url)
  use second, second_replies <- with_browser(url)

  browser_subscribe(first, [#("first", bitcoin_id)])
  let first_subscriber = unwrap(process.receive(subscribers, 1000))
  let _ = unwrap(process.receive(first_replies, 1000))

  let assert kraken_fixture.TickerSubscribe(["BTC/USD"], _) =
    await_ticker_request(requests)

  // The second browser should share the upstream ticker started by the first.
  browser_subscribe(second, [#("second", bitcoin_id)])
  let second_subscriber = unwrap(process.receive(subscribers, 1000))
  let _ = unwrap(process.receive(second_replies, 1000))

  assert_no_ticker_request(requests, 100)

  // The second browser still needs BTC/USD after the first subscriber exits.
  browser_close(first)
  await_dead(first_subscriber)

  assert_no_ticker_request(requests, 150)
  assert process.is_alive(second_subscriber)

  browser_close(second)
  await_dead(second_subscriber)

  assert await_ticker_request(requests)
    == kraken_fixture.TickerUnsubscribe(["BTC/USD"])
  assert process.is_alive(kraken.pid)
}

pub fn stopping_or_restarting_the_catalog_preserves_the_converters_ticker_test() {
  use kraken, requests <- kraken_fixture.with_kraken
  use url, subscribers <- with_application(kraken.data)
  use browser, replies <- with_browser(url)

  // Let the converter establish the BTC/USD subscription before the catalog
  // adds its own reference.
  browser_subscribe(browser, [#("bitcoin", bitcoin_id)])
  let subscriber = unwrap(process.receive(subscribers, 1000))
  let _ = unwrap(process.receive(replies, 1000))
  let assert kraken_fixture.TickerSubscribe(["BTC/USD"], _) =
    await_ticker_request(requests)

  let dependencies =
    market_catalog.Dependencies(
      fetch_listings: fn() {
        Ok(CmcApiSuccess(
          CmcStatus(0, None),
          cmc_listings.complete_listings([
            cmc_listings.listing(bitcoin_id, 1, []),
            cmc_listings.listing(ethereum_id, 2, []),
          ]),
        ))
      },
      supports_symbol: pair_store.exists(kraken.data.pair_store, _),
      get_price: price_store.get_price(kraken.data.price_store, _),
      replace_ticker_interests: fn(symbols) {
        process.send(
          kraken.data.subject,
          kraken_session.ReplaceTickerInterests(process.self(), symbols),
        )
      },
      now_ms: time.system_time_ms,
      on_publish: fn(_) { Nil },
    )

  // Capture the periodic Kraken refresh so the test can trigger it on demand.
  let refreshes = process.new_subject()
  let scheduler = fn(delay, callback) {
    case delay == 10_000 {
      True -> process.send(refreshes, callback)
      False -> Nil
    }
    fn() { Nil }
  }
  let start_catalog = fn() {
    let catalog =
      unwrap(market_catalog.start_with_dependencies(
        dependencies,
        logger.new(),
        None,
        Some(scheduler),
      ))
    // Only ETH/USD needs a new upstream subscription.
    let assert kraken_fixture.TickerSubscribe(["ETH/USD"], _) =
      await_ticker_request(requests)

    // Reconcile the same pairs again to check that the catalog holds one
    // reference per pair. The next timer marks the end of this refresh.
    let refresh = unwrap(process.receive(refreshes, 1000))
    refresh()
    let _ = unwrap(process.receive(refreshes, 1000))
    catalog
  }

  // Both a graceful stop and a forced exit should release the catalog-only
  // ETH/USD ticker while the converter still uses BTC/USD.
  let first = start_catalog()
  market_catalog.stop(first.data)
  assert await_ticker_request(requests)
    == kraken_fixture.TickerUnsubscribe(["ETH/USD"])

  let second = start_catalog()
  stop_process(second.pid)
  assert await_ticker_request(requests)
    == kraken_fixture.TickerUnsubscribe(["ETH/USD"])

  let third = start_catalog()
  use <- exception.defer(fn() { market_catalog.stop(third.data) })
  assert process.is_alive(subscriber)
  assert market_catalog.snapshot(first.data) == Error(market_catalog.Stopped)
  assert market_catalog.snapshot(second.data) == Error(market_catalog.Stopped)

  // The restarted catalog now holds BTC/USD even after the browser closes.
  browser_close(browser)
  await_dead(subscriber)
  assert_no_ticker_request(requests, 100)

  market_catalog.stop(third.data)
  let releases = [
    await_ticker_request(requests),
    await_ticker_request(requests),
  ]
  assert list.contains(releases, kraken_fixture.TickerUnsubscribe(["BTC/USD"]))
  assert list.contains(releases, kraken_fixture.TickerUnsubscribe(["ETH/USD"]))
  assert process.is_alive(kraken.pid)
}

pub fn market_sockets_receive_shared_frames_without_additional_provider_work_test() {
  // Provider load must stay fixed as clients connect and disconnect. Exercise
  // the real route with provider fixtures because correct frames alone would
  // still pass if each connection made extra requests or ticker subscriptions.
  use kraken, requests <- kraken_fixture.with_kraken
  use feed <- with_market_fixture(kraken.data)
  use url, port <- with_market_application(kraken.data, Some(feed.publisher))

  let initial_reply = unwrap(process.receive(feed.fetches, 1000))
  assert market_upgrade_status(url) == 503
  complete_market_fetch(initial_reply, sample_market_listings())
  let next_fetch = unwrap(process.receive(feed.listings_refreshes, 1000))
  await_condition(fn() { publisher.is_ready(feed.publisher) })
  let subscriptions = [
    await_ticker_request(requests),
    await_ticker_request(requests),
  ]
  let symbols =
    list.map(subscriptions, fn(request) {
      let assert kraken_fixture.TickerSubscribe([symbol], _) = request
      symbol
    })
  assert list.sort(symbols, string.compare) == ["BTC/USD", "ETH/USD"]

  use first, first_frames <- with_browser(url <> "/ws/market")
  use second, second_frames <- with_browser(url <> "/ws/market")
  let initial = unwrap(process.receive(first_frames, 1000))
  assert initial == unwrap(process.receive(second_frames, 1000))
  assert market_frame(initial) == #("snapshot", 1, 1)

  let #(headers, first_opcode, reply_opcode, payload) =
    market_socket_fixture.ping_reply(port)
  assert string.starts_with(headers, "HTTP/1.1 101 ")
  assert first_opcode == 1
  assert reply_opcode == 10
  assert payload == <<"x">>

  await_condition(fn() {
    list.length(monitored_processes(publisher.process_id(feed.publisher))) == 2
  })
  assert_no_ticker_request(requests, 100)
  assert process.receive(feed.fetches, 0) == Error(Nil)

  // A second CoinMarketCap publication can race a new connection and does
  // not require a scheduled Kraken refresh.
  next_fetch()
  let reply = unwrap(process.receive(feed.fetches, 1000))
  let assert [bitcoin, ..rest] = sample_market_listings()
  complete_market_fetch(reply, [
    CmcCryptoCurrencyListing(..bitcoin, name: "Bitcoin updated"),
    ..rest
  ])
  use joining, joining_frames <- with_browser(url <> "/ws/market")
  let assert #("snapshot", 1, revision) =
    market_frame(unwrap(process.receive(joining_frames, 1000)))
  case revision {
    1 -> {
      assert market_frame(unwrap(process.receive(joining_frames, 1000)))
        == #("delta", 1, 2)
    }
    _ -> {
      assert revision == 2
    }
  }
  let delta = unwrap(process.receive(first_frames, 1000))
  assert delta == unwrap(process.receive(second_frames, 1000))
  assert market_frame(delta) == #("delta", 1, 2)
  let _ = unwrap(process.receive(feed.listings_refreshes, 1000))

  // Abrupt TCP closure removes the socket from the publisher's monitor set.
  stop_process(first.pid)
  await_condition(fn() {
    list.length(monitored_processes(publisher.process_id(feed.publisher))) == 2
  })
  use reconnected, reconnect_frames <- with_browser(url <> "/ws/market")
  assert market_frame(unwrap(process.receive(reconnect_frames, 1000)))
    == #("snapshot", 1, 2)

  browser_close(second)
  await_dead(second.pid)
  Send("subscribe")
  |> stratus.to_user_message
  |> process.send(joining.data, _)
  await_dead(joining.pid)
  assert process.is_alive(reconnected.pid)
  assert_no_ticker_request(requests, 100)
  assert process.receive(feed.fetches, 0) == Error(Nil)
}

pub fn market_route_returns_503_when_disabled_test() {
  use kraken, _ <- kraken_fixture.with_kraken
  use url, _ <- with_market_application(kraken.data, None)
  assert market_upgrade_status(url) == 503
}

pub fn catalog_exit_closes_an_idle_market_socket_but_preserves_the_converter_test() {
  assert_market_failure_preserves_converter(fn(feed) { feed.catalog })
}

pub fn publisher_exit_closes_an_idle_market_socket_but_preserves_the_converter_test() {
  assert_market_failure_preserves_converter(fn(feed) {
    publisher.process_id(feed.publisher)
  })
}

fn assert_market_failure_preserves_converter(
  failing_process: fn(MarketFixture) -> Pid,
) {
  use kraken, requests <- kraken_fixture.with_kraken
  use feed <- with_market_fixture(kraken.data)
  use url, _ <- with_market_application(kraken.data, Some(feed.publisher))
  use browser, converter_frames <- with_browser(url <> "/ws")

  browser_subscribe(browser, [#("before", bitcoin_id)])
  let assert SubscriptionUpdate(_, _) =
    converter_frame(unwrap(process.receive(converter_frames, 1000)))
  let assert kraken_fixture.TickerSubscribe(["BTC/USD"], _) =
    await_ticker_request(requests)

  complete_market_fetch(
    unwrap(process.receive(feed.fetches, 1000)),
    sample_market_listings(),
  )
  await_condition(fn() { publisher.is_ready(feed.publisher) })
  let assert kraken_fixture.TickerSubscribe(["ETH/USD"], _) =
    await_ticker_request(requests)
  use market, market_frames <- with_browser(url <> "/ws/market")
  assert market_frame(unwrap(process.receive(market_frames, 1000)))
    == #("snapshot", 1, 1)

  process.kill(failing_process(feed))
  await_dead(market.pid)
  assert market_upgrade_status(url) == 503
  assert await_ticker_request(requests)
    == kraken_fixture.TickerUnsubscribe(["ETH/USD"])

  browser_subscribe(browser, [#("after", bitcoin_id)])
  let expected_id = subscription_id.from_string_unsafe("after")
  let assert Ok(_) =
    retry.attempt(
      fn() {
        case process.receive(converter_frames, 100) {
          Ok(text) ->
            case converter_frame(text) {
              SubscriptionUpdate(id, _) if id == expected_id -> Ok(Nil)
              _ -> Error(Nil)
            }
          Error(Nil) -> Error(Nil)
        }
      },
      10,
      0,
    )
  assert process.is_alive(browser.pid)
}

type MarketFixture {
  MarketFixture(
    publisher: Publisher,
    catalog: Pid,
    fetches: Subject(
      Subject(
        Result(CmcResponse(List(CmcCryptoCurrencyListing)), CmcRequestError),
      ),
    ),
    listings_refreshes: Subject(fn() -> Nil),
  )
}

fn with_market_fixture(kraken: kraken_session.SessionHandle, run) {
  let started = process.new_subject()
  let fetches = process.new_subject()
  let listings_refreshes = process.new_subject()
  let feed =
    unwrap(
      market_feed.start_with_catalog(logger.new(), fn(on_publish) {
        let dependencies =
          market_catalog.Dependencies(
            fetch_listings: fn() {
              let reply = process.new_subject()
              process.send(fetches, reply)
              process.new_selector()
              |> process.select(reply)
              |> process.selector_receive_forever
            },
            supports_symbol: pair_store.exists(kraken.pair_store, _),
            get_price: price_store.get_price(kraken.price_store, _),
            replace_ticker_interests: fn(symbols) {
              process.send(
                kraken.subject,
                kraken_session.ReplaceTickerInterests(process.self(), symbols),
              )
            },
            now_ms: time.system_time_ms,
            on_publish:,
          )
        let scheduler = fn(delay, callback) {
          case delay == 300_000 {
            True -> process.send(listings_refreshes, callback)
            False -> Nil
          }
          fn() { Nil }
        }
        market_catalog.start_with_dependencies(
          dependencies,
          logger.new(),
          None,
          Some(scheduler),
        )
        |> result.map(fn(catalog) {
          process.send(started, catalog.pid)
          catalog
        })
      }),
    )
  let catalog = unwrap(process.receive(started, 1000))
  use <- exception.defer(fn() {
    publisher.stop(feed)
    await_dead(catalog)
  })
  run(MarketFixture(feed, catalog, fetches, listings_refreshes))
}

fn with_market_application(kraken, feed, run) {
  let cache_ready = process.new_subject()
  let cache_owner =
    process.spawn(fn() {
      let cache =
        unwrap(currency_symbol_cache.new(fn(_) { [] }, fn(_) { Error(Nil) }))
      process.send(cache_ready, cache)
      process.sleep_forever()
    })
  use <- exception.defer(fn() { stop_process(cache_owner) })
  let cache = unwrap(process.receive(cache_ready, 1000))
  let subscribers = process.new_subject()
  let kraken_interface = create_kraken_interface(kraken, subscribers)
  let services =
    Services(
      currency_repository: CurrencyRepository(
        insert: fn(_) { panic },
        get_by_id: fn(_) { panic },
        get_by_symbol: fn(_) { panic },
        get_all: fn() { panic },
      ),
      currency_symbol_cache: cache,
      create_rate_subscriber: fn(id, reply) {
        create_rate_subscriber(id, reply, kraken_interface)
      },
      market_feed: feed,
      logger: logger.new(),
    )
  with_http_application(
    router.route_request(_, "market-test-secret", services),
    run,
  )
}

fn complete_market_fetch(reply, listings) {
  process.send(reply, Ok(CmcApiSuccess(CmcStatus(0, None), listings)))
}

fn sample_market_listings() {
  cmc_listings.complete_listings([
    cmc_listings.listing(bitcoin_id, 1, []),
    cmc_listings.listing(ethereum_id, 2, []),
  ])
}

fn market_upgrade_status(url: String) -> Int {
  let req =
    request.to(url <> "/ws/market")
    |> unwrap
    |> request.set_header("connection", "Upgrade")
    |> request.set_header("upgrade", "websocket")
    |> request.set_header("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ==")
    |> request.set_header("sec-websocket-version", "13")
  let response =
    httpc.configure()
    |> httpc.timeout(1000)
    |> httpc.dispatch(req)
    |> unwrap
  response.status
}

fn market_frame(text: String) -> #(String, Int, Int) {
  let decoder = {
    use kind <- decode.field("type", decode.string)
    use version <- decode.field("version", decode.int)
    use revision <- decode.field("revision", decode.int)
    decode.success(#(kind, version, revision))
  }
  unwrap(json.parse(text, decoder))
}

fn converter_frame(text: String) -> WebsocketResponse {
  unwrap(json.parse(text, websocket_response.decoder()))
}

fn await_condition(condition: fn() -> Bool) -> Nil {
  fn() {
    case condition() {
      True -> Ok(Nil)
      False -> Error(Nil)
    }
  }
  |> retry.attempt(100, 10)
  |> unwrap
}

@external(erlang, "process_test_ffi", "monitored_processes")
fn monitored_processes(pid: Pid) -> List(Pid)

pub fn abrupt_browser_tcp_disconnect_cancels_all_its_subscriptions_test() {
  use kraken, requests <- kraken_fixture.with_kraken
  use url, subscribers <- with_application(kraken.data)
  use browser, replies <- with_browser(url)

  browser_subscribe(browser, [
    #("bitcoin", bitcoin_id),
    #("ethereum", ethereum_id),
  ])
  let first_subscriber = unwrap(process.receive(subscribers, 1000))
  let second_subscriber = unwrap(process.receive(subscribers, 1000))

  let _ = unwrap(process.receive(replies, 1000))
  let _ = unwrap(process.receive(replies, 1000))

  let assert kraken_fixture.TickerSubscribe([first_symbol], _) =
    await_ticker_request(requests)
  let assert kraken_fixture.TickerSubscribe([second_symbol], _) =
    await_ticker_request(requests)
  assert list.sort([first_symbol, second_symbol], string.compare)
    == ["BTC/USD", "ETH/USD"]

  // No WebSocket close frame: killing the client closes the underlying TCP socket.
  stop_process(browser.pid)
  await_dead(first_subscriber)
  await_dead(second_subscriber)

  // The two subscriber processes can release their tickers in either order.
  let cancelled = [
    await_ticker_request(requests),
    await_ticker_request(requests),
  ]
  assert list.contains(cancelled, kraken_fixture.TickerUnsubscribe(["BTC/USD"]))
  assert list.contains(cancelled, kraken_fixture.TickerUnsubscribe(["ETH/USD"]))
  assert process.is_alive(kraken.pid)
}

pub fn subscriber_start_failure_closes_socket_and_stops_partial_batch_test() {
  let interest_changes = process.new_subject()
  let price = positive_float.from_float_unsafe(100_000.0)
  let kraken_interface =
    KrakenInterface(
      get_kraken_symbol: kraken_symbol.new(_, fn(_) { True }),
      subscribe: fn(symbol) {
        process.send(interest_changes, #(True, kraken_symbol.to_string(symbol)))
      },
      unsubscribe: fn(symbol) {
        process.send(interest_changes, #(False, kraken_symbol.to_string(symbol)))
      },
      check_for_price: fn(_) { Ok(price_store.PriceEntry(price, 100)) },
    )
  // Fail the second subscriber's startup after the first has started.
  let failing_id = subscription_id.from_string_unsafe("unavailable")
  let factory = fn(id, reply_to) {
    case id == failing_id {
      True -> Error(InitTimeout)
      False -> create_rate_subscriber(id, reply_to, kraken_interface)
    }
  }
  use url <- with_application_factory(factory, logger.new())
  use browser, _ <- with_browser(url)

  browser_subscribe(browser, [
    #("bitcoin", bitcoin_id),
    #("unavailable", ethereum_id),
  ])

  await_dead(browser.pid)
  // The first ticker was acquired, then released during partial-batch cleanup.
  assert process.receive(interest_changes, 1000) == Ok(#(True, "BTC/USD"))
  assert process.receive(interest_changes, 1000) == Ok(#(False, "BTC/USD"))
}

pub fn malformed_request_returns_json_and_keeps_socket_usable_test() {
  use url, _ <- with_failing_provider
  use browser, replies <- with_browser(url)

  Send("not JSON")
  |> stratus.to_user_message
  |> process.send(browser.data, _)
  assert receive_response(replies) == ProtocolError

  // The same socket can still process a valid subscription and report the
  // provider failure configured by the fixture.
  browser_subscribe(browser, [#("bitcoin", bitcoin_id)])
  assert receive_response(replies)
    == SubscriptionFailed(
      subscription_id.from_string_unsafe("bitcoin"),
      RateRequest(bitcoin_id, usd_id),
      RateUnavailable,
    )
}

pub fn missing_currency_error_preserves_subscription_and_pair_test() {
  use url, _ <- with_failing_provider
  use browser, replies <- with_browser(url)

  browser_subscribe(browser, [#("missing", 999)])
  assert receive_response(replies)
    == SubscriptionFailed(
      subscription_id.from_string_unsafe("missing"),
      RateRequest(999, usd_id),
      CurrencyNotFound(999),
    )
}

pub fn websocket_logs_lifecycle_and_rate_outcomes_test() {
  let events = process.new_subject()
  let socket_logger =
    logger.new_with_sink(glight.Debug, process.send(events, _))
    |> logger.with_source("websocket")
  use url, lookup_started, reply_targets <- with_blocked_cmc_provider(
    socket_logger,
  )
  use browser, replies <- with_browser(url)

  let initialized = receive_log(events, glight.Debug, "Socket initialized")
  let assert Ok(socket_pid) = dict.get(initialized, "pid")
  assert dict.get(initialized, "source") == Ok("websocket")

  browser_subscribe(browser, [#("bitcoin", bitcoin_id)])
  let request = receive_log(events, glight.Debug, "Received websocket message")
  let assert Ok(received) = dict.get(request, "received")
  assert string.starts_with(received, "Text(")
  assert string.contains(received, "bitcoin")
  assert dict.get(request, "pid") == Ok(socket_pid)

  // Hold the lookup open to check that the request log precedes any rate outcome.
  let #(_, release_lookup) = unwrap(process.receive(lookup_started, 1000))
  assert process.receive(events, 0) == Error(Nil)
  assert process.receive(replies, 0) == Error(Nil)

  process.send(release_lookup, Error(HttpError(httpc.ResponseTimeout)))
  let _ = receive_log(events, glight.Debug, "Received websocket message")
  let failure = receive_log(events, glight.Error, "Error getting rate")
  assert dict.get(failure, "subscription_id") == Ok("bitcoin")
  assert dict.get(failure, "rate_request.from") == Ok("1")
  assert dict.get(failure, "rate_request.to") == Ok("2781")
  assert dict.get(failure, "pid") == Ok(socket_pid)
  let assert Ok(reason) = dict.get(failure, "reason")
  assert string.contains(reason, "ResponseTimeout")

  let id = subscription_id.from_string_unsafe("bitcoin")
  assert receive_response(replies)
    == SubscriptionFailed(id, RateRequest(bitcoin_id, usd_id), RateUnavailable)

  // Inject a successful result through the same subscriber's reply channel.
  let #(target, reply_to) = unwrap(process.receive(reply_targets, 1000))
  let rate =
    RateResponse(
      bitcoin_id,
      usd_id,
      Some(positive_float.from_float_unsafe(100.0)),
      CoinMarketCap,
      123,
    )
  process.send(reply_to, #(target, Ok(rate)))
  let _ = receive_log(events, glight.Debug, "Received websocket message")
  let success =
    receive_log(events, glight.Debug, "Successfully fetched subscription rate")
  assert dict.get(success, "subscription_id") == Ok("bitcoin")
  assert dict.get(success, "rate_response.from") == Ok("1")
  assert dict.get(success, "rate_response.to") == Ok("2781")
  assert dict.get(success, "rate_response.rate") == Ok("100.0")
  assert dict.get(success, "rate_response.source") == Ok("CoinMarketCap")
  assert dict.get(success, "rate_response.timestamp") == Ok("123")
  assert dict.get(success, "pid") == Ok(socket_pid)
  assert receive_response(replies) == SubscriptionUpdate(id, rate)

  browser_close(browser)
  let closed = receive_log(events, glight.Debug, "Socket closed")
  assert dict.get(closed, "pid") == Ok(socket_pid)
}

pub fn unsubscribe_drops_in_flight_rate_result_test() {
  use url, lookup_started, _ <- with_blocked_cmc_provider(logger.new())
  use browser, replies <- with_browser(url)

  browser_subscribe(browser, [#("bitcoin", bitcoin_id)])
  let #(subscriber_pid, release_lookup) =
    unwrap(process.receive(lookup_started, 1000))

  browser_unsubscribe(browser, "bitcoin")

  // The response to the next frame confirms Unsubscribe has been processed.
  Send("not JSON")
  |> stratus.to_user_message
  |> process.send(browser.data, _)
  assert receive_response(replies) == ProtocolError

  // Finish the lookup after unsubscribe. The socket should discard its result.
  process.send(release_lookup, Error(HttpError(httpc.ResponseTimeout)))
  await_dead(subscriber_pid)
  assert process.receive(replies, 200) == Error(Nil)
}

pub fn resubscribing_with_same_id_drops_in_flight_result_from_old_subscriber_test() {
  use url, lookup_started, _ <- with_blocked_cmc_provider(logger.new())
  use browser, replies <- with_browser(url)

  browser_subscribe(browser, [#("bitcoin", bitcoin_id)])
  let #(old_pid, release_old) = unwrap(process.receive(lookup_started, 1000))

  // Reuse the ID while the old lookup is still blocked. The replacement has
  // its own subscriber and lookup.
  browser_unsubscribe(browser, "bitcoin")
  browser_subscribe(browser, [#("bitcoin", bitcoin_id)])
  let #(new_pid, release_new) = unwrap(process.receive(lookup_started, 1000))
  assert new_pid != old_pid

  process.send(release_old, Error(HttpError(httpc.ResponseTimeout)))
  await_dead(old_pid)

  // The browser should receive only the replacement subscriber's update.
  let price = Some(positive_float.from_float_unsafe(100.0))
  let conversion =
    CmcConversion(
      bitcoin_id,
      "BTC",
      "Bitcoin",
      positive_float.from_float_unsafe(1.0),
      dict.from_list([#(int.to_string(usd_id), QuoteItem(price, 123))]),
    )
  process.send(release_new, Ok(CmcApiSuccess(CmcStatus(0, None), conversion)))
  assert receive_response(replies)
    == SubscriptionUpdate(
      subscription_id.from_string_unsafe("bitcoin"),
      RateResponse(bitcoin_id, usd_id, price, CoinMarketCap, 123),
    )
  assert process.receive(replies, 200) == Error(Nil)
}

fn receive_response(replies: Subject(String)) -> WebsocketResponse {
  replies
  |> process.receive(1000)
  |> unwrap
  |> json.parse(websocket_response.decoder())
  |> unwrap
}

fn receive_log(
  events: Subject(LogEntry),
  level: glight.LogLevel,
  message: String,
) -> Dict(String, String) {
  let LogEntry(actual_level, actual_message, fields) =
    unwrap(process.receive(events, 1000))
  assert actual_level == level
  assert actual_message == message
  fields
}

fn with_failing_provider(
  run: fn(String, Subject(#(RateSubscriber, Subject(SubscriptionResult)))) -> a,
) -> a {
  with_cmc_provider(
    logger.new(),
    fn(_) { Error(HttpError(httpc.ResponseTimeout)) },
    run,
  )
}

fn with_cmc_provider(
  socket_logger: Logger,
  request_cmc_conversion: RequestCmcConversion,
  run: fn(String, Subject(#(RateSubscriber, Subject(SubscriptionResult)))) -> a,
) -> a {
  let reply_targets = process.new_subject()
  let factory = fn(id, reply_to) {
    let currencies = [
      Crypto(bitcoin_id, "Bitcoin", "BTC", Some(1)),
      Fiat(usd_id, "US Dollar", "USD", "$"),
    ]
    let assert Ok(config) =
      subscriber_config.new(
        fn(id) { list.find(currencies, fn(currency) { currency.id == id }) },
        KrakenInterface(
          get_kraken_symbol: fn(_) { Error(Nil) },
          subscribe: fn(_) { panic },
          unsubscribe: fn(_) { panic },
          check_for_price: fn(_) { panic },
        ),
        request_cmc_conversion,
        1000,
        logger.new(),
      )

    use target <- result.try(
      subscriber.new_with_scheduler(id, reply_to, config, fn(_, _) { Nil }),
    )
    process.send(reply_targets, #(target, reply_to))
    Ok(target)
  }

  use url <- with_application_factory(factory, socket_logger)
  run(url, reply_targets)
}

fn with_blocked_cmc_provider(
  socket_logger: Logger,
  run: fn(
    String,
    Subject(
      #(Pid, Subject(Result(CmcResponse(CmcConversion), CmcRequestError))),
    ),
    Subject(#(RateSubscriber, Subject(SubscriptionResult))),
  ) -> a,
) -> a {
  let lookup_started = process.new_subject()
  let request_cmc_conversion = fn(_) {
    let release_lookup = process.new_subject()
    process.send(lookup_started, #(process.self(), release_lookup))
    unwrap(process.receive(release_lookup, 2000))
  }

  use url, reply_targets <- with_cmc_provider(
    socket_logger,
    request_cmc_conversion,
  )
  run(url, lookup_started, reply_targets)
}

fn with_application(
  kraken: kraken_session.SessionHandle,
  run: fn(String, Subject(Pid)) -> a,
) -> a {
  let subscribers = process.new_subject()
  let kraken_interface = create_kraken_interface(kraken, subscribers)
  let factory = fn(id, reply_to) {
    create_rate_subscriber(id, reply_to, kraken_interface)
  }

  use url <- with_application_factory(factory, logger.new())
  run(url, subscribers)
}

fn with_application_factory(
  factory: SubscriberFactory,
  socket_logger: Logger,
  run: fn(String) -> a,
) -> a {
  let handler = fn(req) {
    mist.websocket(
      req,
      on_init: websocket.on_init(_, socket_logger),
      handler: fn(state, message, conn) {
        websocket.handler(state, message, conn, factory)
      },
      on_close: websocket.on_close,
    )
  }

  use root, _ <- with_http_application(handler)
  run(root <> "/ws")
}

fn with_http_application(handler, run) {
  let ready = process.new_subject()
  let server =
    handler
    |> mist.new
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(ready, port) })
    |> mist.start
    |> unwrap
  use <- exception.defer(fn() { stop_process(server.pid) })

  let port = unwrap(process.receive(ready, 1000))
  run("http://127.0.0.1:" <> int.to_string(port), port)
}

fn create_kraken_interface(
  kraken: kraken_session.SessionHandle,
  subscribers: Subject(Pid),
) -> KrakenInterface {
  KrakenInterface(
    get_kraken_symbol: kraken_symbol.new(_, pair_store.exists(
      kraken.pair_store,
      _,
    )),
    subscribe: fn(symbol) {
      process.send(subscribers, process.self())
      process.send(
        kraken.subject,
        kraken_session.Subscribe(kraken_symbol.to_string(symbol)),
      )
    },
    unsubscribe: fn(symbol) {
      process.send(
        kraken.subject,
        kraken_session.Unsubscribe(kraken_symbol.to_string(symbol)),
      )
    },
    check_for_price: fn(symbol) {
      retry.attempt(
        fn() {
          price_store.get_price(
            kraken.price_store,
            kraken_symbol.to_string(symbol),
          )
        },
        5,
        50,
      )
    },
  )
}

fn create_rate_subscriber(
  id: SubscriptionId,
  reply_to: Subject(SubscriptionResult),
  kraken_interface: KrakenInterface,
) -> Result(RateSubscriber, StartError) {
  let currencies = [
    Crypto(bitcoin_id, "Bitcoin", "BTC", Some(1)),
    Crypto(ethereum_id, "Ethereum", "ETH", Some(2)),
    Fiat(usd_id, "United States Dollar", "USD", "$"),
  ]
  let assert Ok(config) =
    subscriber_config.new(
      fn(id) { list.find(currencies, fn(currency) { currency.id == id }) },
      kraken_interface,
      fn(_) { panic as "Kraken fixture must supply the price" },
      1000,
      logger.new(),
    )

  subscriber.new(id, reply_to, config)
}

fn with_browser(
  url: String,
  run: fn(
    Started(Subject(stratus.InternalMessage(BrowserMessage))),
    Subject(String),
  ) -> a,
) -> a {
  let replies = process.new_subject()

  let browser =
    request.to(url)
    |> unwrap
    |> stratus.new(Nil)
    |> stratus.on_message(fn(state, message, conn) {
      handle_browser_message(state, message, conn, replies)
    })
    |> stratus.start
    |> unwrap
  use <- exception.defer(fn() { stop_process(browser.pid) })

  run(browser, replies)
}

fn handle_browser_message(
  state: a,
  message: stratus.Message(BrowserMessage),
  conn: stratus.Connection,
  replies: Subject(String),
) -> stratus.Next(a, b) {
  case message {
    stratus.Text(text) -> {
      process.send(replies, text)
      stratus.continue(state)
    }

    stratus.User(Send(text)) -> {
      let _ = unwrap(stratus.send_text_message(conn, text))
      stratus.continue(state)
    }

    stratus.User(Close) -> {
      let _ = unwrap(stratus.close(conn, stratus.Normal(<<>>)))
      stratus.stop()
    }

    stratus.Binary(_) -> stratus.continue(state)
  }
}

fn browser_subscribe(
  browser: Started(Subject(stratus.InternalMessage(BrowserMessage))),
  subscriptions: List(#(String, Int)),
) -> Nil {
  let message =
    subscriptions
    |> list.map(fn(item) {
      let #(id, currency_id) = item
      SubscriptionRequest(
        subscription_id.from_string_unsafe(id),
        RateRequest(currency_id, usd_id),
      )
    })
    |> websocket_request.Subscribe
    |> websocket_request.encode
    |> json.to_string

  Send(message)
  |> stratus.to_user_message
  |> process.send(browser.data, _)
}

fn browser_close(
  browser: Started(Subject(stratus.InternalMessage(BrowserMessage))),
) -> Nil {
  Close
  |> stratus.to_user_message
  |> process.send(browser.data, _)
}

fn browser_unsubscribe(
  browser: Started(Subject(stratus.InternalMessage(BrowserMessage))),
  id: String,
) -> Nil {
  id
  |> subscription_id.from_string_unsafe
  |> websocket_request.Unsubscribe
  |> websocket_request.encode
  |> json.to_string
  |> Send
  |> stratus.to_user_message
  |> process.send(browser.data, _)
}

fn await_ticker_request(
  requests: Subject(#(a, kraken_fixture.Request)),
) -> kraken_fixture.Request {
  let #(_, message) = unwrap(process.receive(requests, 1000))

  case message {
    kraken_fixture.TickerSubscribe(_, _)
    | kraken_fixture.TickerUnsubscribe(_) -> message
    _ -> await_ticker_request(requests)
  }
}

fn assert_no_ticker_request(
  requests: Subject(#(a, kraken_fixture.Request)),
  duration_ms: Int,
) -> Nil {
  let deadline = time.monotonic_time_ms() + duration_ms
  assert_no_ticker_until(requests, deadline)
}

fn assert_no_ticker_until(
  requests: Subject(#(a, kraken_fixture.Request)),
  deadline: Int,
) -> Nil {
  let remaining = int.max(0, deadline - time.monotonic_time_ms())

  case process.receive(requests, remaining) {
    Ok(#(_, kraken_fixture.TickerSubscribe(_, _)))
    | Ok(#(_, kraken_fixture.TickerUnsubscribe(_))) ->
      panic as "Unexpected upstream subscription change"

    Ok(_) -> assert_no_ticker_until(requests, deadline)
    Error(_) -> Nil
  }
}

fn await_dead(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)

  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(1000)
    |> unwrap

  Nil
}

fn stop_process(pid: Pid) -> Nil {
  process.unlink(pid)
  process.kill(pid)
  await_dead(pid)
}

fn unwrap(value: Result(a, b)) -> a {
  let assert Ok(value) = value
  value
}
