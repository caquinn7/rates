import server/converter/rate_subscriber/kraken_interface.{type KrakenInterface}
import server/integrations/coin_market_cap/client.{
  type CmcConversionParameters, type CmcRequestError, type CmcResponse,
}
import server/integrations/coin_market_cap/cmc_conversion.{type CmcConversion}
import server/utils/logger.{type Logger}
import shared/currency.{type Currency}

/// Validated dependencies and refresh settings for a rate subscriber.
pub opaque type RateSubscriberConfig {
  RateSubscriberConfig(
    currency_lookup: fn(Int) -> Result(Currency, Nil),
    kraken_interface: KrakenInterface,
    cmc_conversion_fetcher: fn(CmcConversionParameters) ->
      Result(CmcResponse(CmcConversion), CmcRequestError),
    base_refresh_interval_ms: Int,
    logger: Logger,
  )
}

/// Builds a `RateSubscriberConfig` with a base refresh interval of at least 1000 ms.
pub fn new(
  currency_lookup: fn(Int) -> Result(Currency, Nil),
  kraken_interface: KrakenInterface,
  cmc_conversion_fetcher: fn(CmcConversionParameters) ->
    Result(CmcResponse(CmcConversion), CmcRequestError),
  base_refresh_interval_ms: Int,
  logger: Logger,
) -> Result(RateSubscriberConfig, String) {
  case base_refresh_interval_ms {
    interval if interval <= 0 -> Error("Interval must be positive")
    interval if interval < 1000 -> Error("Interval must be at least 1000ms")
    _ ->
      Ok(RateSubscriberConfig(
        currency_lookup:,
        kraken_interface:,
        cmc_conversion_fetcher:,
        base_refresh_interval_ms:,
        logger:,
      ))
  }
}

/// Returns the function that looks up a currency by ID.
pub fn get_currency_lookup(
  config: RateSubscriberConfig,
) -> fn(Int) -> Result(Currency, Nil) {
  config.currency_lookup
}

pub fn get_kraken_interface(config: RateSubscriberConfig) -> KrakenInterface {
  config.kraken_interface
}

/// Returns the function that fetches a CoinMarketCap conversion.
pub fn get_cmc_conversion_fetcher(
  config: RateSubscriberConfig,
) -> fn(CmcConversionParameters) ->
  Result(CmcResponse(CmcConversion), CmcRequestError) {
  config.cmc_conversion_fetcher
}

pub fn get_base_refresh_interval_ms(config: RateSubscriberConfig) -> Int {
  config.base_refresh_interval_ms
}

pub fn get_logger(config: RateSubscriberConfig) -> Logger {
  config.logger
}
