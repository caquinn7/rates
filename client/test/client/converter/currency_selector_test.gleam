import client/converter/currency_selector.{type CurrencySelector}
import client/currency/collection as currency_collection
import client/ui/button_dropdown.{ArrowDown, ArrowUp}
import gleam/option.{None, Some}
import shared/currency.{type Currency, Crypto, Fiat}

pub fn with_filtered_currencies_uses_defaults_when_filter_empty_test() {
  let bitcoin = Crypto(1, "Bitcoin", "BTC", Some(1))
  let ethereum = Crypto(2, "Ethereum", "ETH", Some(2))
  let tether = Crypto(3, "Tether", "USDT", Some(3))
  let bnb = Crypto(4, "BNB", "BNB", Some(4))
  let solana = Crypto(5, "Solana", "SOL", Some(5))
  let usd_coin = Crypto(6, "USD Coin", "USDC", Some(6))
  let ripple = Crypto(7, "Ripple", "XRP", Some(7))
  let usd = Fiat(2781, "United States Dollar", "USD", "$")
  let eur = Fiat(2790, "Euro", "EUR", "€")
  let master_currency_list = [
    ripple, usd_coin, solana, bnb, tether, ethereum, bitcoin, usd, eur,
  ]
  let expected = [ethereum, tether, bnb, solana, usd_coin, usd]

  let initial = currency_selector.new("selector", bitcoin, master_currency_list)

  assert currency_selector.get_id(initial) == "selector"
  assert currency_selector.get_selected_currency(initial) == bitcoin
  assert !currency_selector.is_dropdown_visible(initial)
  assert currency_selector.get_currency_filter(initial) == ""
  assert currency_selector.get_focused_index(initial) == None
  assert currency_selector.focused_currency(initial) == Error(Nil)
  assert options(initial) == expected

  let result =
    initial
    |> currency_selector.with_filtered_currencies(master_currency_list, "ETH")
    |> currency_selector.with_filtered_currencies(master_currency_list, "")

  assert options(result) == expected
  assert currency_selector.get_currency_filter(result) == ""
}

pub fn with_filtered_currencies_filters_by_text_when_provided_test() {
  let bitcoin = Crypto(1, "Bitcoin", "BTC", None)
  let ethereum = Crypto(2, "Ethereum", "ETH", None)
  let litecoin = Crypto(3, "Litecoin", "LTC", None)
  let ripple = Crypto(4, "Ripple", "XRP", None)
  let master_currency_list = [bitcoin, ethereum, litecoin, ripple]

  let target = currency_selector.new("", bitcoin, master_currency_list)
  let result =
    currency_selector.with_filtered_currencies(
      target,
      master_currency_list,
      "CoIn",
    )

  assert options(result) == [litecoin]
  assert currency_selector.get_currency_filter(result) == "CoIn"
  assert currency_selector.has_matches(result)

  let result =
    currency_selector.with_filtered_currencies(
      result,
      master_currency_list,
      "ltc",
    )
  assert options(result) == [litecoin]
}

pub fn with_filtered_currencies_excludes_selected_currency_test() {
  let bitcoin = Crypto(1, "Bitcoin", "BTC", None)
  let updated_bitcoin = Crypto(1, "Bitcoin", "BTC", Some(1))
  let ethereum = Crypto(2, "Ethereum", "ETH", None)
  let litecoin = Crypto(3, "Litecoin", "LTC", None)
  let master_currency_list = [updated_bitcoin, ethereum, litecoin]

  let result =
    currency_selector.new("", bitcoin, master_currency_list)
    |> currency_selector.with_filtered_currencies(master_currency_list, "coin")

  // The selected currency is excluded even when its metadata differs.
  assert options(result) == [litecoin]
  assert currency_selector.get_selected_currency(result) == bitcoin
}

pub fn with_selected_currency_refilters_and_clears_focus_test() {
  let bitcoin = Crypto(1, "Bitcoin", "BTC", Some(1))
  let litecoin = Crypto(2, "Litecoin", "LTC", Some(2))
  let bitcoin_cash = Crypto(3, "Bitcoin Cash", "BCH", Some(3))
  let ethereum = Crypto(4, "Ethereum", "ETH", Some(4))
  let master_currency_list = [bitcoin, litecoin, bitcoin_cash, ethereum]

  let selector =
    currency_selector.new("", bitcoin, master_currency_list)
    |> currency_selector.with_filtered_currencies(master_currency_list, "coin")
    |> currency_selector.move_focus(ArrowDown)

  assert options(selector) == [litecoin, bitcoin_cash]
  assert currency_selector.focused_currency(selector) == Ok(litecoin)

  let same_selection =
    currency_selector.with_selected_currency(
      selector,
      bitcoin,
      master_currency_list,
    )
  assert options(same_selection) == options(selector)
  assert currency_selector.get_focused_index(same_selection) == None

  let selected =
    currency_selector.with_selected_currency(
      selector,
      litecoin,
      master_currency_list,
    )

  assert currency_selector.get_selected_currency(selected) == litecoin
  assert currency_selector.get_currency_filter(selected) == "coin"
  assert options(selected) == [bitcoin, bitcoin_cash]
  assert currency_selector.get_focused_index(selected) == None
  assert currency_selector.focused_currency(selected) == Error(Nil)
}

pub fn with_filtered_currencies_clears_focus_when_filter_text_changes_test() {
  let bitcoin = Crypto(1, "Bitcoin", "BTC", None)
  let litecoin = Crypto(2, "Litecoin", "LTC", None)
  let master_currency_list = [bitcoin, litecoin]

  let selector =
    currency_selector.new("", bitcoin, master_currency_list)
    |> currency_selector.with_filtered_currencies(master_currency_list, "coin")
    |> currency_selector.move_focus(ArrowDown)
  assert currency_selector.focused_currency(selector) == Ok(litecoin)

  let result =
    currency_selector.with_filtered_currencies(
      selector,
      master_currency_list,
      "COIN",
    )
  assert options(result) == options(selector)
  assert currency_selector.get_focused_index(result) == None
  assert currency_selector.focused_currency(result) == Error(Nil)
}

pub fn with_filtered_currencies_clears_focus_when_options_change_test() {
  let bitcoin = Crypto(1, "Bitcoin", "BTC", Some(1))
  let ethereum = Crypto(2, "Ethereum", "ETH", Some(2))
  let litecoin = Crypto(3, "Litecoin", "LTC", Some(3))
  let master_currency_list = [bitcoin, ethereum, litecoin]

  let selector =
    currency_selector.new("", bitcoin, master_currency_list)
    |> currency_selector.move_focus(ArrowUp)
  assert currency_selector.get_focused_index(selector) == Some(1)
  assert currency_selector.focused_currency(selector) == Ok(litecoin)

  // Shrinking the options invalidates the old index.
  let smaller =
    currency_selector.with_filtered_currencies(selector, [ethereum], "")
  assert currency_selector.get_selected_currency(smaller) == bitcoin
  assert options(smaller) == [ethereum]
  assert currency_selector.get_focused_index(smaller) == None
  assert currency_selector.focused_currency(smaller) == Error(Nil)

  // Reordering the options also invalidates the previous focus.
  let reranked_litecoin = Crypto(3, "Litecoin", "LTC", Some(1))
  let reordered =
    currency_selector.with_filtered_currencies(
      selector,
      [bitcoin, ethereum, reranked_litecoin],
      "",
    )
  assert options(reordered) == [reranked_litecoin, ethereum]
  assert currency_selector.get_focused_index(reordered) == None
  assert currency_selector.focused_currency(reordered) == Error(Nil)
}

pub fn with_filtered_currencies_preserves_focus_when_options_are_unchanged_test() {
  let bitcoin = Crypto(1, "Bitcoin", "BTC", Some(1))
  let ethereum = Crypto(2, "Ethereum", "ETH", Some(2))
  let litecoin = Crypto(3, "Litecoin", "LTC", Some(3))
  let selector =
    currency_selector.new("", bitcoin, [bitcoin, ethereum, litecoin])
    |> currency_selector.move_focus(ArrowUp)

  let result =
    currency_selector.with_filtered_currencies(
      selector,
      [litecoin, bitcoin, ethereum],
      "",
    )
  assert result == selector
  assert currency_selector.get_focused_index(result) == Some(1)
  assert currency_selector.focused_currency(result) == Ok(litecoin)
}

pub fn move_focus_wraps_and_can_be_cleared_test() {
  let bitcoin = Crypto(1, "Bitcoin", "BTC", Some(1))
  let ethereum = Crypto(2, "Ethereum", "ETH", Some(2))
  let litecoin = Crypto(3, "Litecoin", "LTC", Some(3))
  let selector =
    currency_selector.new("", bitcoin, [bitcoin, ethereum, litecoin])

  let first = currency_selector.move_focus(selector, ArrowDown)
  assert currency_selector.focused_currency(first) == Ok(ethereum)
  let last = currency_selector.move_focus(first, ArrowUp)
  assert currency_selector.get_focused_index(last) == Some(1)
  assert currency_selector.focused_currency(last) == Ok(litecoin)
  let wrapped = currency_selector.move_focus(last, ArrowDown)
  assert wrapped == first

  let cleared = currency_selector.with_cleared_focus(wrapped)
  assert cleared == selector
  assert currency_selector.focused_currency(cleared) == Error(Nil)
}

pub fn move_focus_with_no_options_returns_no_focus_test() {
  let bitcoin = Crypto(1, "Bitcoin", "BTC", None)
  let selector = currency_selector.new("", bitcoin, [bitcoin])

  assert !currency_selector.has_matches(selector)
  assert currency_selector.move_focus(selector, ArrowDown) == selector
  assert currency_selector.move_focus(selector, ArrowUp) == selector
  assert currency_selector.get_focused_index(selector) == None
  assert currency_selector.focused_currency(selector) == Error(Nil)
}

fn options(selector: CurrencySelector) -> List(Currency) {
  currency_collection.flatten(currency_selector.get_currencies(selector))
}
