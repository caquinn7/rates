import gleam/bool
import gleam/list
import gleam/string
import shared/currency.{type Currency, Crypto, Fiat}
import shared/numbers/non_negative_float.{type NonNegativeFloat}

/// Formats a validated unsigned entry without rounding or removing fractional zeros.
/// Scientific notation is kept as entered, without comma grouping.
pub fn format_entered_amount(text: String) -> String {
  let text = string.replace(text, ",", "")
  let is_scientific_notation = string.contains(string.lowercase(text), "e")
  use <- bool.guard(is_scientific_notation, text)

  case string.split(text, ".") {
    ["", fraction] -> "0." <> fraction
    [integer, ""] -> add_comma_grouping(integer)
    [integer, fraction] -> add_comma_grouping(integer) <> "." <> fraction
    _ -> add_comma_grouping(text)
  }
}

/// Formats a `NonNegativeFloat` amount as a human-readable string with appropriate
/// precision and comma grouping.
///
/// Uses `determine_max_precision` to select the precision for the currency
/// and amount.
///
/// The integer portion of the result is grouped with commas (e.g., `1,234.56`).
/// Trailing zeroes in the decimal portion are removed (e.g., `1.2300` becomes `1.23`).
///
/// ### Examples
/// ```gleam
/// format_currency_amount(usd, NonNegativeFloat(1234.567)) // => "1,234.57"
/// format_currency_amount(usd, NonNegativeFloat(0.123371)) // => "0.1234"
/// format_currency_amount(usd, NonNegativeFloat(0.00000123)) // => "0.00000123"
/// ```
pub fn format_currency_amount(
  currency: Currency,
  amount: NonNegativeFloat,
) -> String {
  let precision = determine_max_precision(currency, amount)

  let fixed_amount_text = case
    non_negative_float.to_fixed_string(amount, precision)
  {
    Ok(text) -> text
    _ -> non_negative_float.to_string(amount)
  }

  case string.split(fixed_amount_text, ".") {
    [integer_part, fractional_part] -> {
      let grouped_integer_part = add_comma_grouping(integer_part)
      let trimmed_fractional_part =
        fractional_part
        |> string.to_graphemes
        |> list.reverse
        |> list.drop_while(fn(digit) { digit == "0" })
        |> list.reverse
        |> string.join("")

      case trimmed_fractional_part {
        "" -> grouped_integer_part
        _ -> grouped_integer_part <> "." <> trimmed_fractional_part
      }
    }
    _ -> fixed_amount_text
  }
}

/// Adds comma grouping to an integer string.
/// E.g., "1234567" becomes "1,234,567"
fn add_comma_grouping(int_string: String) -> String {
  int_string
  |> string.to_graphemes
  |> list.reverse
  |> list.sized_chunk(3)
  |> list.map(fn(chunk) {
    chunk
    |> list.reverse
    |> string.join("")
  })
  |> list.reverse
  |> string.join(",")
}

/// Determines the maximum number of decimal places (precision) to use
/// when formatting a given currency amount for display.
///
/// Precision is selected based on both the currency type and the
/// conceptual magnitude of the amount.
///
/// ### Fiat currencies
/// - `0` decimal places if the amount is effectively zero
/// - `2` decimal places for amounts of at least `1.0`
/// - `4` decimal places for amounts of at least `0.01` but less than `1.0`
/// - `8` decimal places for sub-cent values (< 0.01 but non-zero),
///   to avoid rounding small but meaningful amounts down to zero
///
/// ### Cryptocurrencies
/// - `0` decimal places if the amount is effectively zero
/// - `4` decimal places if the amount is at least `1.0`
/// - `6` decimal places if the amount is at least `0.01` but less than `1.0`
/// - `8` decimal places for smaller amounts
///
/// To avoid display flicker caused by floating-point representation error,
/// the function applies a small tolerance when comparing against thresholds,
/// so values extremely close to a boundary are treated as belonging to the
/// expected tier.
pub fn determine_max_precision(
  currency: Currency,
  amount: NonNegativeFloat,
) -> Int {
  // comparison tolerance
  let epsilon = 1.0e-12

  case currency {
    Crypto(..) ->
      non_negative_float.with_value(amount, fn(a) {
        case a {
          _ if a <=. epsilon -> 0
          _ if a +. epsilon >=. 1.0 -> 4
          _ if a +. epsilon >=. 0.01 -> 6
          _ -> 8
        }
      })
    Fiat(..) ->
      non_negative_float.with_value(amount, fn(a) {
        case a {
          _ if a <=. epsilon -> 0
          // sub-cent fiat needs more precision
          _ if a +. epsilon <. 0.01 -> 8
          _ if a +. epsilon <. 1.0 -> 4
          _ -> 2
        }
      })
  }
}
