/// Currency search over HTTP.
import gleam/dynamic/decode
import gleam/uri
import lustre/effect.{type Effect}
import rsvp
import shared/currency.{type Currency}

/// Search currencies by symbol.
pub fn get_currencies(
  symbol: String,
  handler: fn(Result(List(Currency), rsvp.Error(String))) -> msg,
) -> Effect(msg) {
  let currencies_decoder = decode.list(currency.decoder())
  let handler = rsvp.expect_json(currencies_decoder, handler)
  let query = uri.query_to_string([#("symbol", symbol)])
  rsvp.get("/api/currencies?" <> query, handler)
}
