import client/converter.{
  AmountCommitDue, AmountCommitted, CurrencySelected, EmptyCurrencyList,
  FocusOnCurrencyFilter, NotTracked, RequestCurrencies, RequestRate,
  ScheduleAmountCommit, ScrollToFocusedOption, SelectedCurrencyNotFound,
  UserClickedCurrencySelector, UserEnteredAmount, UserFilteredCurrencies,
  UserFocusedAmount, UserPressedKeyInCurrencySelector, Waiting,
}
import client/converter/amount_input.{Decreased, Increased, NoChange}
import client/converter/currency_selector
import client/converter/side.{Left, Right}
import client/currency/collection as currency_collection
import client/currency/formatting as currency_formatting
import client/ui/auto_resize_input.{InputEvent}
import client/ui/button_dropdown.{ArrowDown, ArrowUp, Enter, Other}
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

pub fn with_master_currency_list_updates_master_list_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Right, "100")
    |> converter.with_rate(Some(positive_float.from_float_unsafe(100.0)))

  let new_currencies = [
    Crypto(1, "BTC", "Bitcoin", None),
    Crypto(2, "ETH", "Ethereum", None),
  ]

  let result = converter.with_master_currency_list(target, new_currencies)

  assert converter.get_master_currency_list(result) == new_currencies
}

pub fn with_master_currency_list_refilters_both_sides_test() {
  let currencies = [
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Crypto(2, "Ethereum", "ETH", Some(2)),
    Crypto(3, "Litecoin", "LTC", Some(3)),
  ]

  let assert Ok(target) =
    converter.new(
      "test",
      [
        Crypto(2, "Ethereum", "ETH", Some(2)),
        Crypto(4, "Ripple", "XRP", Some(4)),
        Crypto(5, "Bitcoin Cash", "BCH", Some(5)),
      ],
      #(4, 2),
      "",
    )
  let #(converter_with_mixed_state, _) =
    converter.update(target, UserFilteredCurrencies(Left, "bit"))

  let result =
    converter.with_master_currency_list(converter_with_mixed_state, currencies)

  // Should update master list
  assert converter.get_master_currency_list(result) == currencies

  // Both sides should have been re-filtered using the updated list.
  let left_currencies =
    currency_selector.get_currencies(
      converter.get_converter_input(result, Left).currency_selector,
    )
  let right_currencies =
    currency_selector.get_currencies(
      converter.get_converter_input(result, Right).currency_selector,
    )

  assert currency_collection.flatten(left_currencies)
    == [
      Crypto(1, "Bitcoin", "BTC", Some(1)),
    ]
  assert currency_collection.flatten(right_currencies)
    == [
      Crypto(1, "Bitcoin", "BTC", Some(1)),
      Crypto(3, "Litecoin", "LTC", Some(3)),
    ]

  // Filter text should be preserved
  assert currency_selector.get_currency_filter(
      converter.get_converter_input(result, Left).currency_selector,
    )
    == "bit"
  assert currency_selector.get_currency_filter(
      converter.get_converter_input(result, Right).currency_selector,
    )
    == ""

  // Selected currencies should be preserved
  assert currency_selector.get_selected_currency(
      converter.get_converter_input(result, Left).currency_selector,
    ).id
    == 4
  assert currency_selector.get_selected_currency(
      converter.get_converter_input(result, Right).currency_selector,
    ).id
    == 2
}

pub fn with_master_currency_list_clears_focus_before_enter_test() {
  let #(opened, _) =
    converter.update(empty_converter(), UserClickedCurrencySelector(Left))
  let #(focused, effect) =
    converter.update(opened, UserPressedKeyInCurrencySelector(Left, ArrowUp))
  assert effect == [ScrollToFocusedOption(Left)]

  assert converter.with_master_currency_list(
      focused,
      converter.get_master_currency_list(focused),
    )
    == focused

  let refreshed =
    converter.with_master_currency_list(focused, [
      Crypto(1, "Bitcoin", "BTC", Some(1)),
      Crypto(3, "Litecoin", "LTC", Some(3)),
    ])
  let selector =
    converter.get_converter_input(refreshed, Left).currency_selector
  assert currency_selector.get_focused_index(selector) == None
  assert currency_selector.is_dropdown_visible(selector)

  let #(result, effect) =
    converter.update(refreshed, UserPressedKeyInCurrencySelector(Left, Enter))
  assert result == refreshed
  assert effect == []
}

// loading indicator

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

pub fn with_rate_calculates_right_side_when_left_edited_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Left, "100")

  let rate = Some(positive_float.from_float_unsafe(2.5))
  let result = converter.with_rate(target, rate)

  // Left side should remain unchanged (user input preserved)
  assert amount_input.get_display_text(
      converter.get_converter_input(result, Left).amount_input,
    )
    == "100"
  assert amount_input.get_parsed(
      converter.get_converter_input(result, Left).amount_input,
    )
    == Some(non_negative_float.from_float_unsafe(100.0))

  // Right side should be calculated: 100 * 2.5 = 250
  let right_input = converter.get_converter_input(result, Right)
  assert amount_input.get_display_text(right_input.amount_input) == "250"
  assert amount_input.get_parsed(right_input.amount_input)
    == Some(non_negative_float.from_float_unsafe(250.0))

  // Rate should be updated
  assert converter.get_rate(result) == rate

  // Other state should be preserved
  assert converter.get_last_edited(result) == Left
}

pub fn with_rate_calculates_left_side_when_right_edited_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Right, "500")

  let rate = Some(positive_float.from_float_unsafe(4.0))
  let result = converter.with_rate(target, rate)

  // Right side should remain unchanged (user input preserved)
  assert amount_input.get_display_text(
      converter.get_converter_input(result, Right).amount_input,
    )
    == "500"
  assert amount_input.get_parsed(
      converter.get_converter_input(result, Right).amount_input,
    )
    == Some(non_negative_float.from_float_unsafe(500.0))

  // Left side should be calculated: 500 / 4.0 = 125
  let left_input = converter.get_converter_input(result, Left)
  assert amount_input.get_display_text(left_input.amount_input) == "125"
  assert amount_input.get_parsed(left_input.amount_input)
    == Some(non_negative_float.from_float_unsafe(125.0))

  // Rate should be updated
  assert converter.get_rate(result) == rate

  // Other state should be preserved
  assert converter.get_last_edited(result) == Right
}

pub fn with_rate_no_conversion_when_no_parsed_amount_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Left, "invalid")

  let rate = Some(positive_float.from_float_unsafe(2.5))
  let result = converter.with_rate(target, rate)

  // Neither side should be recalculated since there's no valid parsed amount
  assert amount_input.get_display_text(
      converter.get_converter_input(result, Left).amount_input,
    )
    == "invalid"
  assert amount_input.get_parsed(
      converter.get_converter_input(result, Left).amount_input,
    )
    == None

  assert amount_input.get_display_text(
      converter.get_converter_input(result, Right).amount_input,
    )
    == ""
  assert amount_input.get_parsed(
      converter.get_converter_input(result, Right).amount_input,
    )
    == None

  // Rate should still be updated
  assert converter.get_rate(result) == rate

  // Other state should be preserved
  assert converter.get_last_edited(result) == Left
}

pub fn with_rate_handles_none_rate_when_left_side_is_last_edited_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Left, "100")
    |> converter.with_rate(Some(positive_float.from_float_unsafe(1.0)))

  let result = converter.with_rate(target, None)

  // Left side should remain unchanged
  let left_amount_input =
    converter.get_converter_input(result, Left).amount_input

  assert amount_input.get_display_text(left_amount_input) == "100"
  assert amount_input.get_parsed(left_amount_input)
    == Some(non_negative_float.from_float_unsafe(100.0))

  // Right side should show "price not tracked" when rate is None
  let right_amount_input =
    converter.get_converter_input(result, Right).amount_input

  assert amount_input.get_display_text(right_amount_input)
    == "price not tracked"
  assert amount_input.get_parsed(right_amount_input) == None

  // Rate should be updated to None
  assert converter.get_rate(result) == None

  // Other state should be preserved
  assert converter.get_last_edited(result) == Left
}

pub fn with_rate_handles_none_rate_when_right_side_is_last_edited_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Right, "250")
    |> converter.with_rate(Some(positive_float.from_float_unsafe(1.0)))

  let result = converter.with_rate(target, None)

  // Right side should remain unchanged
  let right_amount_input =
    converter.get_converter_input(result, Right).amount_input

  assert amount_input.get_display_text(right_amount_input) == "250"
  assert amount_input.get_parsed(right_amount_input)
    == Some(non_negative_float.from_float_unsafe(250.0))

  // Left side should show "price not tracked" when rate is None
  let left_amount_input =
    converter.get_converter_input(result, Left).amount_input

  assert amount_input.get_display_text(left_amount_input) == "price not tracked"
  assert amount_input.get_parsed(left_amount_input) == None

  // Rate should be updated to None
  assert converter.get_rate(result) == None

  // Other state should be preserved
  assert converter.get_last_edited(result) == Right
}

pub fn with_rate_transitions_from_none_to_some_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Left, "100")
    |> converter.with_rate(None)

  // Transition to valid rate
  let rate = Some(positive_float.from_float_unsafe(3.0))
  let result = converter.with_rate(target, rate)

  // Left side should remain unchanged
  let left_amount_input =
    converter.get_converter_input(result, Left).amount_input

  assert amount_input.get_display_text(left_amount_input) == "100"
  assert amount_input.get_parsed(left_amount_input)
    == Some(non_negative_float.from_float_unsafe(100.0))

  // Right side should now have converted value: 100 * 3.0 = 300
  let right_amount_input =
    converter.get_converter_input(result, Right).amount_input

  assert amount_input.get_display_text(right_amount_input) == "300"
  assert amount_input.get_parsed(right_amount_input)
    == Some(non_negative_float.from_float_unsafe(300.0))

  // Rate should be updated
  assert converter.get_rate(result) == rate
}

pub fn with_rate_sets_border_color_to_none_when_no_parsed_amount_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Left, "invalid")

  let rate = Some(positive_float.from_float_unsafe(2.5))
  let result = converter.with_rate(target, rate)

  // Right side should not glow when there's no conversion
  assert amount_input.get_border_color(
      converter.get_converter_input(result, Right).amount_input,
    )
    == None
}

pub fn with_rate_sets_border_color_to_none_when_rate_is_none_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Left, "100")

  let result = converter.with_rate(target, None)

  // Right side should not glow when rate is None (shows "price not tracked")
  assert amount_input.get_border_color(
      converter.get_converter_input(result, Right).amount_input,
    )
    == None
}

pub fn with_rate_sets_right_border_color_to_some_when_left_side_edited_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Left, "50")

  let rate = Some(positive_float.from_float_unsafe(3.0))
  let result = converter.with_rate(target, rate)

  // Right side should glow
  assert amount_input.get_border_color(
      converter.get_converter_input(result, Right).amount_input,
    )
    != None
  // Left side should not glow
  assert amount_input.get_border_color(
      converter.get_converter_input(result, Left).amount_input,
    )
    == None
}

pub fn with_rate_sets_left_border_color_to_some_when_right_side_edited_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Right, "200")

  let rate = Some(positive_float.from_float_unsafe(5.0))
  let result = converter.with_rate(target, rate)

  // Left side should glow
  assert amount_input.get_border_color(
      converter.get_converter_input(result, Left).amount_input,
    )
    != None
  // Right side should not glow
  assert amount_input.get_border_color(
      converter.get_converter_input(result, Right).amount_input,
    )
    == None
}

// rate change colors

pub fn with_rate_border_color_returns_no_change_when_rates_equal_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Left, "100")
    |> converter.with_rate(Some(positive_float.from_float_unsafe(2.0)))

  let result =
    converter.with_rate(target, Some(positive_float.from_float_unsafe(2.0)))
  assert amount_input.get_border_color(
      converter.get_converter_input(result, Right).amount_input,
    )
    == Some(NoChange)
}

pub fn with_rate_border_color_returns_increased_when_rate_increases_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Left, "100")
    |> converter.with_rate(Some(positive_float.from_float_unsafe(2.0)))

  let result =
    converter.with_rate(target, Some(positive_float.from_float_unsafe(3.0)))
  assert amount_input.get_border_color(
      converter.get_converter_input(result, Right).amount_input,
    )
    == Some(Increased)
}

pub fn with_rate_border_color_returns_decreased_when_rate_decreases_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Left, "100")
    |> converter.with_rate(Some(positive_float.from_float_unsafe(3.0)))

  let result =
    converter.with_rate(target, Some(positive_float.from_float_unsafe(2.0)))
  assert amount_input.get_border_color(
      converter.get_converter_input(result, Right).amount_input,
    )
    == Some(Decreased)
}

pub fn with_rate_border_color_returns_no_change_when_no_previous_rate_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Left, "100")
    |> converter.with_rate(None)

  let result =
    converter.with_rate(target, Some(positive_float.from_float_unsafe(2.0)))
  assert amount_input.get_border_color(
      converter.get_converter_input(result, Right).amount_input,
    )
    == Some(NoChange)
}

pub fn with_rate_border_color_returns_none_when_new_rate_is_none_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Left, "100")
    |> converter.with_rate(Some(positive_float.from_float_unsafe(2.0)))

  let result = converter.with_rate(target, None)
  assert amount_input.get_border_color(
      converter.get_converter_input(result, Right).amount_input,
    )
    == None
}

// with_glow_cleared

pub fn with_glow_cleared_sets_border_color_to_none_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Left, "50")
    |> converter.with_rate(Some(positive_float.from_float_unsafe(3.0)))

  assert amount_input.get_border_color(
      converter.get_converter_input(target, Right).amount_input,
    )
    != None

  let result = converter.with_glow_cleared(target, Right)

  assert amount_input.get_border_color(
      converter.get_converter_input(result, Right).amount_input,
    )
    == None
}

// with_amount

pub fn with_amount_successful_parse_with_rate_left_to_right_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Right, "")
    |> converter.with_rate(Some(positive_float.from_float_unsafe(2.5)))

  let result = converter.with_amount(target, Left, "100")

  // Left side (edited) should have the display text and parsed value
  let left_input = converter.get_converter_input(result, Left)
  assert amount_input.get_display_text(left_input.amount_input) == "100"
  assert amount_input.get_parsed(left_input.amount_input)
    == Some(non_negative_float.from_float_unsafe(100.0))

  // Right side should be converted: 100 * 2.5 = 250
  let right_input = converter.get_converter_input(result, Right)
  let expected_converted_amount = non_negative_float.from_float_unsafe(250.0)
  let expected_display =
    currency_formatting.format_currency_amount(
      currency_selector.get_selected_currency(right_input.currency_selector),
      expected_converted_amount,
    )

  assert amount_input.get_display_text(right_input.amount_input)
    == expected_display
  assert amount_input.get_parsed(right_input.amount_input)
    == Some(expected_converted_amount)

  // last_edited should be updated to the edited side
  assert converter.get_last_edited(result) == Left

  // Rate should remain unchanged
  assert converter.get_rate(result)
    == Some(positive_float.from_float_unsafe(2.5))
}

pub fn with_amount_successful_parse_with_rate_right_to_left_test() {
  let target =
    empty_converter()
    |> converter.with_rate(Some(positive_float.from_float_unsafe(4.0)))

  let result = converter.with_amount(target, Right, "200")

  // Right side (edited) should have the display text and parsed value
  let right_input = converter.get_converter_input(result, Right)
  assert amount_input.get_display_text(right_input.amount_input) == "200"
  assert amount_input.get_parsed(right_input.amount_input)
    == Some(non_negative_float.from_float_unsafe(200.0))

  // Left side should be converted: 200 / 4.0 = 50
  let left_input = converter.get_converter_input(result, Left)
  let expected_converted_amount = non_negative_float.from_float_unsafe(50.0)
  let expected_display =
    currency_formatting.format_currency_amount(
      currency_selector.get_selected_currency(left_input.currency_selector),
      expected_converted_amount,
    )

  assert amount_input.get_display_text(left_input.amount_input)
    == expected_display
  assert amount_input.get_parsed(left_input.amount_input)
    == Some(expected_converted_amount)

  // last_edited should be updated to the edited side
  assert converter.get_last_edited(result) == Right

  // Rate should remain unchanged
  assert converter.get_rate(result)
    == Some(positive_float.from_float_unsafe(4.0))
}

pub fn with_amount_successful_parse_without_rate_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Right, "")

  let result = converter.with_amount(target, Left, "100")

  // Left side (edited) should have the display text and parsed value
  let left_input = converter.get_converter_input(result, Left)
  assert amount_input.get_display_text(left_input.amount_input) == "100"
  assert amount_input.get_parsed(left_input.amount_input)
    == Some(non_negative_float.from_float_unsafe(100.0))

  // Right side should be empty (no rate means no conversion)
  let right_input = converter.get_converter_input(result, Right)
  assert amount_input.get_display_text(right_input.amount_input) == ""
  assert amount_input.get_parsed(right_input.amount_input) == None

  // last_edited should be updated to the edited side
  assert converter.get_last_edited(result) == Left

  // Rate should remain None
  assert converter.get_rate(result) == None
}

pub fn with_amount_failed_parse_clears_opposite_side_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Right, "100")
    |> converter.with_rate(Some(positive_float.from_float_unsafe(2.0)))

  // Enter invalid input that will fail to parse
  let result = converter.with_amount(target, Left, "invalid_input")

  // Left side (edited) should store the raw input but have no parsed value
  let left_result = converter.get_converter_input(result, Left)
  assert amount_input.get_display_text(left_result.amount_input)
    == "invalid_input"
  assert amount_input.get_parsed(left_result.amount_input) == None

  // Right side should be cleared (both display text and parsed value)
  let right_result = converter.get_converter_input(result, Right)
  assert amount_input.get_display_text(right_result.amount_input) == ""
  assert amount_input.get_parsed(right_result.amount_input) == None

  // last_edited should be updated to the edited side
  assert converter.get_last_edited(result) == Left

  // Rate should remain unchanged
  assert converter.get_rate(result)
    == Some(positive_float.from_float_unsafe(2.0))
}

pub fn with_amount_failed_parse_preserves_raw_input_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Right, "")

  let result = converter.with_amount(target, Left, "not_a_number")

  // Edited side should preserve the exact raw input
  let left_input = converter.get_converter_input(result, Left)
  assert amount_input.get_display_text(left_input.amount_input)
    == "not_a_number"
  assert amount_input.get_parsed(left_input.amount_input) == None

  // Opposite side should be cleared
  let right_input = converter.get_converter_input(result, Right)
  assert amount_input.get_display_text(right_input.amount_input) == ""
  assert amount_input.get_parsed(right_input.amount_input) == None

  // State management should work correctly
  assert converter.get_last_edited(result) == Left
}

pub fn with_amount_empty_string_clears_both_sides_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Right, "250")
    |> converter.with_rate(Some(positive_float.from_float_unsafe(2.5)))

  // Enter empty string (user clearing the field)
  let result = converter.with_amount(target, Left, "")

  // Left side (edited) should have empty display text and no parsed value
  let left_result = converter.get_converter_input(result, Left)
  assert amount_input.get_display_text(left_result.amount_input) == ""
  assert amount_input.get_parsed(left_result.amount_input) == None

  // Right side should also be cleared (follows failed parse behavior)
  let right_result = converter.get_converter_input(result, Right)
  assert amount_input.get_display_text(right_result.amount_input) == ""
  assert amount_input.get_parsed(right_result.amount_input) == None

  // last_edited should be updated to the edited side
  assert converter.get_last_edited(result) == Left

  // Rate should remain unchanged
  assert converter.get_rate(result)
    == Some(positive_float.from_float_unsafe(2.5))
}

pub fn with_amount_zero_input_converts_correctly_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Right, "")
    |> converter.with_rate(Some(positive_float.from_float_unsafe(2.5)))

  let result = converter.with_amount(target, Left, "0")

  // Left side (edited) should have "0" as display text and zero as parsed value
  let left_input = converter.get_converter_input(result, Left)
  assert amount_input.get_display_text(left_input.amount_input) == "0"
  assert amount_input.get_parsed(left_input.amount_input)
    == Some(non_negative_float.from_float_unsafe(0.0))

  // Right side should be converted: 0 * 2.5 = 0
  let right_input = converter.get_converter_input(result, Right)
  let expected_converted_amount = non_negative_float.from_float_unsafe(0.0)
  let expected_display =
    currency_formatting.format_currency_amount(
      currency_selector.get_selected_currency(right_input.currency_selector),
      expected_converted_amount,
    )

  assert amount_input.get_display_text(right_input.amount_input)
    == expected_display
  assert amount_input.get_parsed(right_input.amount_input)
    == Some(expected_converted_amount)

  // last_edited should be updated to the edited side
  assert converter.get_last_edited(result) == Left

  // Rate should remain unchanged
  assert converter.get_rate(result)
    == Some(positive_float.from_float_unsafe(2.5))
}

pub fn with_amount_accepts_valid_comma_grouping_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Right, "")
    |> converter.with_rate(Some(positive_float.from_float_unsafe(2.0)))

  // The parser validates the comma grouping before removing separators.
  let result = converter.with_amount(target, Left, "1,000")

  // Left side should parse successfully and format with comma
  let left_input = converter.get_converter_input(result, Left)
  assert amount_input.get_display_text(left_input.amount_input) == "1,000"
  assert amount_input.get_parsed(left_input.amount_input)
    == Some(non_negative_float.from_float_unsafe(1000.0))

  // Right side should be converted: 1000 * 2.0 = 2000
  let right_input = converter.get_converter_input(result, Right)
  assert amount_input.get_display_text(right_input.amount_input) == "2,000"
  assert amount_input.get_parsed(right_input.amount_input)
    == Some(non_negative_float.from_float_unsafe(2000.0))
}

pub fn with_amount_rejects_invalid_comma_placement_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Right, "")
    |> converter.with_rate(Some(positive_float.from_float_unsafe(2.0)))

  // Invalid grouping must not be silently interpreted as a different amount.
  let result = converter.with_amount(target, Left, "1,00")

  // Preserve the invalid raw input without a parsed amount.
  let left_input = converter.get_converter_input(result, Left)
  assert amount_input.get_display_text(left_input.amount_input) == "1,00"
  assert amount_input.get_parsed(left_input.amount_input) == None

  // Clear the opposite amount instead of converting invalid input.
  let right_input = converter.get_converter_input(result, Right)
  assert amount_input.get_display_text(right_input.amount_input) == ""
  assert amount_input.get_parsed(right_input.amount_input) == None
}

pub fn with_amount_rejects_malformed_numbers_on_both_sides_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Left, "100")
    |> converter.with_rate(Some(positive_float.from_float_unsafe(1.0)))

  list.each([Left, Right], fn(edited_side) {
    list.each([",123", "1,00", "1,234.5,6", "1.2.", "1..", ".."], fn(input) {
      let result = converter.with_amount(target, edited_side, input)
      let edited = converter.get_converter_input(result, edited_side)
      let opposite_side = case edited_side {
        Left -> Right
        Right -> Left
      }
      let opposite = converter.get_converter_input(result, opposite_side)

      assert amount_input.get_display_text(edited.amount_input) == input
      assert amount_input.get_parsed(edited.amount_input) == None
      assert amount_input.get_display_text(opposite.amount_input) == ""
      assert amount_input.get_parsed(opposite.amount_input) == None
      assert converter.get_last_edited(result) == edited_side
      assert converter.get_rate(result) == converter.get_rate(target)
    })
  })
}

pub fn with_amount_reparses_large_formatted_amounts_test() {
  let target =
    empty_converter()
    |> converter.with_rate(Some(positive_float.from_float_unsafe(1.0)))

  let expected = Some(non_negative_float.from_float_unsafe(1.0e21))
  let formatted = "1,000,000,000,000,000,000,000"

  list.each([Left, Right], fn(edited_side) {
    let result =
      target
      |> converter.with_amount(edited_side, "1000000000000000000000")
      |> converter.with_amount(edited_side, formatted)

    assert amount_input.get_display_text(
        converter.get_converter_input(result, Left).amount_input,
      )
      == formatted
    assert amount_input.get_display_text(
        converter.get_converter_input(result, Right).amount_input,
      )
      == formatted
    assert amount_input.get_parsed(
        converter.get_converter_input(result, Left).amount_input,
      )
      == expected
    assert amount_input.get_parsed(
        converter.get_converter_input(result, Right).amount_input,
      )
      == expected
  })
}

pub fn with_amount_handles_multiple_commas_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Right, "")
    |> converter.with_rate(Some(positive_float.from_float_unsafe(1.0)))

  // User types "1,234,567" which should parse correctly
  let result = converter.with_amount(target, Left, "1,234,567")

  // Left side should parse successfully
  let left_input = converter.get_converter_input(result, Left)
  assert amount_input.get_display_text(left_input.amount_input) == "1,234,567"
  assert amount_input.get_parsed(left_input.amount_input)
    == Some(non_negative_float.from_float_unsafe(1_234_567.0))

  // Right side should be the same with rate 1.0
  let right_input = converter.get_converter_input(result, Right)
  assert amount_input.get_display_text(right_input.amount_input) == "1,234,567"
  assert amount_input.get_parsed(right_input.amount_input)
    == Some(non_negative_float.from_float_unsafe(1_234_567.0))
}

// with_toggled_dropdown

pub fn with_toggled_dropdown_toggles_dropdown_visibility_from_false_to_true_test() {
  let result = converter.with_toggled_dropdown(empty_converter(), Left)

  assert currency_selector.is_dropdown_visible(
    converter.get_converter_input(result, Left).currency_selector,
  )

  assert currency_selector.is_dropdown_visible(
    converter.get_converter_input(result, Left).currency_selector,
  )
  assert !currency_selector.is_dropdown_visible(
    converter.get_converter_input(result, Right).currency_selector,
  )
}

pub fn with_toggled_dropdown_toggles_dropdown_visibility_from_true_to_false_test() {
  let target =
    empty_converter()
    |> converter.with_toggled_dropdown(Left)
    |> converter.with_toggled_dropdown(Right)

  let result = converter.with_toggled_dropdown(target, Left)

  assert !currency_selector.is_dropdown_visible(
    converter.get_converter_input(result, Left).currency_selector,
  )
  assert currency_selector.is_dropdown_visible(
    converter.get_converter_input(result, Right).currency_selector,
  )
}

// with_selected_currency

pub fn with_selected_currency_sets_selected_currency_test() {
  let selected_currency = Crypto(999, "name", "symbol", None)

  let result =
    converter.with_selected_currency(empty_converter(), Left, selected_currency)

  assert currency_selector.get_selected_currency(
      converter.get_converter_input(result, Left).currency_selector,
    )
    == selected_currency

  assert converter.get_converter_input(result, Right)
    == converter.get_converter_input(empty_converter(), Right)
}

// keyboard focus

pub fn update_user_pressed_key_arrow_down_moves_to_next_focused_index_test() {
  let #(target, _) =
    converter.update(empty_converter(), UserClickedCurrencySelector(Left))
  let #(target, _) =
    converter.update(target, UserPressedKeyInCurrencySelector(Left, ArrowDown))
  let #(result, effect) =
    converter.update(target, UserPressedKeyInCurrencySelector(Left, ArrowDown))

  assert currency_selector.get_focused_index(
      converter.get_converter_input(result, Left).currency_selector,
    )
    == Some(1)
  assert effect == [ScrollToFocusedOption(Left)]
}

// get_converter_input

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

pub fn update_user_focused_amount_only_updates_targeted_side_test() {
  let target =
    empty_converter()
    |> converter.with_amount(Left, "100")
    |> converter.with_rate(Some(positive_float.from_float_unsafe(2.0)))
  let #(target, _) = converter.update(target, UserClickedCurrencySelector(Left))
  let #(target, _) =
    converter.update(target, UserFilteredCurrencies(Left, "bit"))
  let #(target, _) =
    converter.update(target, UserPressedKeyInCurrencySelector(Left, ArrowDown))

  let original_left = converter.get_converter_input(target, Left)
  let original_right = converter.get_converter_input(target, Right)
  let event = InputEvent(value: "100", selection_start: 3, selection_end: 3)
  let #(result, _) = converter.update(target, UserFocusedAmount(Left, event))

  let left = converter.get_converter_input(result, Left)
  assert left.currency_selector == original_left.currency_selector
  assert amount_input.get_edit_draft(left.amount_input) == Some("100")
  assert amount_input.get_parsed(left.amount_input)
    == Some(non_negative_float.from_float_unsafe(100.0))
  assert converter.get_converter_input(result, Right) == original_right
}

// update - UserEnteredAmount

pub fn update_user_entered_amount_schedules_conversion_test() {
  let empty_input = InputEvent(value: "", selection_start: 0, selection_end: 0)
  let #(focused, _) =
    converter.update(empty_converter(), UserFocusedAmount(Left, empty_input))

  // Input updates the draft and schedules conversion without parsing yet.
  let edited_input =
    InputEvent(value: "123", selection_start: 3, selection_end: 3)
  let #(pending, schedule_effect) =
    converter.update(focused, UserEnteredAmount(Left, edited_input))
  let pending_amount = converter.get_converter_input(pending, Left).amount_input
  assert amount_input.get_edit_draft(pending_amount) == Some("123")
  assert amount_input.get_parsed(pending_amount) == None
  let assert [ScheduleAmountCommit(Left, revision)] = schedule_effect

  // The scheduled callback commits the amount using that revision.
  let #(committed, commit_effect) =
    converter.update(pending, AmountCommitDue(Left, revision))
  let committed_amount =
    converter.get_converter_input(committed, Left).amount_input

  assert amount_input.get_display_text(committed_amount) == "123"
  assert commit_effect == [AmountCommitted]
}

// update - UserClickedCurrencySelector

pub fn update_user_clicked_currency_selector_resets_filter_to_empty_test() {
  let #(target, _) =
    converter.update(
      empty_converter(),
      UserFilteredCurrencies(Left, "some_filter_text"),
    )

  let #(result_converter, _) =
    converter.update(target, UserClickedCurrencySelector(Left))

  // Filter should be reset to empty string
  assert currency_selector.get_currency_filter(
      converter.get_converter_input(result_converter, Left).currency_selector,
    )
    == ""
}

pub fn update_user_clicked_currency_selector_resets_focused_index_test() {
  let #(target, _) =
    converter.update(empty_converter(), UserClickedCurrencySelector(Left))
  let #(target, _) =
    converter.update(target, UserPressedKeyInCurrencySelector(Left, ArrowDown))
  assert currency_selector.get_focused_index(
      converter.get_converter_input(target, Left).currency_selector,
    )
    == Some(0)

  let #(result_converter, _) =
    converter.update(target, UserClickedCurrencySelector(Left))

  // Focused index should be reset to None
  assert currency_selector.get_focused_index(
      converter.get_converter_input(result_converter, Left).currency_selector,
    )
    == None
}

pub fn update_user_clicked_currency_selector_toggles_dropdown_test() {
  // Start with dropdown closed
  let target = empty_converter()

  let #(result_converter, _) =
    converter.update(target, UserClickedCurrencySelector(Left))

  // Dropdown should now be open
  assert currency_selector.is_dropdown_visible(
    converter.get_converter_input(result_converter, Left).currency_selector,
  )
}

pub fn update_user_clicked_currency_selector_returns_focus_effect_when_opening_test() {
  // Start with dropdown closed
  let #(_, effect) =
    converter.update(empty_converter(), UserClickedCurrencySelector(Left))

  assert effect == [FocusOnCurrencyFilter(Left)]
}

pub fn update_user_clicked_currency_selector_returns_no_effect_when_closing_test() {
  let target = converter.with_toggled_dropdown(empty_converter(), Left)

  let #(result_converter, effect) =
    converter.update(target, UserClickedCurrencySelector(Left))

  // Dropdown should now be closed
  assert !currency_selector.is_dropdown_visible(
    converter.get_converter_input(result_converter, Left).currency_selector,
  )

  // Should return no effects when closing dropdown
  assert effect == []
}

// update - UserFilteredCurrencies

pub fn update_user_filtered_currencies_updates_filter_text_test() {
  let target = empty_converter()

  let #(result_converter, _) =
    converter.update(target, UserFilteredCurrencies(Left, "bit"))

  // Filter text should be updated
  assert currency_selector.get_currency_filter(
      converter.get_converter_input(result_converter, Left).currency_selector,
    )
    == "bit"
}

pub fn update_user_filtered_currencies_returns_no_effect_when_currencies_match_test() {
  let target = empty_converter()

  let #(result_converter, effect) =
    converter.update(target, UserFilteredCurrencies(Left, "bit"))

  // Should have matching currencies (Bitcoin matches "bit")
  let currencies =
    currency_selector.get_currencies(
      converter.get_converter_input(result_converter, Left).currency_selector,
    )

  let currency_list = currency_collection.flatten(currencies)
  assert !list.is_empty(currency_list)

  // Should return no effects when currencies match
  assert effect == []
}

pub fn update_user_filtered_currencies_returns_request_currencies_when_no_match_test() {
  let target = empty_converter()

  let #(result_converter, effect) =
    converter.update(target, UserFilteredCurrencies(Left, "nonexistent"))

  // Should have no matching currencies
  let currencies =
    currency_selector.get_currencies(
      converter.get_converter_input(result_converter, Left).currency_selector,
    )

  let currency_list = currency_collection.flatten(currencies)
  assert list.is_empty(currency_list)

  // Should return RequestCurrencies effect with the filter text
  assert effect == [RequestCurrencies("nonexistent")]
}

pub fn update_user_filtered_currencies_excludes_selected_currency_test() {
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

  let #(result_converter, effect) =
    converter.update(target, UserFilteredCurrencies(Left, "bit"))

  // Bitcoin should be excluded even though it matches "bit" because it's selected
  let currencies =
    currency_selector.get_currencies(
      converter.get_converter_input(result_converter, Left).currency_selector,
    )

  let currency_list = currency_collection.flatten(currencies)
  assert list.is_empty(currency_list)

  // Should return RequestCurrencies because no currencies are available after excluding selected
  assert effect == [RequestCurrencies("bit")]
}

pub fn update_user_filtered_currencies_clears_focus_before_enter_test() {
  let #(opened, _) =
    converter.update(empty_converter(), UserClickedCurrencySelector(Left))
  let #(focused, effect) =
    converter.update(opened, UserPressedKeyInCurrencySelector(Left, ArrowUp))
  assert effect == [ScrollToFocusedOption(Left)]

  list.each(["bit", "nonexistent"], fn(filter_text) {
    let #(filtered, _) =
      converter.update(focused, UserFilteredCurrencies(Left, filter_text))
    let selector =
      converter.get_converter_input(filtered, Left).currency_selector
    assert currency_selector.get_focused_index(selector) == None
    assert currency_selector.is_dropdown_visible(selector)

    let #(result, effect) =
      converter.update(filtered, UserPressedKeyInCurrencySelector(Left, Enter))
    assert result == filtered
    assert effect == []
  })
}

// update - UserPressedKeyInCurrencySelector

pub fn update_user_pressed_key_arrow_down_updates_focused_index_test() {
  let #(target, _) =
    converter.update(empty_converter(), UserClickedCurrencySelector(Left))

  let #(result_converter, effect) =
    converter.update(target, UserPressedKeyInCurrencySelector(Left, ArrowDown))

  let focused_index =
    currency_selector.get_focused_index(
      converter.get_converter_input(result_converter, Left).currency_selector,
    )

  // First item should be focused
  assert focused_index == Some(0)

  assert effect == [ScrollToFocusedOption(Left)]
}

pub fn update_user_pressed_key_arrow_up_updates_focused_index_test() {
  let #(target, _) =
    converter.update(empty_converter(), UserClickedCurrencySelector(Left))
  let #(target, _) =
    converter.update(target, UserPressedKeyInCurrencySelector(Left, ArrowDown))
  let #(target, _) =
    converter.update(target, UserPressedKeyInCurrencySelector(Left, ArrowDown))
  assert currency_selector.get_focused_index(
      converter.get_converter_input(target, Left).currency_selector,
    )
    == Some(1)

  let #(result_converter, effect) =
    converter.update(target, UserPressedKeyInCurrencySelector(Left, ArrowUp))

  // Should move focus to first item
  let focused_index =
    currency_selector.get_focused_index(
      converter.get_converter_input(result_converter, Left).currency_selector,
    )

  assert focused_index == Some(0)

  assert effect == [ScrollToFocusedOption(Left)]
}

pub fn update_user_pressed_key_enter_selects_focused_currency_test() {
  let #(target, _) =
    converter.update(empty_converter(), UserClickedCurrencySelector(Left))
  let #(target, _) =
    converter.update(target, UserPressedKeyInCurrencySelector(Left, ArrowDown))
  let #(target, _) =
    converter.update(target, UserPressedKeyInCurrencySelector(Left, ArrowDown))
  assert currency_selector.get_focused_index(
      converter.get_converter_input(target, Left).currency_selector,
    )
    == Some(1)

  let #(result_converter, effect) =
    converter.update(target, UserPressedKeyInCurrencySelector(Left, Enter))

  // Should select the focused currency (Ethereum)
  assert currency_selector.get_selected_currency(
      converter.get_converter_input(result_converter, Left).currency_selector,
    ).id
    == 2

  // Should close the dropdown
  assert !currency_selector.is_dropdown_visible(
    converter.get_converter_input(result_converter, Left).currency_selector,
  )

  assert effect == [RequestRate, CurrencySelected]
}

pub fn update_user_pressed_key_enter_with_no_focus_returns_no_effect_test() {
  let original_currency = Crypto(99, "Original", "ORIG", None)
  let assert Ok(target) =
    converter.new(
      "test",
      [
        Crypto(1, "Bitcoin", "BTC", None),
        Crypto(2, "Ethereum", "ETH", None),
        original_currency,
      ],
      #(99, 2),
      "",
    )
  let #(target, _) = converter.update(target, UserClickedCurrencySelector(Left))

  let #(result_converter, effect) =
    converter.update(target, UserPressedKeyInCurrencySelector(Left, Enter))

  // Should not change selected currency
  assert currency_selector.get_selected_currency(
      converter.get_converter_input(result_converter, Left).currency_selector,
    )
    == original_currency

  // Should not change dropdown state
  assert currency_selector.is_dropdown_visible(
    converter.get_converter_input(result_converter, Left).currency_selector,
  )

  // Should return no effects when no currency is focused (nothing changed)
  assert effect == []
}

pub fn update_user_pressed_key_other_does_nothing_test() {
  let target = empty_converter()

  let #(result_converter, effect) =
    converter.update(target, UserPressedKeyInCurrencySelector(Left, Other))

  // Should not change the converter
  assert result_converter == target

  assert effect == []
}

pub fn update_user_pressed_key_navigation_with_empty_list_returns_no_effect_test() {
  let #(target, _) =
    converter.update(
      empty_converter(),
      UserFilteredCurrencies(Left, "nonexistent"),
    )

  let #(result_converter, effect) =
    converter.update(target, UserPressedKeyInCurrencySelector(Left, ArrowDown))

  // Should not set any focused index (still None)
  let focused_index =
    currency_selector.get_focused_index(
      converter.get_converter_input(result_converter, Left).currency_selector,
    )

  assert focused_index == None

  // Should return no effects when no focused index is set
  assert effect == []
}

// update - UserSelectedCurrency

pub fn update_user_selected_currency_calls_with_selected_currency_test() {
  let new_currency = Crypto(999, "Test Currency", "TEST", None)

  let #(result_converter, effect) =
    converter.update(
      empty_converter(),
      converter.UserSelectedCurrency(Left, new_currency),
    )

  // Should call with_selected_currency and update the selected currency
  assert currency_selector.get_selected_currency(
      converter.get_converter_input(result_converter, Left).currency_selector,
    )
    == new_currency

  assert effect == [RequestRate, CurrencySelected]
}

pub fn update_user_selected_currency_toggles_dropdown_test() {
  let initial_converter =
    converter.with_toggled_dropdown(empty_converter(), Left)

  let new_currency = Crypto(888, "Another Currency", "ANOT", None)

  let #(result_converter, _) =
    converter.update(
      initial_converter,
      converter.UserSelectedCurrency(Left, new_currency),
    )

  // Dropdown should be closed after selection
  assert !currency_selector.is_dropdown_visible(
    converter.get_converter_input(result_converter, Left).currency_selector,
  )

  // Right side dropdown should be unchanged
  assert !currency_selector.is_dropdown_visible(
    converter.get_converter_input(result_converter, Right).currency_selector,
  )
}

pub fn update_user_selected_currency_returns_selection_effects_test() {
  let new_currency = Crypto(777, "Rate Currency", "RATE", None)

  let #(_, effect) =
    converter.update(
      empty_converter(),
      converter.UserSelectedCurrency(Right, new_currency),
    )

  assert effect == [RequestRate, CurrencySelected]
}

// helper functions

fn empty_converter() {
  let assert Ok(target) =
    converter.new(
      "test",
      [
        Crypto(1, "Bitcoin", "BTC", Some(1)),
        Crypto(2, "Ethereum", "ETH", Some(2)),
        Crypto(3, "Litecoin", "LTC", Some(3)),
      ],
      #(3, 2),
      "",
    )
  target
}
