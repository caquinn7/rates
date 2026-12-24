@target(erlang)
import gleam/float
import gleam/int
import gleam/list
import gleam/string
import qcheck
import shared/numbers/non_negative_float.{
  type NonNegativeFloat, InvalidPrecision,
}
import shared/numbers/positive_float
import shared/support/rate_fixture

const max_float = 1.7976931348623157e308

// new

pub fn new_returns_error_if_less_than_zero_test() {
  assert non_negative_float.new(-1.0) == Error(Nil)
}

pub fn new_normalizes_negative_zero_test() {
  let assert Ok(zero) = non_negative_float.new(-0.0)
  let assert Ok(positive_zero) = non_negative_float.new(0.0)

  assert zero == positive_zero
  // Check the sign bit too, since JavaScript equality treats both zeros alike.
  assert <<non_negative_float.unwrap(zero):float>> == <<0.0:float>>
}

@target(javascript)
pub fn new_returns_error_if_not_a_finite_number_test() {
  let infinity = max_float *. 2.0
  let nan = infinity /. infinity

  list.each([infinity, nan], fn(value) {
    assert non_negative_float.new(value) == Error(Nil)
  })
}

pub fn new_returns_ok_if_greater_than_or_equal_to_zero_test() {
  list.each([0.0, 0.1, 1.0, 1000.0], fn(value) {
    let assert Ok(_) = non_negative_float.new(value)
  })
}

// parse

pub fn parse_accepts_basic_numbers_test() {
  list.each(
    [#("123", 123.0), #("123.45", 123.45), #("0", 0.0), #("0.0", 0.0)],
    fn(test_case) {
      let #(text, expected) = test_case
      let assert Ok(value) = non_negative_float.parse(text)
      assert non_negative_float.unwrap(value) == expected
    },
  )
}

pub fn parse_rejects_grouped_numbers_and_partial_decimals_test() {
  list.each(
    [".5", "123.", "0.", "1,000", "1,234.56", "+1,234.56", "-0,000"],
    fn(text) {
      assert non_negative_float.parse(text) == Error(Nil)
    },
  )
}

pub fn parse_accepts_scientific_notation_test() {
  list.each(
    [
      #("1.0e10", 10_000_000_000.0),
      #("1.0e-3", 0.001),
      #("1.0E+3", 1000.0),
    ],
    fn(pair) {
      let #(text, expected) = pair
      let assert Ok(value) = non_negative_float.parse(text)
      assert non_negative_float.unwrap(value) == expected
    },
  )
}

pub fn parse_rejects_invalid_input_test() {
  list.each(
    ["abc", "", " ", "12.3.4", "1,2,3", ".", ",", "1,", ",,1", "1e10"],
    fn(text) {
      let assert Error(_) = non_negative_float.parse(text)
    },
  )
}

pub fn parse_rejects_negative_numbers_test() {
  list.each(["-1", "-0.01", "-1.0e3"], fn(text) {
    let assert Error(_) = non_negative_float.parse(text)
  })
}

pub fn parse_rejects_non_finite_numbers_test() {
  list.each(["NaN", "Infinity", "-Infinity", "1.0e309"], fn(text) {
    assert non_negative_float.parse(text) == Error(Nil)
  })
}

pub fn parse_accepts_signed_numeric_text_test() {
  [
    #("+1", 1.0),
    #("+123456", 123_456.0),
    #("+1234.56", 1234.56),
    #("+1.0e3", 1000.0),
    #("-0", 0.0),
    #("-0.0", 0.0),
  ]
  |> list.each(fn(pair) {
    let #(input, expected) = pair
    let assert Ok(value) = non_negative_float.parse(input)
    let actual = non_negative_float.unwrap(value)
    assert actual == expected
  })
}

pub fn parse_normalizes_negative_zero_test() {
  let assert Ok(positive_zero) = non_negative_float.new(0.0)
  list.each(["-0", "-0.0", "-0.0e3"], fn(text) {
    let assert Ok(zero) = non_negative_float.parse(text)
    assert zero == positive_zero
    assert <<non_negative_float.unwrap(zero):float>> == <<0.0:float>>
  })
}

pub fn parse_returns_error_for_oversized_integers_test() {
  let oversized = "1" <> string.repeat("0", 309)
  list.each([oversized, "-" <> oversized], fn(text) {
    assert non_negative_float.parse(text) == Error(Nil)
  })
}

pub fn parse_accepts_large_in_range_integer_test() {
  let large = "1" <> string.repeat("0", 308)
  let assert Ok(value) = non_negative_float.parse(large)
  assert non_negative_float.unwrap(value) == 1.0e308
}

@target(erlang)
pub fn parse_preserves_native_integer_rounding_near_max_test() {
  let input = int.to_string(float.truncate(max_float) + 1)
  let assert Ok(value) = non_negative_float.parse(input)
  assert non_negative_float.unwrap(value) == max_float
}

// with_value

pub fn with_value_applies_function_to_inner_value_test() {
  let n = checked_amount(1.0)
  assert non_negative_float.with_value(n, fn(f) { f *. 2.0 }) == 2.0
}

// multiply_by_positive

pub fn multiply_by_one_returns_self_test() {
  use value <- qcheck.given(qcheck.bounded_float(0.0, max_float))
  let amount = checked_amount(value)
  let one = positive_float.one
  assert non_negative_float.multiply_by_positive(amount, one) == Ok(amount)
}

pub fn multiply_zero_by_positive_returns_zero_test() {
  use value <- qcheck.given(qcheck.bounded_float(0.1, max_float))
  let zero = checked_amount(0.0)
  let factor = rate_fixture.rate(value)
  assert non_negative_float.multiply_by_positive(zero, factor) == Ok(zero)
}

pub fn multiply_by_positive_test() {
  // Bound by the square root of the maximum float to avoid overflow.
  let generator = qcheck.bounded_float(0.1, 1.0e154)
  use a <- qcheck.given(generator)
  use b <- qcheck.given(generator)

  let assert Ok(result) =
    non_negative_float.multiply_by_positive(
      checked_amount(a),
      rate_fixture.rate(b),
    )
  assert non_negative_float.unwrap(result) == a *. b
}

pub fn multiply_by_positive_returns_error_on_overflow_test() {
  let amount = checked_amount(max_float)
  let factor = rate_fixture.rate(2.0)
  assert non_negative_float.multiply_by_positive(amount, factor) == Error(Nil)
}

pub fn multiply_by_positive_allows_underflow_to_zero_test() {
  let amount = checked_amount(1.0e-300)
  let factor = rate_fixture.rate(1.0e-300)
  assert non_negative_float.multiply_by_positive(amount, factor)
    == Ok(checked_amount(0.0))
}

pub fn multiply_by_positive_preserves_subnormal_results_test() {
  let a = 1.0e-300
  let b = 1.0e-10
  let expected = a *. b
  assert expected >. 0.0

  let assert Ok(result) =
    non_negative_float.multiply_by_positive(
      checked_amount(a),
      rate_fixture.rate(b),
    )
  assert non_negative_float.unwrap(result) == expected
}

// divide_by_positive

pub fn divide_by_positive_returns_error_on_overflow_test() {
  let large = checked_amount(1.0e308)
  let small = rate_fixture.rate(1.0e-308)
  assert non_negative_float.divide_by_positive(large, small) == Error(Nil)
}

pub fn divide_by_positive_allows_underflow_to_zero_test() {
  let small = checked_amount(1.0e-300)
  let large = rate_fixture.rate(1.0e300)
  assert non_negative_float.divide_by_positive(small, large)
    == Ok(checked_amount(0.0))
}

pub fn divide_zero_by_positive_returns_zero_test() {
  use value <- qcheck.given(qcheck.bounded_float(0.1, max_float))
  let zero = checked_amount(0.0)
  let divisor = rate_fixture.rate(value)
  assert non_negative_float.divide_by_positive(zero, divisor) == Ok(zero)
}

pub fn divide_by_one_returns_self_test() {
  use value <- qcheck.given(qcheck.bounded_float(0.0, max_float))
  let amount = checked_amount(value)
  let one = positive_float.one
  assert non_negative_float.divide_by_positive(amount, one) == Ok(amount)
}

pub fn divide_by_positive_test() {
  let generator = qcheck.bounded_float(0.1, 1.0e100)
  use a <- qcheck.given(generator)
  use b <- qcheck.given(generator)

  let assert Ok(result) =
    non_negative_float.divide_by_positive(
      checked_amount(a),
      rate_fixture.rate(b),
    )
  assert non_negative_float.unwrap(result) == a /. b
}

// to_fixed_string

pub fn to_fixed_string_formats_correctly_test() {
  let value = checked_amount(1234.5678)
  list.each(
    [#(2, "1234.57"), #(3, "1234.568"), #(6, "1234.567800")],
    fn(test_case) {
      let #(precision, expected) = test_case
      assert non_negative_float.to_fixed_string(value, precision)
        == Ok(expected)
    },
  )
}

pub fn to_fixed_string_precision_zero_test() {
  list.each([#(1234.5678, "1235"), #(0.0, "0")], fn(test_case) {
    let #(amount, expected) = test_case
    let value = checked_amount(amount)
    assert non_negative_float.to_fixed_string(value, 0) == Ok(expected)
  })
}

pub fn to_fixed_string_invalid_precision_test() {
  let value = checked_amount(123.45)
  list.each([-1, 101], fn(precision) {
    let assert Error(InvalidPrecision) =
      non_negative_float.to_fixed_string(value, precision)
  })
}

pub fn to_fixed_string_handles_large_values_at_all_supported_precisions_test() {
  // These fixtures contain the exact integer represented by each binary float.
  [
    #(9.999999999999999e20, "999999999999999868928"),
    #(1.0e21, "1000000000000000000000"),
    #(1.0000000000000001e21, "1000000000000000131072"),
    #(
      1.0e200,
      "99999999999999996973312221251036165947450327545502362648241750950346848435554075534196338404706251868027512415973882408182135734368278484639385041047239877871023591066789981811181813306167128854888448",
    ),
    #(
      1.7976931348623157e308,
      "179769313486231570814527423731704356798070567525844996598917476803157260780028538760589558632766878171540458953514382464234321326889464182768467546703537516986049910576551282076245490090389328944075868508455133942304583236903222948165808559332123348274797826204144723168738177180919299881250404026184124858368",
    ),
  ]
  |> list.each(fn(pair) {
    let #(raw, whole) = pair
    let value = checked_amount(raw)

    int.range(0, 101, Nil, fn(_, precision) {
      let expected = case precision {
        0 -> whole
        _ -> whole <> "." <> string.repeat("0", precision)
      }
      assert non_negative_float.to_fixed_string(value, precision)
        == Ok(expected)
    })
  })
}

pub fn to_fixed_string_formats_zero_and_tiny_values_at_max_precision_test() {
  let expected = "0." <> string.repeat("0", 100)
  list.each([0.0, 1.0e-310], fn(amount) {
    let value = checked_amount(amount)
    assert non_negative_float.to_fixed_string(value, 100) == Ok(expected)
  })
}

fn checked_amount(value: Float) -> NonNegativeFloat {
  let assert Ok(amount) = non_negative_float.new(value)
  amount
}
