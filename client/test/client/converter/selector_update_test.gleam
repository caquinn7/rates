//// Tests how converter updates handle catalog changes and currency dropdown
//// interactions and which effects they produce.

import client/converter.{
  CurrencySelected, FocusOnCurrencyFilter, RequestCurrencies, RequestRate,
  ScrollToFocusedOption, UserClickedCurrencySelector, UserFilteredCurrencies,
  UserPressedKeyInCurrencySelector,
}
import client/converter/currency_selector
import client/converter/side.{Left, Right}
import client/currency/collection as currency_collection
import client/support/converter_fixture.{empty_converter}
import client/ui/button_dropdown.{ArrowDown, ArrowUp, Enter, Other}
import gleam/list
import gleam/option.{None, Some}
import shared/currency.{Crypto}
import shared/numbers/positive_float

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
