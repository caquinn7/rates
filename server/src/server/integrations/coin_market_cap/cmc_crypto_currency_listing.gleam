import gleam/dynamic/decode.{type Decoder}
import gleam/float
import gleam/int
import gleam/option.{type Option, Some}
import server/utils/time

/// A cryptocurrency returned by CoinMarketCap's latest listings endpoint.
pub type CmcCryptoCurrencyListing {
  CmcCryptoCurrencyListing(
    /// CoinMarketCap ID of the listed cryptocurrency.
    id: Int,
    /// Full name of the cryptocurrency, such as `Bitcoin`.
    name: String,
    /// Symbol of the cryptocurrency, such as `BTC`.
    symbol: String,
    /// URL-friendly name used by CoinMarketCap, such as `bitcoin`.
    slug: String,
    /// Market cap rank requested with `aux=cmc_rank`.
    cmc_rank: Int,
    /// Last update to the listing, in Unix milliseconds.
    last_updated: Int,
    /// Price quotes in the requested conversion currencies.
    quote: List(CmcListingQuote),
  )
}

/// A price quote for a listed cryptocurrency in one currency.
pub type CmcListingQuote {
  CmcListingQuote(
    /// CoinMarketCap ID of the quote currency, such as `2781` for USD.
    id: Int,
    /// Symbol of the quote currency, such as `USD`.
    symbol: String,
    /// Price of one unit of the listed cryptocurrency in the quote currency,
    /// or `None` if unavailable or outside the range of `Float`.
    price: Option(Float),
    /// Last update to the quote, in Unix milliseconds.
    last_updated: Int,
  )
}

/// Decodes one entry from CoinMarketCap's latest listings response. The entry
/// requires `cmc_rank` (requested with `aux=cmc_rank`) and a `quote` array,
/// which may be empty. Timestamps are converted from RFC 3339 to Unix milliseconds.
///
/// Each quote requires a `price` field. A JSON `null` or an integer outside the
/// range of `Float` decodes as `None`.
pub fn decoder() -> Decoder(CmcCryptoCurrencyListing) {
  use id <- decode.field("id", decode.int)
  use name <- decode.field("name", decode.string)
  use symbol <- decode.field("symbol", decode.string)
  use slug <- decode.field("slug", decode.string)
  use cmc_rank <- decode.field("cmc_rank", decode.int)
  use last_updated <- decode.field("last_updated", time.rfc3339_ms_decoder())
  use quote <- decode.field("quote", decode.list(quote_decoder()))
  decode.success(CmcCryptoCurrencyListing(
    id:,
    name:,
    symbol:,
    slug:,
    cmc_rank:,
    last_updated:,
    quote:,
  ))
}

fn quote_decoder() -> Decoder(CmcListingQuote) {
  use id <- decode.field("id", decode.int)
  use symbol <- decode.field("symbol", decode.string)
  use price <- decode.field(
    "price",
    price_decoder()
      |> decode.optional
      |> decode.map(option.flatten),
  )
  use last_updated <- decode.field("last_updated", time.rfc3339_ms_decoder())
  decode.success(CmcListingQuote(id:, symbol:, price:, last_updated:))
}

fn price_decoder() -> Decoder(Option(Float)) {
  decode.float
  |> decode.map(Some)
  |> decode.one_of(or: [
    decode.map(decode.int, fn(value) {
      // An oversized JSON integer is a decoded number, but cannot be a price.
      { int.to_string(value) <> ".0" }
      |> float.parse
      |> option.from_result
    }),
  ])
}
