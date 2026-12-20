import client/currency/collection.{type CurrencyCollection} as currency_collection
import client/ui/button_dropdown.{
  type NavKey, ArrowDown, ArrowUp, Button, ButtonDropdown, Dropdown,
  DropdownOption, Enter, Flat, Grouped, Other,
}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import lustre/element.{type Element}
import lustre/element/html
import shared/currency.{type Currency, Crypto}

/// State of a currency selector, including the current selection, dropdown
/// options, filter text and keyboard focus.
pub type CurrencySelector {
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

/// Creates a closed selector with an empty filter, no options or keyboard
/// focus, and a placeholder currency with ID `0` until a currency is selected.
pub fn new(id: String) -> CurrencySelector {
  CurrencySelector(
    id:,
    show_dropdown: False,
    currency_filter: "",
    currencies: currency_collection.from_list([]),
    selected_currency: Crypto(0, "", "", None),
    focused_index: None,
  )
}

/// Toggles the visibility of the dropdown.
pub fn with_toggled_dropdown(selector: CurrencySelector) -> CurrencySelector {
  CurrencySelector(..selector, show_dropdown: !selector.show_dropdown)
}

/// Replaces the selected currency, whose symbol is displayed on the button.
pub fn with_selected_currency(
  selector: CurrencySelector,
  currency: Currency,
) -> CurrencySelector {
  CurrencySelector(..selector, selected_currency: currency)
}

/// Sets the focused option by its zero-based index or clears focus with `None`.
/// The index refers to the flattened currency collection.
pub fn with_focused_index(
  selector: CurrencySelector,
  focused_index: Option(Int),
) -> CurrencySelector {
  CurrencySelector(..selector, focused_index:)
}

/// Rebuilds the dropdown options from the master currency list, excluding the
/// selected currency. Uses the default currency picker for an empty filter
/// and the supplied matcher for non-empty text.
///
/// Stores the filter text and groups and sorts the resulting currencies.
/// Preserves the current focused index.
pub fn with_filtered_currencies(
  selector: CurrencySelector,
  master_currency_list: List(Currency),
  filter_text: String,
  currency_matcher: fn(Currency, String) -> Bool,
  default_currency_picker: fn(List(Currency)) -> List(Currency),
) -> CurrencySelector {
  let currencies =
    master_currency_list
    |> list.filter(fn(currency) { currency != selector.selected_currency })
    |> fn(currencies) {
      case filter_text {
        "" -> default_currency_picker(currencies)
        _ -> list.filter(currencies, currency_matcher(_, filter_text))
      }
    }
    |> currency_collection.from_list

  CurrencySelector(..selector, currency_filter: filter_text, currencies:)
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

/// Returns the focused currency, or `None` if no option is focused.
/// Asserts that a present focused index resolves to a currency in the collection.
pub fn focused_currency(selector: CurrencySelector) -> Option(Currency) {
  selector.focused_index
  |> option.map(fn(index) {
    let assert Ok(currency) =
      currency_collection.at_index(selector.currencies, index)
    currency
  })
}

/// Renders the selected currency button and its dropdown, using flat options
/// for an empty filter and grouped options otherwise. Connects the supplied
/// callbacks and translates keyboard events and option IDs into typed values.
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
          value: int.to_string(currency.id),
          display: html.text(currency.symbol <> " - " <> currency.name),
          is_focused: Some(index) == selector.focused_index,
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
      _ -> Other
    })
  }

  let on_currency_selected = fn(currency_id_str) {
    let assert Ok(currency_id) = int.parse(currency_id_str)
    let assert Ok(currency) =
      currency_collection.find_by_id(selector.currencies, currency_id)
    on_select(currency)
  }

  ButtonDropdown(
    id: selector.id,
    button: Button(selector.selected_currency.symbol, on_btn_click),
    dropdown: Dropdown(
      filter: selector.currency_filter,
      options: dropdown_options,
      mode: dropdown_mode,
      on_filter:,
      on_keydown:,
      on_option_click: on_currency_selected,
    ),
    show_dropdown: selector.show_dropdown,
  )
  |> button_dropdown.view
}
