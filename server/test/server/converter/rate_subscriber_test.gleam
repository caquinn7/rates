import exception
import gleam/dict
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/httpc
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import glight
import server/converter/rate_error.{CmcError, CurrencyNotFound}
import server/converter/rate_subscriber.{
  type RateSubscriber, type SubscriptionResult, SubscriptionResult,
}
import server/converter/rate_subscriber/config.{type RateSubscriberConfig} as rate_subscriber_config
import server/converter/rate_subscriber/factory.{
  type RateSubscriberFactory, RateSubscriberFactory,
} as rate_subscriber_factory
import server/converter/rate_subscriber/kraken_interface.{KrakenInterface}
import server/integrations/coin_market_cap/client.{
  CmcApiError, CmcApiSuccess, CmcStatus, HttpError,
}
import server/integrations/coin_market_cap/cmc_conversion.{
  CmcConversion, QuoteItem,
}
import server/integrations/kraken/price_store.{PriceEntry}
import server/integrations/kraken/symbol as kraken_symbol
import server/utils/logger.{LogEntry}
import shared/currency.{Crypto, Fiat}
import shared/numbers/positive_float
import shared/rates/rate_request.{type RateRequest, RateRequest}
import shared/rates/rate_response.{type Source, CoinMarketCap, Kraken}
import shared/subscriptions/subscription_id

type ScheduledUpdate {
  ScheduledUpdate(delay_ms: Int, deliver: fn() -> Nil)
}

fn record_schedule(
  updates: Subject(ScheduledUpdate),
) -> fn(Int, fn() -> Nil) -> Nil {
  fn(delay, deliver) { process.send(updates, ScheduledUpdate(delay, deliver)) }
}

fn await_scheduled_update(updates, expected_delay) {
  let assert Ok(ScheduledUpdate(delay, deliver)) =
    process.receive(updates, 1000)
  assert delay == expected_delay
  deliver
}

fn scheduled_subscriber_factory(
  config: RateSubscriberConfig,
  updates: Subject(ScheduledUpdate),
) -> RateSubscriberFactory {
  RateSubscriberFactory(start: fn(id, reply_to) {
    rate_subscriber.start_with_scheduler(
      id,
      reply_to,
      config,
      record_schedule(updates),
    )
  })
}

pub fn subscribe_subscribes_to_kraken_and_returns_rate_response_test() {
  let currencies = [
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Fiat(2781, "United States Dollar", "USD", "$"),
  ]

  let get_currency = fn(id) {
    list.find(currencies, fn(currency) { currency.id == id })
  }

  let expected_price = positive_float.from_float_unsafe(100_000.0)
  let kraken_interface =
    KrakenInterface(
      get_kraken_symbol: kraken_symbol.new(_, fn(_) { True }),
      subscribe: fn(_) { Nil },
      unsubscribe: fn(_) { Nil },
      check_for_price: fn(_) { Ok(PriceEntry(expected_price, 100)) },
    )

  let assert Ok(config) =
    rate_subscriber_config.new(
      get_currency,
      kraken_interface,
      fn(_) { panic },
      1000,
      logger.noop(),
    )
  let rate_subscriber_factory = rate_subscriber_factory.from_config(config)

  let assert Ok(sub_id) = subscription_id.new("1")
  let subject = process.new_subject()
  let assert Ok(actor.Started(data: target, ..)) =
    rate_subscriber_factory.start(sub_id, subject)

  // act
  rate_subscriber.subscribe(target, RateRequest(1, 2781))
  rate_subscriber.stop(target)

  // assert
  let assert Ok(SubscriptionResult(received_subscriber, Ok(rate_response))) =
    process.receive(subject, 1000)

  assert received_subscriber == target
  assert rate_response.from == 1
  assert rate_response.to == 2781
  assert rate_response.rate == Some(expected_price)
  assert rate_response.source == Kraken
  assert rate_response.timestamp == 100
}

pub fn shared_factory_creates_independent_subscribers_test() {
  let currencies = [
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Crypto(1027, "Ethereum", "ETH", Some(2)),
    Fiat(2781, "United States Dollar", "USD", "$"),
  ]
  let bitcoin_price = positive_float.from_float_unsafe(100_000.0)
  let ethereum_price = positive_float.from_float_unsafe(4000.0)
  let actors = process.new_subject()
  let assert Ok(config) =
    rate_subscriber_config.new(
      fn(id) { list.find(currencies, fn(currency) { currency.id == id }) },
      KrakenInterface(
        get_kraken_symbol: kraken_symbol.new(_, fn(_) { True }),
        subscribe: fn(_) { process.send(actors, process.self()) },
        unsubscribe: fn(_) { Nil },
        check_for_price: fn(symbol) {
          case kraken_symbol.to_string(symbol) {
            "BTC/USD" -> Ok(PriceEntry(bitcoin_price, 100))
            "ETH/USD" -> Ok(PriceEntry(ethereum_price, 100))
            _ -> panic
          }
        },
      ),
      fn(_) { panic },
      60_000,
      logger.noop(),
    )
  let create_subscriber = rate_subscriber_factory.from_config(config)
  let first_id = subscription_id.from_string_unsafe("first")
  let second_id = subscription_id.from_string_unsafe("second")
  let first_replies = process.new_subject()
  let second_replies = process.new_subject()
  let assert Ok(actor.Started(data: first, ..)) =
    create_subscriber.start(first_id, first_replies)
  use <- exception.defer(fn() { rate_subscriber.stop(first) })
  let assert Ok(actor.Started(data: second, ..)) =
    create_subscriber.start(second_id, second_replies)
  use <- exception.defer(fn() { rate_subscriber.stop(second) })

  let assert_rate = fn(
    replies: Subject(SubscriptionResult),
    expected_subscriber,
    from,
    price,
  ) {
    let assert Ok(SubscriptionResult(received_subscriber, Ok(rate))) =
      process.receive(replies, 1000)
    assert received_subscriber == expected_subscriber
    assert rate.from == from
    assert rate.to == 2781
    assert rate.rate == Some(price)
    assert rate.source == Kraken
    assert rate.timestamp == 100
  }

  rate_subscriber.subscribe(first, RateRequest(1, 2781))
  assert_rate(first_replies, first, 1, bitcoin_price)
  let assert Ok(first_pid) = process.receive(actors, 1000)

  rate_subscriber.subscribe(second, RateRequest(1027, 2781))
  assert_rate(second_replies, second, 1027, ethereum_price)
  let assert Ok(second_pid) = process.receive(actors, 1000)
  assert first_pid != second_pid

  let monitor = process.monitor(first_pid)
  rate_subscriber.stop(first)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(1000)

  rate_subscriber.subscribe(second, RateRequest(1, 2781))
  assert_rate(second_replies, second, 1, bitcoin_price)
  assert process.receive(actors, 1000) == Ok(second_pid)
  assert process.receive(first_replies, 0) == Error(Nil)
}

pub fn subscribe_uses_cmc_directly_when_kraken_symbol_does_not_exist_test() {
  let logs = process.new_subject()
  let currencies = [
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Fiat(2781, "United States Dollar", "USD", "$"),
  ]

  let get_currency = fn(id) {
    list.find(currencies, fn(currency) { currency.id == id })
  }

  let kraken_interface =
    KrakenInterface(
      get_kraken_symbol: kraken_symbol.new(_, fn(_) { False }),
      subscribe: fn(_) { panic },
      unsubscribe: fn(_) { panic },
      check_for_price: fn(_) { panic },
    )

  let expected_price = positive_float.from_float_unsafe(100_000.0)
  let assert Ok(config) =
    rate_subscriber_config.new(
      get_currency,
      kraken_interface,
      fn(_) {
        Ok(CmcApiSuccess(
          CmcStatus(0, None),
          CmcConversion(
            1,
            "BTC",
            "Bitcoin",
            positive_float.from_float_unsafe(1.0),
            dict.insert(
              dict.new(),
              "2781",
              QuoteItem(Some(expected_price), 100),
            ),
          ),
        ))
      },
      1000,
      logger.factory_with_sink(glight.Debug, process.send(logs, _))
        |> logger.with_source("subscriber"),
    )
  let rate_subscriber_factory = rate_subscriber_factory.from_config(config)

  let assert Ok(sub_id) = subscription_id.new("1")
  let subject = process.new_subject()
  let assert Ok(actor.Started(data: target, ..)) =
    rate_subscriber_factory.start(sub_id, subject)

  // act
  rate_subscriber.subscribe(target, RateRequest(1, 2781))
  rate_subscriber.stop(target)

  // assert
  let assert Ok(SubscriptionResult(received_subscriber, Ok(rate_response))) =
    process.receive(subject, 1000)

  assert received_subscriber == target
  assert rate_response.from == 1
  assert rate_response.to == 2781
  assert rate_response.rate == Some(expected_price)
  assert rate_response.source == CoinMarketCap
  assert rate_response.timestamp == 100
  assert process.receive(logs, 0) == Error(Nil)
}

pub fn subscribe_falls_back_to_cmc_when_price_not_found_test() {
  let logs = process.new_subject()
  let interest = process.new_subject()
  let currencies = [
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Fiat(2781, "United States Dollar", "USD", "$"),
  ]
  let get_currency = fn(id) {
    list.find(currencies, fn(currency) { currency.id == id })
  }

  let kraken_interface =
    KrakenInterface(
      get_kraken_symbol: kraken_symbol.new(_, fn(_) { True }),
      subscribe: fn(_) { process.send(interest, #(True, process.self())) },
      unsubscribe: fn(_) { process.send(interest, #(False, process.self())) },
      check_for_price: fn(_) { Error(Nil) },
    )

  let expected_price = positive_float.from_float_unsafe(100_000.0)
  let assert Ok(config) =
    rate_subscriber_config.new(
      get_currency,
      kraken_interface,
      fn(_) {
        Ok(CmcApiSuccess(
          CmcStatus(0, None),
          CmcConversion(
            1,
            "BTC",
            "Bitcoin",
            positive_float.from_float_unsafe(1.0),
            dict.insert(
              dict.new(),
              "2781",
              QuoteItem(Some(expected_price), 100),
            ),
          ),
        ))
      },
      1000,
      logger.factory_with_sink(glight.Warning, process.send(logs, _))
        |> logger.with_source("subscriber"),
    )
  let rate_subscriber_factory = rate_subscriber_factory.from_config(config)

  let assert Ok(sub_id) = subscription_id.new("1")
  let subject = process.new_subject()
  let assert Ok(actor.Started(data: target, ..)) =
    rate_subscriber_factory.start(sub_id, subject)

  // act
  rate_subscriber.subscribe(target, RateRequest(1, 2781))
  rate_subscriber.stop(target)

  // assert
  let assert Ok(SubscriptionResult(received_subscriber, Ok(rate_response))) =
    process.receive(subject, 1000)

  assert received_subscriber == target
  assert rate_response.from == 1
  assert rate_response.to == 2781
  assert rate_response.rate == Some(expected_price)
  assert rate_response.source == CoinMarketCap
  assert rate_response.timestamp == 100

  let assert Ok(LogEntry(level, message, fields)) = process.receive(logs, 0)
  assert level == glight.Warning
  assert message == "Timed out waiting for kraken price. Falling back to CMC"
  assert dict.get(fields, "subscription_id") == Ok("1")
  assert dict.get(fields, "rate_request.from") == Ok("1")
  assert dict.get(fields, "rate_request.to") == Ok("2781")
  assert process.receive(logs, 0) == Error(Nil)

  let assert Ok(#(True, pid)) = process.receive(interest, 1000)
  let assert Ok(#(False, _)) = process.receive(interest, 1000)
  let monitor = process.monitor(pid)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(1000)
  assert process.receive(interest, 0) == Error(Nil)
}

pub fn initial_kraken_fallback_releases_interest_when_cmc_fails_test() {
  assert_failed_fallback_releases_interest(False)
}

pub fn scheduled_kraken_fallback_releases_interest_when_cmc_fails_test() {
  assert_failed_fallback_releases_interest(True)
}

fn assert_failed_fallback_releases_interest(start_with_kraken_price: Bool) {
  let interest = process.new_subject()
  let replies = process.new_subject()
  let updates = process.new_subject()
  let price = positive_float.from_float_unsafe(100_000.0)
  let currencies = [
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Fiat(2781, "United States Dollar", "USD", "$"),
  ]
  let assert Ok(id) = subscription_id.new("failed-fallback")
  let assert Ok(config) =
    rate_subscriber_config.new(
      fn(id) { list.find(currencies, fn(currency) { currency.id == id }) },
      KrakenInterface(
        get_kraken_symbol: kraken_symbol.new(_, fn(_) { True }),
        subscribe: fn(symbol) {
          process.send(interest, #(True, symbol, process.self()))
        },
        unsubscribe: fn(symbol) {
          process.send(interest, #(False, symbol, process.self()))
        },
        check_for_price: fn(_) {
          case
            get_and_increment("failed_fallback_price_lookups"),
            start_with_kraken_price
          {
            0, True -> Ok(PriceEntry(price, 100))
            _, _ -> Error(Nil)
          }
        },
      ),
      fn(_) { Ok(CmcApiError(CmcStatus(1001, Some("error")), None)) },
      1000,
      logger.noop(),
    )
  let assert Ok(actor.Started(data: target, ..)) =
    rate_subscriber.start_with_scheduler(
      id,
      replies,
      config,
      record_schedule(updates),
    )
  use <- exception.defer(fn() { rate_subscriber.stop(target) })
  let request = RateRequest(1, 2781)
  rate_subscriber.subscribe(target, request)
  let assert Ok(#(True, symbol, pid)) = process.receive(interest, 1000)
  let monitor = process.monitor(pid)

  case start_with_kraken_price {
    True -> {
      let assert Ok(SubscriptionResult(received_subscriber, Ok(response))) =
        process.receive(replies, 1000)
      assert received_subscriber == target
      assert response.source == Kraken
      let refresh = await_scheduled_update(updates, 1000)
      refresh()
    }
    False -> Nil
  }

  let assert Ok(SubscriptionResult(received_subscriber, Error(error))) =
    process.receive(replies, 1000)
  assert received_subscriber == target
  let assert CmcError(received_request, _) = error
  assert received_request == request
  assert process.receive(interest, 1000) == Ok(#(False, symbol, pid))
  let _ = await_scheduled_update(updates, 30_000)

  rate_subscriber.stop(target)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(1000)
  assert process.receive(interest, 0) == Error(Nil)
  assert process.receive(replies, 0) == Error(Nil)
  assert process.receive(updates, 0) == Error(Nil)
}

pub fn overflowing_kraken_reciprocal_falls_back_and_keeps_refreshing_test() {
  let interest = process.new_subject()
  let replies = process.new_subject()
  let updates = process.new_subject()
  let logs = process.new_subject()
  // USD/BTC needs the reciprocal of BTC/USD. This valid Kraken price
  // overflows when inverted.
  let kraken_price = positive_float.from_float_unsafe(1.0e-309)
  let cmc_price = positive_float.from_float_unsafe(0.00002)
  let request = RateRequest(2781, 1)
  let currencies = [
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Fiat(2781, "United States Dollar", "USD", "$"),
  ]
  let assert Ok(id) = subscription_id.new("reciprocal-overflow")
  let assert Ok(config) =
    rate_subscriber_config.new(
      fn(id) { list.find(currencies, fn(currency) { currency.id == id }) },
      KrakenInterface(
        get_kraken_symbol: kraken_symbol.new(_, fn(pair) { pair == "BTC/USD" }),
        subscribe: fn(symbol) {
          process.send(interest, #(True, symbol, process.self()))
        },
        unsubscribe: fn(symbol) {
          process.send(interest, #(False, symbol, process.self()))
        },
        check_for_price: fn(_) { Ok(PriceEntry(kraken_price, 100)) },
      ),
      fn(parameters) {
        assert parameters.id == request.from
        assert parameters.convert_id == request.to
        case get_and_increment("reciprocal_overflow_cmc_requests") {
          0 -> Error(HttpError(httpc.ResponseTimeout))
          1 ->
            Ok(CmcApiSuccess(
              CmcStatus(0, None),
              CmcConversion(
                parameters.id,
                "USD",
                "United States Dollar",
                positive_float.from_float_unsafe(1.0),
                dict.from_list([#("1", QuoteItem(Some(cmc_price), 200))]),
              ),
            ))
          _ -> panic as "Unexpected CMC request"
        }
      },
      1000,
      logger.factory_with_sink(glight.Warning, process.send(logs, _))
        |> logger.with_source("subscriber"),
    )
  let assert Ok(actor.Started(data: target, ..)) =
    rate_subscriber.start_with_scheduler(
      id,
      replies,
      config,
      record_schedule(updates),
    )
  use <- exception.defer(fn() { rate_subscriber.stop(target) })

  let assert_overflow_warning = fn() {
    let assert Ok(LogEntry(level, message, fields)) =
      process.receive(logs, 1000)
    assert level == glight.Warning
    assert message
      == "Reversed Kraken price is out of range. Falling back to CMC"
    assert dict.get(fields, "subscription_id") == Ok("reciprocal-overflow")
    assert dict.get(fields, "rate_request.from") == Ok("2781")
    assert dict.get(fields, "rate_request.to") == Ok("1")
  }

  // The first CMC request times out. The subscriber must still release
  // its Kraken interest and schedule another refresh.
  rate_subscriber.subscribe(target, request)
  let assert Ok(#(True, symbol, pid)) = process.receive(interest, 1000)
  let monitor = process.monitor(pid)
  assert kraken_symbol.to_string(symbol) == "BTC/USD"
  let assert Ok(SubscriptionResult(
    first_subscriber,
    Error(CmcError(failed_request, _)),
  )) = process.receive(replies, 1000)
  assert first_subscriber == target
  assert failed_request == request
  assert_overflow_warning()
  assert process.receive(interest, 1000) == Ok(#(False, symbol, pid))

  // Deliver the scheduled refresh immediately. It probes Kraken again,
  // hits the same overflow, and gets a quote from CMC on the second attempt.
  let refresh = await_scheduled_update(updates, 30_000)
  refresh()
  assert process.receive(interest, 1000) == Ok(#(True, symbol, pid))
  let assert Ok(SubscriptionResult(next_subscriber, Ok(response))) =
    process.receive(replies, 1000)
  assert next_subscriber == target
  assert response.from == request.from
  assert response.to == request.to
  assert response.source == CoinMarketCap
  assert response.rate == Some(cmc_price)
  assert response.timestamp == 200
  assert_overflow_warning()
  assert process.receive(interest, 1000) == Ok(#(False, symbol, pid))
  let _ = await_scheduled_update(updates, 30_000)

  // Wait for the subscriber to stop before checking for duplicate events.
  rate_subscriber.stop(target)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(1000)
  assert process.receive(interest, 0) == Error(Nil)
  assert process.receive(logs, 0) == Error(Nil)
}

pub fn cmc_fallback_recovers_to_kraken_and_restores_refresh_interval_test() {
  assert_cmc_fallback_and_recovery(1000, 30_000)
}

pub fn cmc_fallback_uses_base_refresh_interval_above_30_seconds_test() {
  assert_cmc_fallback_and_recovery(50_000, 50_000)
}

fn assert_cmc_fallback_and_recovery(
  base_refresh_interval_ms: Int,
  cmc_refresh_interval_ms: Int,
) {
  let interest = process.new_subject()
  let subject = process.new_subject()
  let updates = process.new_subject()
  let kraken_price = positive_float.from_float_unsafe(100_000.0)
  let cmc_price = positive_float.from_float_unsafe(100_001.0)
  let currencies = [
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Fiat(2781, "United States Dollar", "USD", "$"),
  ]
  let interface =
    KrakenInterface(
      get_kraken_symbol: kraken_symbol.new(_, fn(_) { True }),
      subscribe: fn(_) {
        process.send(interest, #("subscribe", process.self()))
      },
      unsubscribe: fn(_) {
        process.send(interest, #("unsubscribe", process.self()))
      },
      check_for_price: fn(_) {
        case get_and_increment("recovery_price_lookups") {
          0 -> Error(Nil)
          _ -> Ok(PriceEntry(kraken_price, 200))
        }
      },
    )
  let assert Ok(id) = subscription_id.new("recovering")
  let assert Ok(config) =
    rate_subscriber_config.new(
      fn(id) { list.find(currencies, fn(currency) { currency.id == id }) },
      interface,
      fn(_) {
        Ok(CmcApiSuccess(
          CmcStatus(0, None),
          CmcConversion(
            1,
            "BTC",
            "Bitcoin",
            positive_float.from_float_unsafe(1.0),
            dict.insert(dict.new(), "2781", QuoteItem(Some(cmc_price), 100)),
          ),
        ))
      },
      base_refresh_interval_ms,
      logger.noop(),
    )
  let assert Ok(actor.Started(data: target, ..)) =
    rate_subscriber.start_with_scheduler(
      id,
      subject,
      config,
      record_schedule(updates),
    )
  use <- exception.defer(fn() { rate_subscriber.stop(target) })
  rate_subscriber.subscribe(target, RateRequest(1, 2781))
  let assert Ok(#("subscribe", pid)) = process.receive(interest, 1000)
  let monitor = process.monitor(pid)
  let assert Ok(SubscriptionResult(_, Ok(initial))) =
    process.receive(subject, 1000)
  assert initial.source == CoinMarketCap
  assert initial.rate == Some(cmc_price)
  assert process.receive(interest, 1000) == Ok(#("unsubscribe", pid))

  // Verify the CMC interval, then deliver the scheduled update immediately.
  let recover = await_scheduled_update(updates, cmc_refresh_interval_ms)
  recover()
  let assert Ok(SubscriptionResult(_, Ok(recovered))) =
    process.receive(subject, 1000)
  assert recovered.source == Kraken
  assert recovered.rate == Some(kraken_price)
  assert recovered.timestamp == 200
  assert process.receive(interest, 1000) == Ok(#("subscribe", pid))

  // Recovery retains interest and restores the requested Kraken interval.
  let refresh = await_scheduled_update(updates, base_refresh_interval_ms)
  refresh()
  let assert Ok(SubscriptionResult(_, Ok(next))) =
    process.receive(subject, 1000)
  assert next.source == Kraken
  assert process.receive(interest, 0) == Error(Nil)
  rate_subscriber.stop(target)
  assert process.receive(interest, 1000) == Ok(#("unsubscribe", pid))
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(1000)
  assert process.receive(interest, 0) == Error(Nil)
}

pub fn subscribe_returns_error_when_currency_id_not_found_test() {
  let currencies = [Crypto(1, "Bitcoin", "BTC", Some(1))]

  let get_currency = fn(id) {
    list.find(currencies, fn(currency) { currency.id == id })
  }

  let kraken_interface =
    KrakenInterface(
      get_kraken_symbol: kraken_symbol.new(_, fn(_) { True }),
      subscribe: fn(_) { panic },
      unsubscribe: fn(_) { panic },
      check_for_price: fn(_) { panic },
    )

  let assert Ok(config) =
    rate_subscriber_config.new(
      get_currency,
      kraken_interface,
      fn(_) { panic },
      1000,
      logger.noop(),
    )
  let rate_subscriber_factory = rate_subscriber_factory.from_config(config)

  let assert Ok(sub_id) = subscription_id.new("1")
  let subject = process.new_subject()
  let assert Ok(actor.Started(data: target, ..)) =
    rate_subscriber_factory.start(sub_id, subject)

  let rate_req = RateRequest(1, 2)

  // act
  rate_subscriber.subscribe(target, rate_req)
  rate_subscriber.stop(target)

  // assert
  let assert Ok(SubscriptionResult(received_subscriber, Error(rate_err))) =
    process.receive(subject, 1000)

  assert received_subscriber == target
  assert rate_err == CurrencyNotFound(rate_req, 2)
}

pub fn subscribe_returns_error_when_both_sources_fail_test() {
  let provider_calls = process.new_subject()
  let updates = process.new_subject()
  let currencies = [
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Fiat(2781, "United States Dollar", "USD", "$"),
  ]
  let get_currency = fn(id) {
    list.find(currencies, fn(currency) { currency.id == id })
  }

  let kraken_interface =
    KrakenInterface(
      get_kraken_symbol: kraken_symbol.new(_, fn(_) { False }),
      subscribe: fn(_) { panic },
      unsubscribe: fn(_) { panic },
      check_for_price: fn(_) { panic },
    )

  let assert Ok(config) =
    rate_subscriber_config.new(
      get_currency,
      kraken_interface,
      fn(_) {
        process.send(provider_calls, process.self())
        Ok(CmcApiError(CmcStatus(1001, Some("error")), None))
      },
      1000,
      logger.noop(),
    )
  let rate_subscriber_factory = scheduled_subscriber_factory(config, updates)

  let assert Ok(sub_id) = subscription_id.new("1")
  let subject = process.new_subject()
  let assert Ok(actor.Started(data: target, ..)) =
    rate_subscriber_factory.start(sub_id, subject)
  use <- exception.defer(fn() { rate_subscriber.stop(target) })

  // act
  rate_subscriber.subscribe(target, RateRequest(1, 2781))

  // assert
  let assert Ok(SubscriptionResult(received_subscriber, Error(rate_err))) =
    process.receive(subject, 1000)

  assert received_subscriber == target
  let assert CmcError(RateRequest(1, 2781), _) = rate_err

  let assert Ok(pid) = process.receive(provider_calls, 1000)
  let monitor = process.monitor(pid)
  let refresh = await_scheduled_update(updates, 30_000)
  refresh()

  assert process.receive(subject, 1000)
    == Ok(SubscriptionResult(target, Error(rate_err)))
  assert process.receive(provider_calls, 1000) == Ok(pid)
  let _ = await_scheduled_update(updates, 30_000)

  rate_subscriber.stop(target)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(1000)
  assert process.receive(subject, 0) == Error(Nil)
  assert process.receive(provider_calls, 0) == Error(Nil)
  assert process.receive(updates, 0) == Error(Nil)
}

pub fn subscribe_schedules_get_latest_rate_test() {
  let currencies = [
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Fiat(2781, "United States Dollar", "USD", "$"),
  ]

  let get_currency = fn(id) {
    list.find(currencies, fn(currency) { currency.id == id })
  }

  let expected_price = positive_float.from_float_unsafe(100_000.0)
  let kraken_interface =
    KrakenInterface(
      get_kraken_symbol: kraken_symbol.new(_, fn(_) { True }),
      subscribe: fn(_) { Nil },
      unsubscribe: fn(_) { Nil },
      check_for_price: fn(_) { Ok(PriceEntry(expected_price, 100)) },
    )

  let assert Ok(config) =
    rate_subscriber_config.new(
      get_currency,
      kraken_interface,
      fn(_) { panic },
      1000,
      logger.noop(),
    )
  let updates = process.new_subject()
  let rate_subscriber_factory = scheduled_subscriber_factory(config, updates)

  let assert Ok(sub_id) = subscription_id.new("1")
  let subject = process.new_subject()
  let assert Ok(actor.Started(data: target, ..)) =
    rate_subscriber_factory.start(sub_id, subject)
  use <- exception.defer(fn() { rate_subscriber.stop(target) })

  // act
  rate_subscriber.subscribe(target, RateRequest(1, 2781))

  // assert
  let assert Ok(_) = process.receive(subject, 1000)
  let refresh = await_scheduled_update(updates, 1000)
  refresh()

  let assert Ok(SubscriptionResult(received_subscriber, Ok(rate_response))) =
    process.receive(subject, 1500)

  assert received_subscriber == target
  assert rate_response.from == 1
  assert rate_response.to == 2781
  assert rate_response.rate == Some(expected_price)
  assert rate_response.source == Kraken
  assert rate_response.timestamp == 100

  rate_subscriber.stop(target)
}

pub fn scheduled_update_returns_result_for_most_recent_request_test() {
  let currencies = [
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Crypto(1027, "Ethereum", "ETH", Some(2)),
    Fiat(2781, "United States Dollar", "USD", "$"),
  ]

  let get_currency = fn(id) {
    list.find(currencies, fn(currency) { currency.id == id })
  }

  let expected_price = positive_float.from_float_unsafe(4000.0)
  let released_symbols = process.new_subject()
  let kraken_interface =
    KrakenInterface(
      get_kraken_symbol: kraken_symbol.new(_, fn(_) { True }),
      subscribe: fn(_) { Nil },
      unsubscribe: fn(symbol) {
        process.send(released_symbols, kraken_symbol.to_string(symbol))
      },
      check_for_price: fn(symbol) {
        case kraken_symbol.to_string(symbol) {
          "BTC/USD" ->
            Ok(PriceEntry(positive_float.from_float_unsafe(100_000.0), 100))
          "ETH/USD" -> Ok(PriceEntry(expected_price, 100))
          _ -> panic
        }
      },
    )

  let assert Ok(config) =
    rate_subscriber_config.new(
      get_currency,
      kraken_interface,
      fn(_) { panic },
      1000,
      logger.noop(),
    )
  let updates = process.new_subject()
  let rate_subscriber_factory = scheduled_subscriber_factory(config, updates)

  let assert Ok(sub_id) = subscription_id.new("1")
  let subject = process.new_subject()
  let assert Ok(actor.Started(data: target, ..)) =
    rate_subscriber_factory.start(sub_id, subject)
  use <- exception.defer(fn() { rate_subscriber.stop(target) })

  // act
  rate_subscriber.subscribe(target, RateRequest(1, 2781))
  rate_subscriber.subscribe(target, RateRequest(1027, 2781))

  // assert 
  let assert Ok(SubscriptionResult(received_subscriber, Ok(rate_response))) =
    process.receive(subject, 1500)

  assert received_subscriber == target
  assert rate_response.from == 1
  assert rate_response.to == 2781
  let old_refresh = await_scheduled_update(updates, 1000)

  let assert Ok(SubscriptionResult(received_subscriber, Ok(rate_response))) =
    process.receive(subject, 1500)

  assert received_subscriber == target
  assert rate_response.from == 1027
  assert rate_response.to == 2781
  assert rate_response.rate == Some(expected_price)
  assert process.receive(released_symbols, 0) == Ok("BTC/USD")

  let current_refresh = await_scheduled_update(updates, 1000)
  old_refresh()
  current_refresh()
  let assert Ok(SubscriptionResult(_, Ok(latest))) =
    process.receive(subject, 1000)
  assert latest.from == 1027
  assert latest.rate == Some(expected_price)
  assert process.receive(subject, 0) == Error(Nil)
  let _ = await_scheduled_update(updates, 1000)
  assert process.receive(updates, 0) == Error(Nil)
  assert process.receive(released_symbols, 0) == Error(Nil)

  rate_subscriber.stop(target)
  assert process.receive(released_symbols, 1000) == Ok("ETH/USD")
}

pub fn repeated_kraken_subscription_ignores_stale_refresh_test() {
  assert_repeated_subscription_ignores_stale_refresh(Kraken)
}

pub fn repeated_cmc_subscription_ignores_stale_refresh_test() {
  assert_repeated_subscription_ignores_stale_refresh(CoinMarketCap)
}

fn assert_repeated_subscription_ignores_stale_refresh(source) {
  let fixture = new_refresh_test(source)
  use <- exception.defer(fn() { rate_subscriber.stop(fixture.target) })
  let request = RateRequest(1, 2781)
  let old_refresh = subscribe_and_capture_refresh(fixture, request)
  let current_refresh = subscribe_and_capture_refresh(fixture, request)

  old_refresh()
  current_refresh()
  stop_refresh_test(fixture)

  let _ = await_refresh(fixture, request)
  assert_no_refresh_activity(fixture)
}

pub fn returning_to_previous_pair_ignores_stale_refreshes_test() {
  let fixture = new_refresh_test(Kraken)
  use <- exception.defer(fn() { rate_subscriber.stop(fixture.target) })
  let request = RateRequest(1, 2781)
  let first_refresh = subscribe_and_capture_refresh(fixture, request)
  let other_refresh =
    subscribe_and_capture_refresh(fixture, RateRequest(1027, 2781))
  let current_refresh = subscribe_and_capture_refresh(fixture, request)

  first_refresh()
  other_refresh()
  current_refresh()
  stop_refresh_test(fixture)

  let _ = await_refresh(fixture, request)
  assert_no_refresh_activity(fixture)
}

pub fn scheduled_refresh_callback_can_only_be_consumed_once_test() {
  assert_refresh_callback_can_only_be_consumed_once(Kraken)
}

pub fn cmc_refresh_callback_can_only_be_consumed_once_test() {
  assert_refresh_callback_can_only_be_consumed_once(CoinMarketCap)
}

fn assert_refresh_callback_can_only_be_consumed_once(source: Source) {
  let fixture = new_refresh_test(source)
  use <- exception.defer(fn() { rate_subscriber.stop(fixture.target) })
  let request = RateRequest(1, 2781)
  let refresh = subscribe_and_capture_refresh(fixture, request)

  refresh()
  refresh()
  let next_refresh = await_refresh(fixture, request)

  // Replaying a consumed callback must also be harmless after its successor
  // has been scheduled, while the successor must still be accepted.
  refresh()
  next_refresh()
  stop_refresh_test(fixture)

  let _ = await_refresh(fixture, request)
  assert_no_refresh_activity(fixture)
}

pub fn invalid_request_invalidates_pending_kraken_refresh_test() {
  assert_invalid_request_invalidates_pending_refresh(Kraken)
}

pub fn invalid_request_invalidates_pending_cmc_refresh_test() {
  assert_invalid_request_invalidates_pending_refresh(CoinMarketCap)
}

fn assert_invalid_request_invalidates_pending_refresh(source) {
  let fixture = new_refresh_test(source)
  use <- exception.defer(fn() { rate_subscriber.stop(fixture.target) })
  let old_refresh = subscribe_and_capture_refresh(fixture, RateRequest(1, 2781))
  let invalid_request = RateRequest(1, 999)

  rate_subscriber.subscribe(fixture.target, invalid_request)
  old_refresh()
  stop_refresh_test(fixture)

  let assert Ok(SubscriptionResult(_, Error(error))) =
    process.receive(fixture.replies, 1000)
  assert error == CurrencyNotFound(invalid_request, 999)
  assert_no_refresh_activity(fixture)
}

pub fn scheduled_update_downgrades_from_kraken_to_cmc_test() {
  let currencies = [
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Fiat(2781, "United States Dollar", "USD", "$"),
  ]

  let get_currency = fn(id) {
    list.find(currencies, fn(currency) { currency.id == id })
  }

  let expected_kraken_price = positive_float.from_float_unsafe(100_000.0)
  let expected_cmc_price = positive_float.from_float_unsafe(100_001.0)

  let kraken_interface =
    KrakenInterface(
      get_kraken_symbol: kraken_symbol.new(_, fn(_) { True }),
      subscribe: fn(_) { Nil },
      unsubscribe: fn(_) { Nil },
      check_for_price: fn(_symbol) {
        case get_and_increment("call_count") {
          0 -> Ok(PriceEntry(expected_kraken_price, 100))
          _ -> Error(Nil)
        }
      },
    )

  let assert Ok(config) =
    rate_subscriber_config.new(
      get_currency,
      kraken_interface,
      fn(_) {
        Ok(CmcApiSuccess(
          CmcStatus(0, None),
          CmcConversion(
            1,
            "BTC",
            "Bitcoin",
            positive_float.from_float_unsafe(1.0),
            dict.insert(
              dict.new(),
              "2781",
              QuoteItem(Some(expected_cmc_price), 1000),
            ),
          ),
        ))
      },
      1000,
      logger.noop(),
    )
  let updates = process.new_subject()
  let rate_subscriber_factory = scheduled_subscriber_factory(config, updates)

  let assert Ok(sub_id) = subscription_id.new("1")
  let subject = process.new_subject()
  let assert Ok(actor.Started(data: target, ..)) =
    rate_subscriber_factory.start(sub_id, subject)
  use <- exception.defer(fn() { rate_subscriber.stop(target) })

  // act
  rate_subscriber.subscribe(target, RateRequest(1, 2781))

  // assert
  let assert Ok(SubscriptionResult(_, Ok(rate_response))) =
    process.receive(subject, 1000)

  assert rate_response.source == Kraken
  assert rate_response.rate == Some(expected_kraken_price)

  let refresh = await_scheduled_update(updates, 1000)
  refresh()

  let assert Ok(SubscriptionResult(_, Ok(rate_response))) =
    process.receive(subject, 1500)

  assert rate_response.source == CoinMarketCap
  assert rate_response.rate == Some(expected_cmc_price)
  let _ = await_scheduled_update(updates, 30_000)
}

pub fn stop_unsubscribes_from_kraken_test() {
  let currencies = [
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Fiat(2781, "United States Dollar", "USD", "$"),
  ]

  let get_currency = fn(id) {
    list.find(currencies, fn(currency) { currency.id == id })
  }

  let unsub_subject = process.new_subject()
  let kraken_interface =
    KrakenInterface(
      get_kraken_symbol: kraken_symbol.new(_, fn(_) { True }),
      subscribe: fn(_) { Nil },
      unsubscribe: fn(_) { process.send(unsub_subject, True) },
      check_for_price: fn(_) {
        Ok(PriceEntry(positive_float.from_float_unsafe(100_000.0), 100))
      },
    )

  let assert Ok(config) =
    rate_subscriber_config.new(
      get_currency,
      kraken_interface,
      fn(_) { panic },
      1000,
      logger.noop(),
    )
  let rate_subscriber_factory = rate_subscriber_factory.from_config(config)

  let assert Ok(sub_id) = subscription_id.new("1")
  let subject = process.new_subject()
  let assert Ok(actor.Started(data: target, ..)) =
    rate_subscriber_factory.start(sub_id, subject)

  rate_subscriber.subscribe(target, RateRequest(1, 2781))

  let assert Ok(SubscriptionResult(_, Ok(_))) = process.receive(subject, 1000)

  // act 
  rate_subscriber.stop(target)

  //assert
  let assert Ok(True) = process.receive(unsub_subject, 1000)
}

type RefreshTest {
  RefreshTest(
    target: RateSubscriber,
    replies: Subject(SubscriptionResult),
    updates: Subject(ScheduledUpdate),
    provider_calls: Subject(Source),
    actor_pids: Subject(Pid),
    source: Source,
  )
}

fn new_refresh_test(source: Source) -> RefreshTest {
  let replies = process.new_subject()
  let updates = process.new_subject()
  let provider_calls = process.new_subject()
  let actor_pids = process.new_subject()
  let price = positive_float.from_float_unsafe(100_000.0)
  let currencies = [
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Crypto(1027, "Ethereum", "ETH", Some(2)),
    Fiat(2781, "United States Dollar", "USD", "$"),
  ]
  let assert Ok(id) = subscription_id.new("refresh-test")
  let assert Ok(config) =
    rate_subscriber_config.new(
      fn(id) {
        process.send(actor_pids, process.self())
        list.find(currencies, fn(currency) { currency.id == id })
      },
      KrakenInterface(
        get_kraken_symbol: kraken_symbol.new(_, fn(_) { source == Kraken }),
        subscribe: fn(_) { Nil },
        unsubscribe: fn(_) { Nil },
        check_for_price: fn(_) {
          process.send(provider_calls, Kraken)
          Ok(PriceEntry(price, 100))
        },
      ),
      fn(parameters) {
        process.send(provider_calls, CoinMarketCap)
        Ok(CmcApiSuccess(
          CmcStatus(0, None),
          CmcConversion(
            parameters.id,
            "BTC",
            "Bitcoin",
            positive_float.from_float_unsafe(1.0),
            dict.insert(dict.new(), "2781", QuoteItem(Some(price), 100)),
          ),
        ))
      },
      1000,
      logger.noop(),
    )
  let assert Ok(actor.Started(data: target, ..)) =
    rate_subscriber.start_with_scheduler(
      id,
      replies,
      config,
      record_schedule(updates),
    )
  RefreshTest(target, replies, updates, provider_calls, actor_pids, source)
}

fn subscribe_and_capture_refresh(fixture: RefreshTest, request: RateRequest) {
  rate_subscriber.subscribe(fixture.target, request)
  await_refresh(fixture, request)
}

fn await_refresh(fixture: RefreshTest, request: RateRequest) -> fn() -> Nil {
  let assert Ok(SubscriptionResult(_, Ok(response))) =
    process.receive(fixture.replies, 1000)
  assert response.from == request.from
  assert response.to == request.to
  assert response.source == fixture.source
  assert process.receive(fixture.provider_calls, 1000) == Ok(fixture.source)
  let interval = case fixture.source {
    Kraken -> 1000
    CoinMarketCap -> 30_000
  }
  await_scheduled_update(fixture.updates, interval)
}

fn stop_refresh_test(fixture: RefreshTest) -> Nil {
  let assert Ok(pid) = process.receive(fixture.actor_pids, 1000)
  let monitor = process.monitor(pid)
  // Deliveries and Stop come from this test process, so observing termination
  // ensures all queued deliveries were handled before checking for extras.
  rate_subscriber.stop(fixture.target)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(1000)
  Nil
}

fn assert_no_refresh_activity(fixture: RefreshTest) -> Nil {
  assert process.receive(fixture.replies, 0) == Error(Nil)
  assert process.receive(fixture.provider_calls, 0) == Error(Nil)
  assert process.receive(fixture.updates, 0) == Error(Nil)
}

/// Gets the current value of the counter and increments it using the process dictionary.
/// Returns the value BEFORE incrementing (0 on first call, 1 on second, etc.)
/// 
/// **Important**: This function uses Erlang's process dictionary, so the counter
/// state is local to the calling process. Calls from different processes will
/// maintain separate counter instances.
fn get_and_increment(counter_name: String) -> Int {
  let key = atom.create(counter_name)
  let current = get_or_zero(key)
  let _ = put_and_return_previous(key, current + 1)

  current
}

@external(erlang, "counter_ffi", "get_or_zero")
fn get_or_zero(key: Atom) -> Int

@external(erlang, "counter_ffi", "put_and_return_previous")
fn put_and_return_previous(key: Atom, value: Int) -> Int
