import gleam/dict.{type Dict}
import gleam/dynamic/decode.{type Decoder}
import gleam/option.{type Option}
import server/utils/time
import shared/numbers/positive_float.{type PositiveFloat}

/// CoinMarketCap conversion quotes for a given amount of a source currency.
pub type CmcConversion {
  CmcConversion(
    /// CoinMarketCap ID of the source currency.
    id: Int,
    /// Symbol of the source currency, such as `BTC`.
    symbol: String,
    /// Full name of the source currency, such as `Bitcoin`.
    name: String,
    /// Positive amount in units of the source currency.
    amount: PositiveFloat,
    /// When the source currency’s market value was recorded, in Unix milliseconds.
    last_updated: Int,
    /// Conversion quotes keyed by the target currencies' CoinMarketCap IDs as strings.
    quote: Dict(String, QuoteItem),
  )
}

/// A CoinMarketCap conversion quote for one target currency.
pub type QuoteItem {
  QuoteItem(
    /// The converted amount in target currency units, or `None` if unavailable.
    price: Option(PositiveFloat),
    /// When the destination currency’s market value was recorded, in Unix milliseconds.
    last_updated: Int,
  )
}

pub fn decoder() -> Decoder(CmcConversion) {
  use id <- decode.field("id", decode.int)
  use symbol <- decode.field("symbol", decode.string)
  use name <- decode.field("name", decode.string)
  use amount <- decode.field("amount", positive_float.decoder())
  use last_updated <- decode.field("last_updated", time.rfc3339_ms_decoder())
  use quote <- decode.field(
    "quote",
    decode.dict(decode.string, quote_item_decoder()),
  )
  decode.success(CmcConversion(
    id:,
    symbol:,
    name:,
    amount:,
    last_updated:,
    quote:,
  ))
}

fn quote_item_decoder() -> Decoder(QuoteItem) {
  use price <- decode.field("price", decode.optional(positive_float.decoder()))
  use last_updated <- decode.field("last_updated", time.rfc3339_ms_decoder())
  decode.success(QuoteItem(price:, last_updated:))
}
