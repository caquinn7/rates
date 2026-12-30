import client/currency/collection.{type CurrencyCollection} as currency_collection
import client/currency/filtering as currency_filtering
import client/ui/button_dropdown.{
  type NavKey, ArrowDown, ArrowUp, Button, ButtonDropdown, Dropdown,
  DropdownOption, Enter, Escape, Flat, Grouped, Other,
}
import client/ui/currency_icon
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import lustre/element.{type Element}
import lustre/element/html
import shared/currency.{type Currency}

/// State of a currency selector, including the current selection, dropdown
/// options, filter text and keyboard focus. The options exclude the selected
/// currency's ID, and any focused index refers to an available option.
pub opaque type CurrencySelector {
  CurrencySelector(
    /// The DOM ID of the selector element.
    id: String,
    /// Whether the dropdown is visible.
    show_dropdown: Bool,
    /// The current filter text. An empty string requests the default options.
    currency_filter: String,
    /// The grouped and sorted currencies available in the dropdown.
    currencies: CurrencyCollection,
    /// The currency currently selected and displayed on the button.
    selected_currency: Currency,
    /// The zero-based index of the focused option in the flattened collection,
    /// if any.
    focused_index: Option(Int),
  )
}

/// Creates a closed selector with the specified selected currency, an empty
/// filter, default currency options excluding the selected ID, and no focus.
pub fn new(
  id: String,
  selected_currency: Currency,
  master_currency_list: List(Currency),
) -> CurrencySelector {
  CurrencySelector(
    id:,
    show_dropdown: False,
    currency_filter: "",
    currencies: currency_collection.from_list([]),
    selected_currency:,
    focused_index: None,
  )
  |> with_filtered_currencies(master_currency_list, "")
}

/// Toggles the visibility of the dropdown.
pub fn with_toggled_dropdown(selector: CurrencySelector) -> CurrencySelector {
  CurrencySelector(..selector, show_dropdown: !selector.show_dropdown)
}

/// Replaces the selected currency, refreshes the options using the current
/// filter, and clears keyboard focus.
pub fn with_selected_currency(
  selector: CurrencySelector,
  currency: Currency,
  master_currency_list: List(Currency),
) -> CurrencySelector {
  CurrencySelector(..selector, selected_currency: currency)
  |> with_filtered_currencies(master_currency_list, selector.currency_filter)
  |> with_cleared_focus
}

/// Clears keyboard focus from the dropdown options.
pub fn with_cleared_focus(selector: CurrencySelector) -> CurrencySelector {
  with_focused_index(selector, None)
}

/// Sets the focused option by its zero-based index or clears focus with `None`.
/// The index refers to the flattened currency collection.
fn with_focused_index(
  selector: CurrencySelector,
  focused_index: Option(Int),
) -> CurrencySelector {
  CurrencySelector(..selector, focused_index:)
}

/// Rebuilds the dropdown options from the master currency list, excluding the
/// selected currency by ID. Uses the default currency picker for an empty
/// filter and case-insensitive currency matching for non-empty text.
///
/// Stores the filter text and groups and sorts the resulting currencies.
/// Clears focus when the filter text or the resulting options change.
pub fn with_filtered_currencies(
  selector: CurrencySelector,
  master_currency_list: List(Currency),
  filter_text: String,
) -> CurrencySelector {
  let currencies =
    master_currency_list
    |> list.filter(fn(currency) { currency.id != selector.selected_currency.id })
    |> fn(currencies) {
      case filter_text {
        "" -> currency_filtering.get_default_currencies(currencies)
        _ ->
          list.filter(currencies, currency_filtering.currency_matches_filter(
            _,
            filter_text,
          ))
      }
    }
    |> currency_collection.from_list

  let filter_changed = filter_text != selector.currency_filter
  let options_changed = currencies != selector.currencies
  let focused_index = case filter_changed || options_changed {
    True -> None
    False -> selector.focused_index
  }

  CurrencySelector(
    ..selector,
    currency_filter: filter_text,
    currencies:,
    focused_index:,
  )
}

/// Returns the DOM ID of the selector element.
pub fn get_id(selector: CurrencySelector) -> String {
  selector.id
}

/// Returns whether the dropdown is visible.
pub fn is_dropdown_visible(selector: CurrencySelector) -> Bool {
  selector.show_dropdown
}

/// Returns the current currency filter text.
pub fn get_currency_filter(selector: CurrencySelector) -> String {
  selector.currency_filter
}

/// Returns the grouped and sorted options available in the dropdown.
pub fn get_currencies(selector: CurrencySelector) -> CurrencyCollection {
  selector.currencies
}

/// Returns the currency currently selected and displayed on the button.
pub fn get_selected_currency(selector: CurrencySelector) -> Currency {
  selector.selected_currency
}

/// Returns the zero-based index of the focused option, if any.
pub fn get_focused_index(selector: CurrencySelector) -> Option(Int) {
  selector.focused_index
}

/// Returns whether the dropdown contains any options, including default options
/// when the filter is empty.
pub fn has_matches(selector: CurrencySelector) -> Bool {
  !list.is_empty(currency_collection.flatten(selector.currencies))
}

/// Moves keyboard focus through the dropdown's options. Arrow keys wrap at
/// either end and select the first or last option when no option is focused.
/// Clears focus when there are no options.
pub fn move_focus(selector: CurrencySelector, key: NavKey) -> CurrencySelector {
  with_focused_index(
    selector,
    button_dropdown.calculate_next_focused_index(
      selector.focused_index,
      key,
      currency_collection.length(selector.currencies),
    ),
  )
}

/// Returns the focused currency, or `Error(Nil)` if no option is focused or
/// the focused index cannot be resolved.
pub fn focused_currency(selector: CurrencySelector) -> Result(Currency, Nil) {
  case selector.focused_index {
    Some(index) -> currency_collection.at_index(selector.currencies, index)
    None -> Error(Nil)
  }
}

/// Renders the selected currency button and its dropdown, using flat options
/// for an empty filter and grouped options otherwise. Connects the supplied
/// callbacks to keyboard events and currency selections.
pub fn view(
  selector: CurrencySelector,
  on_btn_click: msg,
  on_filter: fn(String) -> msg,
  on_keydown: fn(NavKey) -> msg,
  on_select: fn(Currency) -> msg,
) -> Element(msg) {
  let dropdown_options =
    selector.currencies
    |> currency_collection.index_map(
      currency_collection.currency_type_to_string,
      fn(currency, index) {
        DropdownOption(
          key: int.to_string(currency.id),
          display: html.div([], [
            currency_icon.view(currency),
            html.span([], [html.text(currency.symbol <> " - " <> currency.name)]),
          ]),
          is_focused: Some(index) == selector.focused_index,
          on_click: on_select(currency),
        )
      },
    )

  let dropdown_mode = case selector.currency_filter {
    "" -> Flat
    _ -> Grouped
  }

  let on_keydown = fn(key) {
    on_keydown(case key {
      "ArrowUp" -> ArrowUp
      "ArrowDown" -> ArrowDown
      "Enter" -> Enter
      "Escape" -> Escape
      _ -> Other
    })
  }

  ButtonDropdown(
    id: selector.id,
    button: Button(
      element.fragment([
        currency_icon.view(selector.selected_currency),
        html.span([], [html.text(selector.selected_currency.symbol)]),
      ]),
      on_btn_click,
    ),
    dropdown: Dropdown(
      filter: selector.currency_filter,
      options: dropdown_options,
      mode: dropdown_mode,
      on_filter:,
      on_keydown:,
    ),
    show_dropdown: selector.show_dropdown,
  )
  |> button_dropdown.view
}
