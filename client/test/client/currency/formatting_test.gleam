import client/currency/formatting
import client/support/amount_fixture
import gleam/list
import gleam/option.{Some}
import shared/currency.{Crypto, Fiat}

const fiat = Fiat(2781, "United States Dollar", "USD", "$")

const crypto = Crypto(1, "Bitcoin", "BTC", Some(1))

pub fn format_entered_amount_preserves_decimal_digits_test() {
  let cases = [
    #("1.23456789", "1.23456789"),
    #("1234.567890", "1,234.567890"),
    #("1.2300", "1.2300"),
    #("0.", "0"),
    #(".5000", "0.5000"),
    #("0.00000000000000000001", "0.00000000000000000001"),
    #("0.123456789123456789", "0.123456789123456789"),
    #("9007199254740993", "9,007,199,254,740,993"),
    #("1,234,567.8900", "1,234,567.8900"),
  ]

  list.each(cases, fn(test_case) {
    let #(entered, expected) = test_case
    assert formatting.format_entered_amount(entered) == expected
  })
}

pub fn format_entered_amount_preserves_scientific_notation_test() {
  ["1.2300e10", "1.0e-310", "1234.500E+10"]
  |> list.each(fn(text) {
    assert formatting.format_entered_amount(text) == text
  })
}

// format_currency_amount - trailing zero removal logic

/// Checks that a whole amount has no decimal point.
pub fn format_currency_amount_integer_value_test() {
  let p = amount_fixture.amount(100.0)
  assert formatting.format_currency_amount(crypto, p) == "100"
}

/// Checks that formatting leaves no trailing zero after the last digit.
pub fn format_currency_amount_single_trailing_zero_test() {
  let p = amount_fixture.amount(1.23)
  assert formatting.format_currency_amount(crypto, p) == "1.23"
}

/// Checks that formatting omits trailing fractional zeros.
pub fn format_currency_amount_multiple_trailing_zeros_test() {
  let p = amount_fixture.amount(1.23)
  assert formatting.format_currency_amount(crypto, p) == "1.23"
}

/// Checks that an all-zero fractional part is omitted along with the decimal point.
pub fn format_currency_amount_all_zeros_after_decimal_test() {
  let p = amount_fixture.amount(42.0)
  assert formatting.format_currency_amount(crypto, p) == "42"
}

/// Checks that significant fractional digits are preserved.
pub fn format_currency_amount_no_trailing_zeros_test() {
  let p = amount_fixture.amount(1.2345)
  assert formatting.format_currency_amount(crypto, p) == "1.2345"
}

/// Checks that mid-range amounts omit trailing fractional zeros.
pub fn format_currency_amount_trailing_zeros_mid_precision_test() {
  let p = amount_fixture.amount(0.1234)
  assert formatting.format_currency_amount(crypto, p) == "0.1234"
}

/// Checks that small amounts retain leading fractional zeros without padding.
pub fn format_currency_amount_very_small_with_trailing_zeros_test() {
  let p = amount_fixture.amount(0.000012)
  assert formatting.format_currency_amount(crypto, p) == "0.000012"
}

// format_currency_amount - Comma grouping logic

/// Checks that amounts below 1,000 need no separator.
pub fn format_currency_amount_no_comma_needed_test() {
  let p = amount_fixture.amount(999.99)
  assert formatting.format_currency_amount(crypto, p) == "999.99"
}

/// Checks that thousands are separated by a comma.
pub fn format_currency_amount_thousands_test() {
  let p = amount_fixture.amount(1234.567)
  assert formatting.format_currency_amount(crypto, p) == "1,234.567"
}

/// Checks that millions are grouped in sets of three digits.
pub fn format_currency_amount_millions_test() {
  let p = amount_fixture.amount(1_234_567.89)
  assert formatting.format_currency_amount(crypto, p) == "1,234,567.89"
}

/// Checks comma grouping for amounts in the billions.
pub fn format_currency_amount_billions_test() {
  let p = amount_fixture.amount(1_234_567_890.12)
  assert formatting.format_currency_amount(crypto, p) == "1,234,567,890.12"
}

pub fn format_currency_amount_large_value_keeps_fixed_notation_test() {
  let amount = amount_fixture.amount(1.0e21)
  assert formatting.format_currency_amount(crypto, amount)
    == "1,000,000,000,000,000,000,000"
  assert formatting.format_currency_amount(fiat, amount)
    == "1,000,000,000,000,000,000,000"
}

/// Checks that comma grouping starts at exactly 1,000.
pub fn format_currency_amount_exactly_thousand_test() {
  let p = amount_fixture.amount(1000.0)
  assert formatting.format_currency_amount(crypto, p) == "1,000"
}

/// Checks that a grouped whole amount has no fractional part.
pub fn format_currency_amount_comma_with_trailing_zeros_test() {
  let p = amount_fixture.amount(10_000.0)
  assert formatting.format_currency_amount(crypto, p) == "10,000"
}

/// Checks that comma grouping preserves the fractional part.
pub fn format_currency_amount_comma_with_small_decimal_test() {
  let p = amount_fixture.amount(1234.5)
  assert formatting.format_currency_amount(crypto, p) == "1,234.5"
}

// determine_max_precision - fiat

/// Checks that zero fiat amounts use no decimal places.
pub fn determine_max_precision_fiat_amount_zero_test() {
  let p = amount_fixture.amount(0.0)
  assert formatting.determine_max_precision(fiat, p) == 0
}

/// Checks that fiat amounts below 0.01 allow eight decimal places.
pub fn determine_max_precision_fiat_amount_below_point_zero_one_test() {
  let p = amount_fixture.amount(0.0099)
  assert formatting.determine_max_precision(fiat, p) == 8
}

pub fn determine_max_precision_fiat_very_small_amount_test() {
  let p = amount_fixture.amount(0.00000001)
  assert formatting.determine_max_precision(fiat, p) == 8
}

/// Checks that fiat precision changes to four decimal places at 0.01.
pub fn determine_max_precision_fiat_amount_exactly_point_zero_one_test() {
  let p = amount_fixture.amount(0.01)
  assert formatting.determine_max_precision(fiat, p) == 4
}

pub fn format_fiat_amounts_below_one_test() {
  assert formatting.format_currency_amount(
      fiat,
      amount_fixture.amount(0.123371),
    )
    == "0.1234"
  assert formatting.format_currency_amount(fiat, amount_fixture.amount(0.11559))
    == "0.1156"
  assert formatting.format_currency_amount(
      fiat,
      amount_fixture.amount(0.00987654),
    )
    == "0.00987654"
}

/// Checks that fiat amounts of one or more allow two decimal places.
pub fn determine_max_precision_fiat_normal_amount_test() {
  let p = amount_fixture.amount(1.0)
  assert formatting.determine_max_precision(fiat, p) == 2
}

pub fn determine_max_precision_fiat_large_amount_test() {
  let p = amount_fixture.amount(100.5)
  assert formatting.determine_max_precision(fiat, p) == 2
}

// determine_max_precision - crypto

/// Checks that zero crypto amounts use no decimal places.
pub fn determine_max_precision_crypto_amount_zero_test() {
  let p = amount_fixture.amount(0.0)
  assert formatting.determine_max_precision(crypto, p) == 0
}

/// Checks that crypto precision changes to four decimal places at one.
pub fn determine_max_precision_crypto_amount_exactly_one_test() {
  let p = amount_fixture.amount(1.0)
  assert formatting.determine_max_precision(crypto, p) == 4
}

pub fn determine_max_precision_crypto_amount_above_one_test() {
  let p = amount_fixture.amount(1.1)
  assert formatting.determine_max_precision(crypto, p) == 4
}

pub fn determine_max_precision_crypto_large_amount_test() {
  let p = amount_fixture.amount(1_000_000.0)
  assert formatting.determine_max_precision(crypto, p) == 4
}

/// Checks that crypto precision changes to six decimal places at 0.01.
pub fn determine_max_precision_crypto_amount_equal_point_zero_one_test() {
  let p = amount_fixture.amount(0.01)
  assert formatting.determine_max_precision(crypto, p) == 6
}

pub fn determine_max_precision_crypto_amount_mid_range_test() {
  let p = amount_fixture.amount(0.5)
  assert formatting.determine_max_precision(crypto, p) == 6
}

pub fn determine_max_precision_crypto_amount_below_one_but_above_point_zero_one_test() {
  let p = amount_fixture.amount(0.9999)
  assert formatting.determine_max_precision(crypto, p) == 6
}

/// Checks that crypto amounts below 0.01 allow eight decimal places.
pub fn determine_max_precision_crypto_amount_below_point_zero_one_test() {
  let p = amount_fixture.amount(0.0099)
  assert formatting.determine_max_precision(crypto, p) == 8
}

pub fn determine_max_precision_crypto_very_small_amount_test() {
  let p = amount_fixture.amount(0.00000001)
  assert formatting.determine_max_precision(crypto, p) == 8
}

// epsilon

pub fn determine_max_precision_epsilon_near_point_zero_one_test() {
  let p = amount_fixture.amount(0.01 -. 5.0e-13)
  assert formatting.determine_max_precision(fiat, p) == 4
  assert formatting.determine_max_precision(crypto, p) == 6
}

pub fn determine_max_precision_epsilon_near_one_test() {
  let p = amount_fixture.amount(1.0 -. 5.0e-13)
  assert formatting.determine_max_precision(fiat, p) == 2
  assert formatting.determine_max_precision(crypto, p) == 4
}
