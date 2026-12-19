import gleam/dict
import gleam/erlang/process
import gleam/option.{None, Some}
import server/converter/rate_error.{CmcError, CurrencyNotFound}
import server/converter/rate_subscriber/rate_source_strategy.{
  type KrakenFallbackReason, CmcStrategy, KrakenStrategy, PriceUnavailable,
  StrategyConfig,
}
import server/integrations/coin_market_cap/client.{
  type CmcConversionParameters, CmcApiError, CmcApiSuccess, CmcStatus,
}
import server/integrations/coin_market_cap/cmc_conversion.{
  CmcConversion, QuoteItem,
}
import server/integrations/kraken/price_store.{PriceEntry}
import server/integrations/kraken/symbol as kraken_symbol
import shared/currency.{Crypto, Fiat}
import shared/numbers/positive_float
import shared/rates/rate_request.{RateRequest}
import shared/rates/rate_response

const btc = Crypto(1, "Bitcoin", "BTC", Some(1))

const other_btc = Crypto(32_295, "Bullish Trump Coin", "BTC", None)

const usd = Fiat(2781, "US Dollar", "USD", "$")

type FallbackEvent {
  KrakenFallback(KrakenFallbackReason)
  CmcRequested
}

pub fn determine_strategy_reports_source_first_when_both_currencies_are_unknown_test() {
  let rate_request = RateRequest(from: 1, to: 2781)
  let get_currency_by_id = fn(id) {
    assert id == rate_request.from
    Error(Nil)
  }
  let create_kraken_symbol = fn(_) {
    panic as "Should not be called - kraken symbol failure not expected"
  }

  let result =
    rate_source_strategy.determine_strategy(
      rate_request,
      get_currency_by_id,
      create_kraken_symbol,
    )

  assert Error(CurrencyNotFound(rate_request, 1)) == result
}

pub fn determine_strategy_checks_for_unknown_target_even_when_source_is_unmapped_test() {
  let rate_request = RateRequest(from: 32_295, to: 2781)
  let get_currency_by_id = fn(id) {
    case id {
      32_295 -> Ok(other_btc)
      _ -> Error(Nil)
    }
  }
  let create_kraken_symbol = fn(_) {
    panic as "Should not be called - kraken symbol failure not expected"
  }

  let result =
    rate_source_strategy.determine_strategy(
      rate_request,
      get_currency_by_id,
      create_kraken_symbol,
    )

  assert Error(CurrencyNotFound(rate_request, 2781)) == result
}

pub fn determine_strategy_returns_kraken_strategy_when_symbol_resolved_test() {
  let rate_request = RateRequest(from: 1, to: 2781)
  let get_currency_by_id = fn(id) {
    case id {
      1 -> Ok(btc)
      2781 -> Ok(usd)
      _ -> Error(Nil)
    }
  }
  let create_kraken_symbol = kraken_symbol.new(_, fn(symbol) {
    symbol == "BTC/USD"
  })

  let assert Ok(KrakenStrategy(symbol)) =
    rate_source_strategy.determine_strategy(
      rate_request,
      get_currency_by_id,
      create_kraken_symbol,
    )
  assert kraken_symbol.to_string(symbol) == "BTC/USD"
}

pub fn determine_strategy_returns_cmc_strategy_when_symbol_not_resolved_test() {
  let rate_request = RateRequest(from: 1, to: 2781)
  let get_currency_by_id = fn(id) {
    case id {
      1 -> Ok(btc)
      2781 -> Ok(usd)
      _ -> Error(Nil)
    }
  }
  let create_kraken_symbol = kraken_symbol.new(_, fn(_) { False })

  let result =
    rate_source_strategy.determine_strategy(
      rate_request,
      get_currency_by_id,
      create_kraken_symbol,
    )

  assert Ok(CmcStrategy) == result
}

pub fn asset_sharing_bitcoins_ticker_uses_cmc_with_original_ids_in_either_direction_test() {
  let get_currency_by_id = fn(id) {
    case id {
      32_295 -> Ok(other_btc)
      2781 -> Ok(usd)
      _ -> Error(Nil)
    }
  }

  let assert_direct_cmc = fn(rate_request) {
    let assert Ok(CmcStrategy) =
      rate_source_strategy.determine_strategy(
        rate_request,
        get_currency_by_id,
        kraken_symbol.new(_, fn(symbol) { symbol == "BTC/USD" }),
      )

    let config =
      StrategyConfig(
        check_for_kraken_price: fn(_) { panic as "Unmapped ID reached Kraken" },
        request_cmc_conversion: fn(parameters) {
          assert parameters.id == rate_request.from
          assert parameters.convert_id == rate_request.to
          Ok(CmcApiError(CmcStatus(400, None), None))
        },
        on_kraken_fallback: fn(_) { panic as "Expected direct CMC strategy" },
      )
    let #(result, next_source) =
      rate_source_strategy.execute_strategy(CmcStrategy, rate_request, config)

    let assert Error(CmcError(_, _)) = result
    assert next_source == CmcStrategy
  }
  assert_direct_cmc(RateRequest(32_295, 2781))
  assert_direct_cmc(RateRequest(2781, 32_295))
}

pub fn execute_strategy_returns_kraken_response_when_kraken_price_is_found_test() {
  let rate_request = RateRequest(from: 1, to: 2781)
  let get_currency_by_id = fn(id) {
    case id {
      1 -> Ok(btc)
      2781 -> Ok(usd)
      _ -> Error(Nil)
    }
  }

  let create_kraken_symbol = kraken_symbol.new(_, fn(_) { True })
  let assert Ok(strategy) =
    rate_source_strategy.determine_strategy(
      rate_request,
      get_currency_by_id,
      create_kraken_symbol,
    )

  let assert KrakenStrategy(_) = strategy

  let expected_price = positive_float.from_float_unsafe(50_000.0)
  let config =
    StrategyConfig(
      check_for_kraken_price: fn(_) {
        Ok(PriceEntry(price: expected_price, timestamp: 1000))
      },
      request_cmc_conversion: fn(_) {
        panic as "Should not call CMC on Kraken success"
      },
      on_kraken_fallback: fn(_) { panic as "Kraken failure not expected" },
    )

  let #(result, next_source) =
    rate_source_strategy.execute_strategy(strategy, rate_request, config)

  let assert Ok(response) = result
  assert response.from == 1
  assert response.to == 2781
  assert response.rate == Some(expected_price)
  assert response.source == rate_response.Kraken
  assert response.timestamp == 1000
  assert next_source == strategy
}

pub fn inverse_kraken_rates_preserve_the_provider_timestamp_test() {
  let assert Ok(symbol) =
    kraken_symbol.new(#(2781, 1), fn(symbol) { symbol == "BTC/USD" })
  let config =
    StrategyConfig(
      check_for_kraken_price: fn(_) {
        Ok(PriceEntry(
          positive_float.from_float_unsafe(50_000.0),
          1_794_146_160_550,
        ))
      },
      request_cmc_conversion: fn(_) { panic as "CMC must not be used" },
      on_kraken_fallback: fn(_) { panic as "Kraken failure not expected" },
    )

  let #(result, next_source) =
    rate_source_strategy.execute_strategy(
      KrakenStrategy(symbol),
      RateRequest(2781, 1),
      config,
    )

  let assert Ok(response) = result
  assert response.rate == Some(positive_float.from_float_unsafe(0.00002))
  assert response.timestamp == 1_794_146_160_550
  assert next_source == KrakenStrategy(symbol)
}

pub fn execute_strategy_falls_back_to_cmc_when_kraken_price_not_found_test() {
  let rate_request = RateRequest(from: 1, to: 2781)
  let get_currency_by_id = fn(id) {
    case id {
      1 -> Ok(btc)
      2781 -> Ok(usd)
      _ -> Error(Nil)
    }
  }

  let create_kraken_symbol = kraken_symbol.new(_, fn(_) { True })
  let assert Ok(strategy) =
    rate_source_strategy.determine_strategy(
      rate_request,
      get_currency_by_id,
      create_kraken_symbol,
    )

  let assert KrakenStrategy(_) = strategy

  let expected_price = positive_float.from_float_unsafe(100_000.0)
  let events = process.new_subject()
  let request_cmc_conversion = fn(conversion_params: CmcConversionParameters) {
    process.send(events, CmcRequested)
    Ok(CmcApiSuccess(
      CmcStatus(0, None),
      CmcConversion(
        conversion_params.id,
        "BTC",
        "Bitcoin",
        positive_float.from_float_unsafe(1.0),
        dict.from_list([#("2781", QuoteItem(Some(expected_price), 1000))]),
      ),
    ))
  }

  let config =
    StrategyConfig(
      check_for_kraken_price: fn(_) { Error(Nil) },
      request_cmc_conversion:,
      on_kraken_fallback: fn(reason) {
        process.send(events, KrakenFallback(reason))
      },
    )

  let #(result, next_source) =
    rate_source_strategy.execute_strategy(strategy, rate_request, config)

  let assert Ok(response) = result
  assert response.from == 1
  assert response.to == 2781
  assert response.rate == Some(expected_price)
  assert response.source == rate_response.CoinMarketCap
  assert response.timestamp == 1000
  assert next_source == CmcStrategy
  assert process.receive(events, 0) == Ok(KrakenFallback(PriceUnavailable))
  assert process.receive(events, 0) == Ok(CmcRequested)
  assert process.receive(events, 0) == Error(Nil)
}

pub fn execute_strategy_returns_cmc_response_when_successful_test() {
  let rate_request = RateRequest(1, 2781)

  let expected_price = positive_float.from_float_unsafe(100_000.0)
  let cmc_get_rate = fn(conversion_params: CmcConversionParameters) {
    Ok(CmcApiSuccess(
      CmcStatus(0, None),
      CmcConversion(
        conversion_params.id,
        "BTC",
        "Bitcoin",
        positive_float.from_float_unsafe(1.0),
        dict.from_list([#("2781", QuoteItem(Some(expected_price), 1000))]),
      ),
    ))
  }

  let config =
    StrategyConfig(
      check_for_kraken_price: fn(_) { Error(Nil) },
      request_cmc_conversion: cmc_get_rate,
      on_kraken_fallback: fn(_) {
        panic as "Should not be called for CMC strategy"
      },
    )

  let #(result, next_source) =
    rate_source_strategy.execute_strategy(CmcStrategy, rate_request, config)

  let assert Ok(response) = result
  assert response.from == 1
  assert response.to == 2781
  assert response.rate == Some(expected_price)
  assert response.source == rate_response.CoinMarketCap
  assert response.timestamp == 1000
  assert next_source == CmcStrategy
}

pub fn execute_strategy_returns_error_when_cmc_fails_test() {
  let rate_request = RateRequest(from: 1, to: 2781)
  let get_currency_by_id = fn(id) {
    case id {
      1 -> Ok(btc)
      2781 -> Ok(usd)
      _ -> Error(Nil)
    }
  }

  let create_kraken_symbol = kraken_symbol.new(_, fn(_) { False })
  let assert Ok(strategy) =
    rate_source_strategy.determine_strategy(
      rate_request,
      get_currency_by_id,
      create_kraken_symbol,
    )

  assert strategy == CmcStrategy

  let request_cmc_conversion = fn(_) {
    Ok(CmcApiError(CmcStatus(400, Some("")), None))
  }

  let config =
    StrategyConfig(
      check_for_kraken_price: fn(_) {
        panic as "Should not call Kraken for CMC strategy"
      },
      request_cmc_conversion: request_cmc_conversion,
      on_kraken_fallback: fn(_) {
        panic as "Should not be called for CMC strategy"
      },
    )

  let #(result, next_source) =
    rate_source_strategy.execute_strategy(strategy, rate_request, config)

  let assert Error(CmcError(req, _)) = result
  assert req == rate_request
  assert next_source == CmcStrategy
}
