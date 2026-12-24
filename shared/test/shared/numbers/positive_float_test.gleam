import gleam/dynamic/decode
@target(erlang)
import gleam/float
@target(erlang)
import gleam/int
import gleam/json
import gleam/list
import gleam/string
import qcheck.{type Generator}
import shared/numbers/positive_float.{type PositiveFloat}
import shared/support/rate_fixture

const max_float = 1.7976931348623157e308

// new

pub fn new_returns_error_if_less_than_zero_test() {
  assert positive_float.new(-1.0) == Error(Nil)
}

pub fn new_returns_error_if_equal_to_negative_zero_test() {
  assert positive_float.new(-0.0) == Error(Nil)
}

pub fn new_returns_error_if_equal_to_zero_test() {
  assert positive_float.new(0.0) == Error(Nil)
}

@target(javascript)
pub fn new_returns_error_if_not_a_finite_number_test() {
  let infinity = max_float *. 2.0
  let nan = infinity /. infinity

  assert positive_float.new(infinity) == Error(Nil)
  assert positive_float.new(nan) == Error(Nil)
}

pub fn new_returns_ok_if_greater_than_zero_test() {
  let assert Ok(_) = positive_float.new(0.01)
}

// with_value

pub fn with_value_applies_function_to_inner_value_test() {
  let p = rate_fixture.rate(1.0)
  assert positive_float.with_value(p, fn(f) { f *. 2.0 }) == 2.0
}

// divide

pub fn divide_by_one_returns_self_test() {
  use value <- qcheck.given(qcheck.bounded_float(0.1, max_float))
  let n = rate_fixture.rate(value)
  let one = positive_float.one
  assert positive_float.divide(n, one) == Ok(n)
}

pub fn divide_test() {
  use a <- qcheck.given(division_safe_generator())
  use b <- qcheck.given(division_safe_generator())

  let assert Ok(result) = positive_float.divide(a, b)

  let a = positive_float.unwrap(a)
  let b = positive_float.unwrap(b)

  assert positive_float.unwrap(result) == a /. b
}

pub fn divide_returns_error_on_overflow_test() {
  // Tests that division correctly returns Error(Nil) when the result would overflow.
  // Dividing 1.0e308 (near max float) by 1.0e-308 would yield ~1.0e616,
  // which exceeds the maximum representable float value (~1.79e308).
  // Both FFI implementations should detect this overflow condition and return Error(Nil)
  // instead of allowing an invalid result.
  let very_large = rate_fixture.rate(1.0e308)
  let very_small = rate_fixture.rate(1.0e-308)

  assert positive_float.divide(very_large, very_small) == Error(Nil)
}

pub fn divide_returns_error_on_underflow_to_zero_test() {
  let small = rate_fixture.rate(1.0e-300)
  let large = rate_fixture.rate(1.0e300)
  assert positive_float.divide(small, large) == Error(Nil)
}

pub fn divide_preserves_positive_subnormal_results_test() {
  let a = 1.0e-300
  let b = 1.0e10
  let expected = a /. b
  assert expected >. 0.0

  let assert Ok(value) =
    positive_float.divide(rate_fixture.rate(a), rate_fixture.rate(b))

  assert positive_float.unwrap(value) == expected
}

// is_less_than

pub fn is_less_than_returns_true_when_first_value_is_less_than_second_test() {
  let a = rate_fixture.rate(0.01)
  let b = rate_fixture.rate(0.02)

  assert positive_float.is_less_than(a, b)
}

pub fn is_less_than_returns_false_when_first_value_is_equal_to_second_test() {
  let a = rate_fixture.rate(0.01)
  assert !positive_float.is_less_than(a, a)
}

pub fn is_less_than_returns_false_when_first_value_is_less_than_second_test() {
  let a = rate_fixture.rate(0.01)
  let b = rate_fixture.rate(0.02)

  assert !positive_float.is_less_than(b, a)
}

// decoder

pub fn decoder_decodes_from_float_test() {
  let assert Ok(result) = json.parse("1.23", positive_float.decoder())
  assert positive_float.unwrap(result) == 1.23
}

pub fn decoder_decodes_from_int_test() {
  let assert Ok(result) = json.parse("1", positive_float.decoder())
  assert positive_float.unwrap(result) == 1.0
}

pub fn decoder_returns_error_for_oversized_integers_test() {
  let oversized = "1" <> string.repeat("0", 309)
  let assert Error(_) = json.parse(oversized, positive_float.decoder())
  let assert Error(_) = json.parse("-" <> oversized, positive_float.decoder())
}

pub fn decoder_decodes_large_in_range_integer_test() {
  let large = "1" <> string.repeat("0", 308)
  let assert Ok(value) = json.parse(large, positive_float.decoder())
  assert positive_float.unwrap(value) == 1.0e308
}

@target(erlang)
pub fn decoder_preserves_native_integer_rounding_near_max_test() {
  let integer = float.truncate(max_float) + 1
  let assert Ok(value) =
    json.parse(int.to_string(integer), positive_float.decoder())

  assert positive_float.unwrap(value) == max_float
}

pub fn decoder_map_receives_valid_placeholder_on_invalid_input_test() {
  let decoder =
    decode.map(positive_float.decoder(), fn(value) {
      let assert Ok(_) = positive_float.new(positive_float.unwrap(value))
      value
    })

  ["0", "0.0", "-1", "-1.0", "\"bad\"", "null"]
  |> list.each(fn(input) {
    let assert Error(_) = json.parse(input, decoder)
  })
}

pub fn decoder_then_receives_valid_placeholder_on_invalid_input_test() {
  let decoder =
    decode.then(positive_float.decoder(), fn(value) {
      let assert Ok(_) = positive_float.new(positive_float.unwrap(value))
      decode.success(value)
    })

  ["0", "0.0", "-1", "-1.0", "\"bad\"", "null"]
  |> list.each(fn(input) {
    let assert Error(_) = json.parse(input, decoder)
  })
}

pub fn decoder_returns_error_when_value_is_invalid_test() {
  let assert Error(_) = json.parse("", positive_float.decoder())
  let assert Error(_) = json.parse("1.", positive_float.decoder())
  let assert Error(_) = json.parse(".1", positive_float.decoder())
  let assert Error(_) = json.parse(".", positive_float.decoder())
  let assert Error(_) = json.parse("a", positive_float.decoder())
  let assert Error(_) = json.parse("0.0", positive_float.decoder())
  let assert Error(_) = json.parse("-1.0", positive_float.decoder())
}

fn division_safe_generator() -> Generator(PositiveFloat) {
  // Keep values moderate - even 1e100 / 0.1 = 1e101 is well within bounds
  0.1
  |> qcheck.bounded_float(1.0e100)
  |> qcheck.map(rate_fixture.rate)
}
