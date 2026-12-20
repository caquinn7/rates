import client/converter/currency_selector
import client/currency/collection as currency_collection
import client/currency/filtering as currency_filtering
import gleam/list
import gleam/option.{None, Some}
import shared/currency.{Crypto}

pub fn with_filtered_currencies_uses_defaults_when_filter_empty_test() {
  let master_currency_list = [
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Crypto(2, "Ethereum", "ETH", Some(2)),
    Crypto(3, "Tether", "USDT", Some(3)),
    Crypto(4, "BNB", "BNB", Some(4)),
    Crypto(5, "Solana", "SOL", Some(5)),
    Crypto(6, "USD Coin", "USDC", Some(6)),
  ]

  // Dummy default picker that returns a predictable set
  let dummy_default_picker = fn(_all_currencies) {
    [
      Crypto(1, "Bitcoin", "BTC", Some(1)),
      Crypto(3, "Tether", "USDT", Some(3)),
    ]
  }

  let dummy_matcher = fn(_, _) {
    panic as "should not be called with empty filter"
  }

  let result =
    currency_selector.with_filtered_currencies(
      currency_selector.new(""),
      master_currency_list,
      "",
      dummy_matcher,
      dummy_default_picker,
    )

  let currency_list = currency_collection.flatten(result.currencies)

  assert list.length(currency_list) == 2
  // Bitcoin
  assert list.any(currency_list, fn(c) { c.id == 1 })
  // Tether
  assert list.any(currency_list, fn(c) { c.id == 3 })

  assert result.currency_filter == ""
}

pub fn with_filtered_currencies_filters_by_text_when_provided_test() {
  let master_currency_list = [
    Crypto(1, "Bitcoin", "BTC", None),
    Crypto(2, "Ethereum", "ETH", None),
    Crypto(3, "Litecoin", "LTC", None),
    Crypto(4, "Ripple", "XRP", None),
  ]

  // Dummy matcher that only matches Bitcoin and Litecoin for our test filter
  let dummy_matcher = fn(currency: currency.Currency, filter: String) {
    case filter {
      "test_filter" -> currency.id == 1 || currency.id == 3
      _ -> False
    }
  }

  let dummy_default_picker = fn(_) {
    panic as "should not be called with non-empty filter"
  }

  // Set selected currency to Bitcoin (which would match our filter)
  let target =
    currency_selector.new("")
    |> currency_selector.with_selected_currency(Crypto(
      1,
      "Bitcoin",
      "BTC",
      None,
    ))

  let result =
    currency_selector.with_filtered_currencies(
      target,
      master_currency_list,
      "test_filter",
      dummy_matcher,
      dummy_default_picker,
    )

  let currency_list = currency_collection.flatten(result.currencies)

  // Only Litecoin matches the filter and is available for selection.
  assert list.length(currency_list) == 1
  assert list.any(currency_list, fn(c) { c.id == 3 })
  assert !list.any(currency_list, fn(c) { c.id == 1 })
  assert !list.any(currency_list, fn(c) { c.id == 2 })
  assert !list.any(currency_list, fn(c) { c.id == 4 })

  assert result.currency_filter == "test_filter"
}

pub fn with_filtered_currencies_excludes_selected_currency_test() {
  let master_currency_list = [
    Crypto(1, "Bitcoin", "BTC", None),
    Crypto(2, "Ethereum", "ETH", None),
    Crypto(3, "Litecoin", "LTC", None),
  ]

  let target =
    currency_selector.new("")
    |> currency_selector.with_selected_currency(Crypto(
      1,
      "Bitcoin",
      "BTC",
      None,
    ))

  let result =
    currency_selector.with_filtered_currencies(
      target,
      master_currency_list,
      "coin",
      currency_filtering.currency_matches_filter,
      currency_filtering.get_default_currencies,
    )

  let currency_list = currency_collection.flatten(result.currencies)

  // Only Litecoin matches and is available (Bitcoin is selected).
  assert list.length(currency_list) == 1
  assert list.any(currency_list, fn(c) { c.id == 3 })
  assert !list.any(currency_list, fn(c) { c.id == 1 })
}
