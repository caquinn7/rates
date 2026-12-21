/// Currency search over HTTP.
import gleam/dynamic/decode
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
  rsvp.get("/api/currencies?symbol=" <> symbol, handler)
}
