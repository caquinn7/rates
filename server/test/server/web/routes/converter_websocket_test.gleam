import exception
import gleam/dict.{type Dict}
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/httpc
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor.{InitTimeout}
import gleam/result
import gleam/string
import glight
import server/converter/rate_subscriber.{
  type RateSubscriber, type SubscriptionResult, SubscriptionResult,
}
import server/converter/rate_subscriber/config as rate_subscriber_config
import server/converter/rate_subscriber/factory.{
  type RateSubscriberFactory, RateSubscriberFactory,
}
import server/converter/rate_subscriber/kraken_interface.{KrakenInterface}
import server/integrations/coin_market_cap/client.{
  type CmcConversionParameters, type CmcRequestError, type CmcResponse,
  CmcApiSuccess, CmcStatus, HttpError,
}
import server/integrations/coin_market_cap/cmc_conversion.{
  type CmcConversion, CmcConversion, QuoteItem,
}
import server/integrations/kraken/client/session as kraken_session
import server/integrations/kraken/pair_store
import server/integrations/kraken/price_store
import server/integrations/kraken/symbol as kraken_symbol
import server/market_feed/catalog
import server/support/cmc_listings
import server/support/converter_websocket_fixture.{
  bitcoin_id, ethereum_id, usd_id,
}
import server/support/kraken_fixture
import server/support/rate_fixture
import server/support/websocket_fixture.{type Browser}
import server/utils/logger.{type LogEntry, type Logger, LogEntry}
import server/utils/time
import server/web/routes/converter_websocket
import shared/currency.{Crypto, Fiat}
import shared/rates/rate_request.{RateRequest}
import shared/rates/rate_response.{RateResponse}
import shared/rates/source.{CoinMarketCap}
import shared/subscriptions/subscription_id
import shared/subscriptions/websocket_request
import shared/subscriptions/websocket_response.{
  type WebsocketResponse, CurrencyNotFound, ProtocolError, RateUnavailable,
  SubscriptionFailed, SubscriptionUpdate,
}

pub fn closing_one_browser_preserves_shared_symbol_until_last_browser_closes_test() {
  use kraken, requests <- kraken_fixture.with_kraken
  use url, subscribers <- with_application(kraken.data)
  use first, first_replies <- websocket_fixture.with_browser(url)
  use second, second_replies <- websocket_fixture.with_browser(url)

  converter_websocket_fixture.subscribe(first, [#("first", bitcoin_id)])
  let first_subscriber = unwrap(process.receive(subscribers, 1000))
  let _ = unwrap(process.receive(first_replies, 1000))

  let assert kraken_fixture.TickerSubscribe(["BTC/USD"], _) =
    kraken_fixture.await_ticker_request(requests)

  // The second browser should share the upstream ticker started by the first.
  converter_websocket_fixture.subscribe(second, [#("second", bitcoin_id)])
  let second_subscriber = unwrap(process.receive(subscribers, 1000))
  let _ = unwrap(process.receive(second_replies, 1000))

  kraken_fixture.assert_no_ticker_request(requests, 30)

  // The second browser still needs BTC/USD after the first subscriber exits.
  websocket_fixture.close(first)
  websocket_fixture.await_dead(first_subscriber)

  kraken_fixture.assert_no_ticker_request(requests, 30)
  assert process.is_alive(second_subscriber)

  websocket_fixture.close(second)
  websocket_fixture.await_dead(second_subscriber)

  let assert kraken_fixture.TickerUnsubscribe(["BTC/USD"], _) =
    kraken_fixture.await_ticker_request(requests)
  assert process.is_alive(kraken.pid)
}

pub fn stopping_or_restarting_the_catalog_preserves_the_converters_ticker_test() {
  use kraken, requests <- kraken_fixture.with_kraken
  use url, subscribers <- with_application(kraken.data)
  use browser, replies <- websocket_fixture.with_browser(url)

  // Let the converter establish the BTC/USD subscription before the catalog
  // adds its own reference.
  converter_websocket_fixture.subscribe(browser, [#("bitcoin", bitcoin_id)])
  let subscriber = unwrap(process.receive(subscribers, 1000))
  let _ = unwrap(process.receive(replies, 1000))
  let assert kraken_fixture.TickerSubscribe(["BTC/USD"], _) =
    kraken_fixture.await_ticker_request(requests)

  let dependencies =
    catalog.Dependencies(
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
      unwrap(catalog.start_with_dependencies(
        dependencies,
        logger.noop(),
        None,
        None,
        Some(scheduler),
      ))
    // Only ETH/USD needs a new upstream subscription.
    let assert kraken_fixture.TickerSubscribe(["ETH/USD"], _) =
      kraken_fixture.await_ticker_request(requests)

    // Reconcile the same pairs again to check that the catalog holds one
    // reference per pair. The next timer marks the end of this refresh.
    let refresh = unwrap(process.receive(refreshes, 1000))
    refresh()
    let _ = unwrap(process.receive(refreshes, 1000))
    catalog
  }

  // Both a graceful shutdown and a forced exit should release the catalog-only
  // ETH/USD ticker while the converter still uses BTC/USD.
  let first = start_catalog()
  shutdown_process(first.pid)
  let assert kraken_fixture.TickerUnsubscribe(["ETH/USD"], _) =
    kraken_fixture.await_ticker_request(requests)

  let second = start_catalog()
  websocket_fixture.stop_process(second.pid)
  let assert kraken_fixture.TickerUnsubscribe(["ETH/USD"], _) =
    kraken_fixture.await_ticker_request(requests)

  let third = start_catalog()
  use <- exception.defer(fn() { shutdown_process(third.pid) })
  assert process.is_alive(subscriber)
  assert !process.is_alive(first.pid)
  assert !process.is_alive(second.pid)

  // The restarted catalog now holds BTC/USD even after the browser closes.
  websocket_fixture.close(browser)
  websocket_fixture.await_dead(subscriber)
  kraken_fixture.assert_no_ticker_request(requests, 30)

  shutdown_process(third.pid)
  let assert kraken_fixture.TickerUnsubscribe(["BTC/USD", "ETH/USD"], _) =
    kraken_fixture.await_ticker_request(requests)
  assert process.is_alive(kraken.pid)
}

pub fn abrupt_browser_tcp_disconnect_cancels_all_its_subscriptions_test() {
  use kraken, requests <- kraken_fixture.with_kraken
  use url, subscribers <- with_application(kraken.data)
  use browser, replies <- websocket_fixture.with_browser(url)

  converter_websocket_fixture.subscribe(browser, [
    #("bitcoin", bitcoin_id),
    #("ethereum", ethereum_id),
  ])
  let first_subscriber = unwrap(process.receive(subscribers, 1000))
  let second_subscriber = unwrap(process.receive(subscribers, 1000))

  let _ = unwrap(process.receive(replies, 1000))
  let _ = unwrap(process.receive(replies, 1000))

  let assert kraken_fixture.TickerSubscribe([first_symbol], _) =
    kraken_fixture.await_ticker_request(requests)
  let assert kraken_fixture.TickerSubscribe([second_symbol], _) =
    kraken_fixture.await_ticker_request(requests)
  assert list.sort([first_symbol, second_symbol], string.compare)
    == ["BTC/USD", "ETH/USD"]

  // No WebSocket close frame: killing the client closes the underlying TCP socket.
  websocket_fixture.stop_process(websocket_fixture.pid(browser))
  websocket_fixture.await_dead(first_subscriber)
  websocket_fixture.await_dead(second_subscriber)

  // Releases from separate processes can be sent together or separately.
  let assert kraken_fixture.TickerUnsubscribe(first, _) =
    kraken_fixture.await_ticker_request(requests)
  let cancelled = case first {
    [symbol] -> {
      let assert kraken_fixture.TickerUnsubscribe([other], _) =
        kraken_fixture.await_ticker_request(requests)
      [symbol, other]
    }
    _ -> first
  }
  assert list.sort(cancelled, string.compare) == ["BTC/USD", "ETH/USD"]
  assert process.is_alive(kraken.pid)
}

pub fn subscriber_start_failure_closes_socket_and_stops_partial_batch_test() {
  let interest_changes = process.new_subject()
  let price = rate_fixture.rate(100_000.0)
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
  let factory =
    RateSubscriberFactory(start: fn(id, reply_to) {
      case id == failing_id {
        True -> Error(InitTimeout)
        False ->
          converter_websocket_fixture.create_rate_subscriber(
            id,
            reply_to,
            kraken_interface,
          )
      }
    })
  use url <- with_application_factory(factory, logger.noop())
  use browser, _ <- websocket_fixture.with_browser(url)

  converter_websocket_fixture.subscribe(browser, [
    #("bitcoin", bitcoin_id),
    #("unavailable", ethereum_id),
  ])

  websocket_fixture.await_dead(websocket_fixture.pid(browser))
  // The first ticker was acquired, then released during partial-batch cleanup.
  assert process.receive(interest_changes, 1000) == Ok(#(True, "BTC/USD"))
  assert process.receive(interest_changes, 1000) == Ok(#(False, "BTC/USD"))
}

pub fn malformed_request_returns_json_and_keeps_socket_usable_test() {
  use url, _ <- with_failing_provider
  use browser, replies <- websocket_fixture.with_browser(url)

  websocket_fixture.send(browser, "not JSON")
  assert receive_response(replies) == ProtocolError

  // The same socket can still process a valid subscription and report the
  // provider failure configured by the fixture.
  converter_websocket_fixture.subscribe(browser, [#("bitcoin", bitcoin_id)])
  assert receive_response(replies)
    == SubscriptionFailed(
      subscription_id.from_string_unsafe("bitcoin"),
      RateRequest(bitcoin_id, usd_id),
      RateUnavailable,
    )
}

pub fn missing_currency_error_preserves_subscription_and_pair_test() {
  use url, _ <- with_failing_provider
  use browser, replies <- websocket_fixture.with_browser(url)

  converter_websocket_fixture.subscribe(browser, [#("missing", 999)])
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
    logger.factory_with_sink(glight.Debug, process.send(events, _))
    |> logger.with_source("converter_websocket")
  use url, lookup_started, reply_targets <- with_blocked_cmc_provider(
    socket_logger,
  )
  use browser, replies <- websocket_fixture.with_browser(url)

  let initialized = receive_log(events, glight.Debug, "Socket initialized")
  let assert Ok(socket_pid) = dict.get(initialized, "pid")
  assert dict.get(initialized, "source") == Ok("converter_websocket")

  converter_websocket_fixture.subscribe(browser, [#("bitcoin", bitcoin_id)])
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
      Some(rate_fixture.rate(100.0)),
      CoinMarketCap,
      123,
    )
  process.send(reply_to, SubscriptionResult(target, Ok(rate)))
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

  websocket_fixture.close(browser)
  let closed = receive_log(events, glight.Debug, "Socket closed")
  assert dict.get(closed, "pid") == Ok(socket_pid)
}

pub fn unsubscribe_drops_in_flight_rate_result_test() {
  use url, lookup_started, _ <- with_blocked_cmc_provider(logger.noop())
  use browser, replies <- websocket_fixture.with_browser(url)

  converter_websocket_fixture.subscribe(browser, [#("bitcoin", bitcoin_id)])
  let #(subscriber_pid, release_lookup) =
    unwrap(process.receive(lookup_started, 1000))

  browser_unsubscribe(browser, "bitcoin")

  // The response to the next frame confirms Unsubscribe has been processed.
  websocket_fixture.send(browser, "not JSON")
  assert receive_response(replies) == ProtocolError

  // Finish the lookup after unsubscribe. The socket should discard its result.
  process.send(release_lookup, Error(HttpError(httpc.ResponseTimeout)))
  websocket_fixture.await_dead(subscriber_pid)
  // A follow-up frame confirms the socket processed any late result without replying.
  websocket_fixture.send(browser, "not JSON")
  assert receive_response(replies) == ProtocolError
}

pub fn resubscribing_with_same_id_drops_in_flight_result_from_old_subscriber_test() {
  use url, lookup_started, _ <- with_blocked_cmc_provider(logger.noop())
  use browser, replies <- websocket_fixture.with_browser(url)

  converter_websocket_fixture.subscribe(browser, [#("bitcoin", bitcoin_id)])
  let #(old_pid, release_old) = unwrap(process.receive(lookup_started, 1000))

  // Reuse the ID while the old lookup is still blocked. The replacement has
  // its own subscriber and lookup.
  browser_unsubscribe(browser, "bitcoin")
  converter_websocket_fixture.subscribe(browser, [#("bitcoin", bitcoin_id)])
  let #(new_pid, release_new) = unwrap(process.receive(lookup_started, 1000))
  assert new_pid != old_pid

  process.send(release_old, Error(HttpError(httpc.ResponseTimeout)))
  websocket_fixture.await_dead(old_pid)

  // The browser should receive only the replacement subscriber's update.
  let price = Some(rate_fixture.rate(100.0))
  let conversion =
    CmcConversion(
      bitcoin_id,
      "BTC",
      "Bitcoin",
      rate_fixture.rate(1.0),
      150,
      dict.from_list([#(int.to_string(usd_id), QuoteItem(price, 123))]),
    )
  process.send(release_new, Ok(CmcApiSuccess(CmcStatus(0, None), conversion)))
  assert receive_response(replies)
    == SubscriptionUpdate(
      subscription_id.from_string_unsafe("bitcoin"),
      RateResponse(bitcoin_id, usd_id, price, CoinMarketCap, 150),
    )
  // A follow-up frame confirms no delayed reply from the old subscriber follows.
  websocket_fixture.send(browser, "not JSON")
  assert receive_response(replies) == ProtocolError
}

fn receive_response(replies: Subject(String)) -> WebsocketResponse {
  replies
  |> process.receive(1000)
  |> unwrap
  |> converter_websocket_fixture.decode_response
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
    logger.noop(),
    fn(_) { Error(HttpError(httpc.ResponseTimeout)) },
    run,
  )
}

fn with_cmc_provider(
  socket_logger: Logger,
  request_cmc_conversion: fn(CmcConversionParameters) ->
    Result(CmcResponse(CmcConversion), CmcRequestError),
  run: fn(String, Subject(#(RateSubscriber, Subject(SubscriptionResult)))) -> a,
) -> a {
  let reply_targets = process.new_subject()
  let factory =
    RateSubscriberFactory(start: fn(id, reply_to) {
      let currencies = [
        Crypto(bitcoin_id, "Bitcoin", "BTC", Some(1)),
        Fiat(usd_id, "US Dollar", "USD", "$"),
      ]
      let assert Ok(config) =
        rate_subscriber_config.new(
          fn(id) { list.find(currencies, fn(currency) { currency.id == id }) },
          KrakenInterface(
            get_kraken_symbol: fn(_) { Error(Nil) },
            subscribe: fn(_) { panic },
            unsubscribe: fn(_) { panic },
            check_for_price: fn(_) { panic },
          ),
          request_cmc_conversion,
          1000,
          logger.noop(),
        )

      use started <- result.try(
        rate_subscriber.start_with_scheduler(id, reply_to, config, fn(_, _) {
          Nil
        }),
      )
      process.send(reply_targets, #(started.data, reply_to))
      Ok(started)
    })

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
  let factory =
    converter_websocket_fixture.kraken_subscriber_factory(kraken, subscribers)

  use url <- with_application_factory(factory, logger.noop())
  run(url, subscribers)
}

fn with_application_factory(
  factory: RateSubscriberFactory,
  socket_logger: Logger,
  run: fn(String) -> a,
) -> a {
  use root, _ <- websocket_fixture.with_http_application(
    converter_websocket.handle(_, factory, socket_logger),
  )
  run(root <> "/ws/converter")
}

fn browser_unsubscribe(browser: Browser, id: String) -> Nil {
  id
  |> subscription_id.from_string_unsafe
  |> websocket_request.Unsubscribe
  |> websocket_request.encode
  |> json.to_string
  |> websocket_fixture.send(browser, _)
}

fn shutdown_process(pid: Pid) -> Nil {
  process.unlink(pid)
  let monitor = process.monitor(pid)
  process.send_abnormal_exit(pid, atom.create("shutdown"))
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(1000)
  Nil
}

fn unwrap(value: Result(a, b)) -> a {
  let assert Ok(value) = value
  value
}
