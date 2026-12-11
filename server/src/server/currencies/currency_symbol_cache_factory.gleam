import gleam/erlang/process
import gleam/option.{type Option, Some}
import gleam/otp/actor
import gleam/result
import server/currencies/cmc_currency_handler.{type FetchError}
import server/currencies/currency_repository.{type CurrencyRepository}
import server/currencies/currency_symbol_cache.{type CurrencySymbolCache}
import server/integrations/coin_market_cap/client.{
  type CmcRequestError, type CmcResponse,
}
import server/integrations/coin_market_cap/cmc_crypto_currency.{
  type CmcCryptoCurrency,
}

/// Requests cryptocurrencies with an optional symbol filter. The API key and
/// result limit are already bound; `None` requests an unfiltered listing.
pub type RequestCmcCryptosBySymbol =
  fn(Option(String)) ->
    Result(CmcResponse(List(CmcCryptoCurrency)), CmcRequestError)

/// Starts a named symbol cache actor backed by `currency_repository` and
/// CoinMarketCap, suitable for OTP supervision.
///
/// Cache hits read the repository directly; misses are serialized through the
/// named actor and fetched via `request_cmc_cryptos(Some(symbol))`, inserting
/// successful results before replying. Fetch failures invoke `on_fetch_failed`
/// and return `Error(Nil)`. Because the handle uses a named subject, callers
/// keep resolving the replacement actor after in-place restarts.
pub fn start_named(
  name: process.Name(currency_symbol_cache.Message),
  currency_repository: CurrencyRepository,
  request_cmc_cryptos: RequestCmcCryptosBySymbol,
  on_fetch_failed: fn(FetchError) -> Nil,
) -> actor.StartResult(CurrencySymbolCache) {
  let fetch_and_cache = fn(symbol) {
    let request_cryptos = fn() { request_cmc_cryptos(Some(symbol)) }

    request_cryptos
    |> cmc_currency_handler.get_cryptos
    |> result.map(fn(currencies) {
      currency_repository.insert(currencies)
      currencies
    })
    |> result.map_error(on_fetch_failed)
  }

  currency_symbol_cache.start_named(
    name,
    currency_repository.get_by_symbol,
    fetch_and_cache,
  )
}
