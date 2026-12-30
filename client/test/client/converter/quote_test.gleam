//// Tests quote age relative to the provider timestamp and how very small
//// rates are displayed when their reciprocal cannot be represented.

import client/converter/quote
import client/support/rate_fixture
import gleam/option.{None}
import gleam/string
import lustre/element
import shared/currency.{Crypto, Fiat}

pub fn quote_age_uses_provider_time_test() {
  assert quote.age(0, 1000) == "just now"
  assert quote.age(1999, 1000) == "just now"
  assert quote.age(60_000, 1000) == "59s ago"
  assert quote.age(61_000, 1000) == "1m ago"
  assert quote.age(3_601_000, 1000) == "1h ago"
  assert quote.age(86_401_000, 1000) == "1d ago"
}

pub fn tiny_quotes_do_not_round_to_zero_or_invert_to_infinity_test() {
  let quote =
    quote.view(
      quote.initial,
      rate_fixture.rate(1.0e-310),
      Crypto(1, "Bitcoin", "BTC", None),
      Fiat(2781, "US Dollar", "USD", "$"),
      0,
      Nil,
    )
    |> element.to_string

  assert string.contains(quote, "e-310 USD")
  assert string.contains(quote, "disabled")
}
