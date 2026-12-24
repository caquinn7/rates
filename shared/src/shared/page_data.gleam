import gleam/dynamic/decode.{type Decoder}
import gleam/int
import gleam/json.{type Json}
import shared/client_log_level.{type Level}
import shared/converter_state.{type ConverterState, ConverterState}
import shared/currency.{type Currency}

/// Initial data needed to render the currency exchange rate page.
/// Includes the currency catalog, converter state, and client log level.
/// Quotes arrive over WebSocket.
pub type PageData {
  PageData(
    currencies: List(Currency),
    converters: List(ConverterState),
    client_log_level: Level,
  )
}

pub fn encode(start_data: PageData) -> Json {
  json.object([
    #("currencies", json.array(start_data.currencies, currency.encode)),
    #("converters", json.array(start_data.converters, encode_converter_state)),
    #(
      "client_log_level",
      json.string(client_log_level.to_string(start_data.client_log_level)),
    ),
  ])
}

pub fn decoder() -> Decoder(PageData) {
  use currencies <- decode.field("currencies", decode.list(currency.decoder()))
  use converters <- decode.field(
    "converters",
    decode.list(converter_state_decoder()),
  )
  use client_log_level <- decode.optional_field(
    "client_log_level",
    client_log_level.Warning,
    decode.map(decode.string, client_log_level.parse),
  )
  decode.success(PageData(currencies:, converters:, client_log_level:))
}

fn encode_converter_state(state: ConverterState) -> Json {
  json.object([
    #("from", json.int(state.from)),
    #("to", json.int(state.to)),
    #("amount", json.float(state.amount)),
  ])
}

fn converter_state_decoder() -> Decoder(ConverterState) {
  use from <- decode.field("from", decode.int)
  use to <- decode.field("to", decode.int)
  use amount <- decode.field(
    "amount",
    decode.one_of(decode.float, [decode.map(decode.int, int.to_float)]),
  )
  decode.success(ConverterState(from:, to:, amount:))
}
