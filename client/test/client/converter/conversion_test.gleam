//// Tests how amounts and rates produce conversions and rate-change indicators.

import client/converter
import client/converter/amount_input.{Decreased, Increased, NoChange}
import client/converter/currency_selector
import client/converter/side.{Left, Right}
import client/currency/formatting as currency_formatting
import client/support/converter_fixture.{empty_converter}
import gleam/list
import gleam/option.{None, Some}
import shared/numbers/non_negative_float
import shared/numbers/positive_float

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
