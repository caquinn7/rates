//// Tests crypto icon lookup by currency ID, the fallback for unknown IDs,
//// and the use of currency signs for fiat.

import client/ui/currency_icon
import gleam/option.{None, Some}
import gleam/string
import lustre/element
import shared/currency.{Crypto, Fiat}

pub fn icons_distinguish_ids_and_fiat_signs_test() {
  assert currency_icon.asset(1) == Some("BTC")
  assert currency_icon.asset(328) == Some("XMR")
  let unknown =
    Crypto(999_999, "Other", "BTC", None)
    |> currency_icon.view
    |> element.to_string
  assert !string.contains(unknown, "BTC.svg")
  let fiat =
    Fiat(1, "Dollar", "USD", "US$") |> currency_icon.view |> element.to_string
  assert string.contains(fiat, "data-fiat=\"USD\"")
  assert string.contains(fiat, "data-sign=\"US$\"")
  assert !string.contains(fiat, "BTC.svg")
}
