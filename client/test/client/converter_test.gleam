import client/converter.{
  EmptyCurrencyList, NotTracked, SelectedCurrencyNotFound, Waiting,
}
import client/converter/amount_input
import client/converter/currency_selector
import client/converter/side.{Left, Right}
import client/currency/collection as currency_collection
import client/support/converter_fixture.{empty_converter}
import gleam/list
import gleam/option.{None, Some}
import shared/currency.{Crypto}
import shared/numbers/non_negative_float
import shared/numbers/positive_float
import shared/rates/rate_request.{RateRequest}
import shared/websocket_response.{RateUnavailable}

// new

pub fn new_returns_error_when_currency_list_is_empty_test() {
  assert converter.new("test", [], #(1, 2), "100") == Error(EmptyCurrencyList)
}

pub fn new_returns_error_when_left_currency_id_not_found_test() {
  let currencies = [
    Crypto(1, "BTC", "Bitcoin", None),
    Crypto(2, "ETH", "Ethereum", None),
  ]

  assert converter.new("test", currencies, #(999, 2), "100")
    == Error(SelectedCurrencyNotFound(999))
}

pub fn new_returns_error_when_right_currency_id_not_found_test() {
  let currencies = [
    Crypto(1, "BTC", "Bitcoin", None),
    Crypto(2, "ETH", "Ethereum", None),
  ]

  assert converter.new("test", currencies, #(1, 999), "100")
    == Error(SelectedCurrencyNotFound(999))
}

pub fn new_returns_ok_with_valid_inputs_test() {
  let currencies = [
    Crypto(1, "BTC", "Bitcoin", None),
    Crypto(2, "ETH", "Ethereum", None),
  ]

  let result = converter.new("my-converter", currencies, #(1, 2), "100.50")

  let assert Ok(converter) = result

  let left_converter_input = converter.get_converter_input(converter, Left)
  let left_currency_selector = left_converter_input.currency_selector

  let right_converter_input = converter.get_converter_input(converter, Right)
  let right_currency_selector = right_converter_input.currency_selector

  assert converter.get_id(converter) == "my-converter"
  assert converter.get_last_edited(converter) == Left

  assert currency_selector.get_id(left_currency_selector)
    == "currency-selector-my-converter-left"
  assert currency_selector.get_id(right_currency_selector)
    == "currency-selector-my-converter-right"

  assert converter.get_master_currency_list(converter) == currencies

  assert currency_selector.get_selected_currency(left_currency_selector).id == 1
  assert currency_selector.get_selected_currency(right_currency_selector).id
    == 2

  assert currency_collection.flatten(currency_selector.get_currencies(
      left_currency_selector,
    ))
    == [Crypto(2, "ETH", "Ethereum", None)]
  assert currency_collection.flatten(currency_selector.get_currencies(
      right_currency_selector,
    ))
    == [Crypto(1, "BTC", "Bitcoin", None)]

  assert converter.get_rate(converter) == None
  assert converter.get_rate_status(converter) == NotTracked
  assert amount_input.get_parsed(right_converter_input.amount_input) == None

  assert amount_input.get_parsed(left_converter_input.amount_input)
    == Some(non_negative_float.from_float_unsafe(100.5))
}

// with_master_currency_list

pub fn arm_loading_indicator_accepts_positive_tokens_while_waiting_test() {
  let waiting =
    empty_converter()
    |> converter.with_amount(Right, "100")
    |> converter.waiting_for_rate
  assert converter.get_rate_status(waiting) == Waiting(0, False)

  assert converter.arm_loading_indicator(waiting, 0) == Error(Nil)
  assert converter.arm_loading_indicator(waiting, -1) == Error(Nil)
  let assert Ok(armed) = converter.arm_loading_indicator(waiting, 1)
  assert converter.get_rate_status(armed) == Waiting(1, False)
  assert converter.get_rate(armed) == None
  assert converter.get_last_edited(armed) == Right
  assert converter.get_converter_input(armed, Left)
    == converter.get_converter_input(waiting, Left)
  assert converter.get_converter_input(armed, Right)
    == converter.get_converter_input(waiting, Right)
}

pub fn show_loading_indicator_requires_the_current_armed_token_test() {
  let waiting = converter.waiting_for_rate(empty_converter())
  assert converter.show_loading_indicator(waiting, 0) == Error(Nil)
  assert converter.show_loading_indicator(waiting, -1) == Error(Nil)
  assert converter.show_loading_indicator(waiting, 1) == Error(Nil)

  let assert Ok(armed) = converter.arm_loading_indicator(waiting, 1)
  let assert Ok(visible) = converter.show_loading_indicator(armed, 1)
  assert converter.get_rate_status(visible) == Waiting(1, True)
  assert converter.show_loading_indicator(visible, 1) == Ok(visible)

  let assert Ok(rearmed) = converter.arm_loading_indicator(visible, 2)
  assert converter.get_rate_status(rearmed) == Waiting(2, False)
  assert converter.show_loading_indicator(rearmed, 1) == Error(Nil)
  let assert Ok(visible) = converter.show_loading_indicator(rearmed, 2)
  assert converter.get_rate_status(visible) == Waiting(2, True)

  let waiting = converter.waiting_for_rate(visible)
  assert converter.get_rate_status(waiting) == Waiting(0, False)
  assert converter.show_loading_indicator(waiting, 2) == Error(Nil)
}

pub fn loading_indicator_operations_reject_settled_rate_statuses_test() {
  let waiting = converter.waiting_for_rate(empty_converter())
  let assert Ok(armed) = converter.arm_loading_indicator(waiting, 1)
  let settled = [
    converter.with_rate(armed, Some(positive_float.from_float_unsafe(2.0))),
    converter.with_rate(armed, None),
    converter.with_rate_error(armed, RateUnavailable),
  ]
  list.each(settled, fn(target) {
    assert converter.arm_loading_indicator(target, 2) == Error(Nil)
    assert converter.show_loading_indicator(target, 1) == Error(Nil)
  })
}

// with_rate

pub fn get_converter_input_returns_correct_side_test() {
  let target = empty_converter()

  let left = converter.get_converter_input(target, Left)
  let right = converter.get_converter_input(target, Right)

  assert currency_selector.get_id(left.currency_selector)
    == "currency-selector-test-left"
  assert currency_selector.get_id(right.currency_selector)
    == "currency-selector-test-right"
  assert currency_selector.get_selected_currency(left.currency_selector).id == 3
  assert currency_selector.get_selected_currency(right.currency_selector).id
    == 2
}

// to_rate_request

pub fn to_rate_request_extracts_currency_ids_test() {
  let assert Ok(target) =
    converter.new(
      "test",
      [
        Crypto(1, "Bitcoin", "BTC", None),
        Crypto(2, "Ethereum", "ETH", None),
      ],
      #(1, 2),
      "",
    )

  assert converter.to_rate_request(target) == RateRequest(1, 2)
}
// update - UserFocusedAmount
