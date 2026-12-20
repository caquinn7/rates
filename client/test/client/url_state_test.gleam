import client/converter.{type Converter}
import client/converter/side.{Left, Right}
import client/url_state
import gleam/option.{Some}
import shared/client_state.{ClientState, ConverterState}
import shared/currency.{Crypto, Fiat}
import shared/numbers/positive_float

pub fn from_converters_preserves_order_and_amounts_test() {
  let converters = [
    new_converter("first", #(1, 2), "100"),
    new_converter("second", #(2, 3), "2.5"),
    new_converter("third", #(3, 1), "500"),
  ]

  assert url_state.from_converters(converters)
    == ClientState([
      ConverterState(1, 2, 100.0),
      ConverterState(2, 3, 2.5),
      ConverterState(3, 1, 500.0),
    ])
  assert url_state.from_converters([]) == ClientState([])
}

pub fn from_converters_uses_default_amount_when_unparseable_test() {
  let target =
    new_converter("first", #(1, 2), "100")
    |> converter.with_amount(Left, "not a number")

  assert url_state.from_converters([target])
    == ClientState([ConverterState(1, 2, 1.0)])
}

pub fn save_waits_for_all_calculated_left_amounts_test() {
  use <- with_browser
  let ready = new_converter("first", #(1, 2), "10")
  let pending =
    new_converter("second", #(2, 3), "25")
    |> converter.with_amount(Right, "100")

  url_state.save([ready])
  let previous_state = encoded_state()
  assert previous_state == "v1:1-2-10"
  assert url_write_count() == 1

  url_state.save([ready, pending])
  assert encoded_state() == previous_state
  assert url_write_count() == 1

  let resolved =
    converter.with_rate(pending, Some(positive_float.from_float_unsafe(4.0)))
  url_state.save([ready, resolved])
  assert encoded_state() == "v1:1-2-10;2-3-25"
  assert url_write_count() == 2
  assert history_state() == "{\"page\":\"rates\"}"
}

pub fn save_handles_unparseable_left_amount_and_empty_list_test() {
  use <- with_browser
  let target = new_converter("first", #(1, 2), "invalid")

  url_state.save([target])
  assert encoded_state() == "v1:1-2"
  assert url_write_count() == 1

  url_state.save([])
  assert encoded_state() == "v1:"
  assert url_write_count() == 2
}

fn new_converter(id: String, pair: #(Int, Int), amount: String) -> Converter {
  let assert Ok(target) =
    converter.new(
      id,
      [
        Fiat(1, "United States Dollar", "USD", "$"),
        Crypto(2, "Bitcoin", "BTC", Some(1)),
        Crypto(3, "Ethereum", "ETH", Some(2)),
      ],
      pair,
      amount,
    )
  target
}

@external(javascript, "./url_persistence_test_ffi.mjs", "withBrowser")
fn with_browser(run: fn() -> Nil) -> Nil

@external(javascript, "./url_persistence_test_ffi.mjs", "encodedState")
fn encoded_state() -> String

@external(javascript, "./url_persistence_test_ffi.mjs", "urlWriteCount")
fn url_write_count() -> Int

@external(javascript, "./url_persistence_test_ffi.mjs", "historyState")
fn history_state() -> String
