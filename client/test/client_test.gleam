import client
import client/converter.{Waiting}
import client/converter/amount_input
import client/converter/side.{Left, Right}
import client/logger
import client/network/rates
import client/url_state
import gleam/list
import gleam/option.{None, Some}
import gleeunit
import shared/client_log_level.{Warning}
import shared/client_state.{ConverterState}
import shared/currency.{Crypto, Fiat}
import shared/numbers/non_negative_float
import shared/page_data.{PageData}

pub fn main() {
  logger.set_level(client_log_level.Off)
  gleeunit.main()
}

pub fn model_from_page_data_constructs_waiting_converters_test() {
  let currencies = [
    Fiat(1, "United States Dollar", "USD", "$"),
    Crypto(2, "Bitcoin", "BTC", Some(1)),
    Crypto(3, "Ethereum", "ETH", Some(2)),
  ]
  let converter_states = [
    ConverterState(from: 1, to: 2, amount: 100.0),
    ConverterState(from: 2, to: 3, amount: 2.5),
  ]
  let data =
    PageData(
      currencies:,
      converters: converter_states,
      client_log_level: Warning,
    )

  let model = client.model_from_page_data(data)

  assert model.currencies == currencies
  assert rates.get_status(model.rate_connection) == rates.Connecting
  assert url_state.from_converters(model.converters).converters
    == converter_states

  let assert [converter1, converter2] = model.converters
  assert converter.get_id(converter1) == "converter-1"
  assert converter.get_id(converter2) == "converter-2"
  assert converter.get_selected_currency_id(converter1, Left) == 1
  assert converter.get_selected_currency_id(converter1, Right) == 2
  assert converter.get_selected_currency_id(converter2, Left) == 2
  assert converter.get_selected_currency_id(converter2, Right) == 3
  assert converter.get_parsed_amount(converter1, Left)
    == Some(non_negative_float.from_float_unsafe(100.0))
  assert converter.get_parsed_amount(converter2, Left)
    == Some(non_negative_float.from_float_unsafe(2.5))

  list.each(model.converters, fn(target) {
    assert converter.get_rate(target) == None
    assert converter.get_rate_status(target) == Waiting(0, False)
    assert converter.get_parsed_amount(target, Right) == None
    assert amount_input.get_display_text(
        converter.get_converter_input(target, Right).amount_input,
      )
      == ""
  })
}

pub fn model_from_page_data_preserves_duplicate_pairs_and_small_amounts_test() {
  let converter_states = [
    ConverterState(1, 2781, 0.00000001),
    ConverterState(1, 2781, 20.0),
  ]
  let data =
    PageData(
      currencies: [
        Crypto(1, "Bitcoin", "BTC", Some(1)),
        Fiat(2781, "United States Dollar", "USD", "$"),
      ],
      converters: converter_states,
      client_log_level: Warning,
    )

  let model = client.model_from_page_data(data)
  let assert [first, second] = model.converters
  assert converter.get_id(first) == "converter-1"
  assert converter.get_id(second) == "converter-2"
  assert url_state.from_converters(model.converters).converters
    == converter_states
  assert converter.get_rate_status(first) == Waiting(0, False)
  assert converter.get_rate_status(second) == Waiting(0, False)
}
