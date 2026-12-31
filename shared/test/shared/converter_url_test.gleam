import gleam/list
import gleam/string
import shared/converter_state.{ConverterState}
import shared/converter_url.{
  InvalidAmount, InvalidCurrencyId, InvalidVersion, UnexpectedInput,
  VersionMissing,
}

// encode_converter_state

pub fn encode_converter_state_omits_amount_when_amount_is_one_test() {
  assert converter_url.encode_converter_state(ConverterState(1, 2, 1.0))
    == "1-2"
}

pub fn encode_converter_state_omits_amount_when_amount_is_less_than_zero_test() {
  assert converter_url.encode_converter_state(ConverterState(1, 2, -1.0))
    == "1-2"
}

pub fn encode_converter_state_with_amount_test() {
  assert converter_url.encode_converter_state(ConverterState(1, 2, 1.5))
    == "1-2_1.5"
}

pub fn encode_converter_state_outputs_integer_string_when_amount_precision_is_zero_test() {
  assert converter_url.encode_converter_state(ConverterState(1, 2, 2.0))
    == "1-2_2"
}

// encode

pub fn encode_empty_state_test() {
  assert converter_url.encode([]) == "v2_"
}

pub fn encode_state_with_one_converter_test() {
  assert converter_url.encode([ConverterState(1, 2781, 0.5)]) == "v2_1-2781_0.5"
}

pub fn encode_state_with_multiple_converters_test() {
  assert converter_url.encode([
      ConverterState(1, 2781, 0.5),
      ConverterState(2, 2781, 1.5),
    ])
    == "v2_1-2781_0.5*2-2781_1.5"
}

// decode_converter_state

pub fn decode_converter_state_returns_error_when_currency_id_is_not_an_int_test() {
  assert converter_url.decode_converter_state("x-1") == Error(InvalidCurrencyId)
  assert converter_url.decode_converter_state("1-x") == Error(InvalidCurrencyId)
}

pub fn decode_converter_state_returns_error_when_amount_is_not_a_number_test() {
  assert converter_url.decode_converter_state("1-2_x") == Error(InvalidAmount)
}

pub fn decode_converter_state_returns_error_when_not_two_or_three_parts_test() {
  assert converter_url.decode_converter_state("-") == Error(UnexpectedInput)
  assert converter_url.decode_converter_state("--") == Error(UnexpectedInput)
  assert converter_url.decode_converter_state("-1") == Error(UnexpectedInput)
  assert converter_url.decode_converter_state("1") == Error(UnexpectedInput)
  assert converter_url.decode_converter_state("1-") == Error(UnexpectedInput)
  assert converter_url.decode_converter_state("1-_2") == Error(UnexpectedInput)
  assert converter_url.decode_converter_state("1--2") == Error(UnexpectedInput)
  assert converter_url.decode_converter_state("1-2_3-4") == Error(InvalidAmount)
}

pub fn decode_converter_state_returns_ok_when_three_valid_parts_found_test() {
  assert converter_url.decode_converter_state("1-2_3.0")
    == Ok(ConverterState(1, 2, 3.0))
}

pub fn decode_converter_state_returns_amount_of_one_when_amount_not_found_test() {
  assert converter_url.decode_converter_state("1-2")
    == Ok(ConverterState(1, 2, 1.0))

  assert converter_url.decode_converter_state("1-2_") == Error(InvalidAmount)
}

pub fn decode_converter_state_preserves_negative_exponents_test() {
  list.each(
    ["1-2781_1.0e-8", "1-2781_1.0E-8", "1-2781_0.00000001"],
    fn(encoded) {
      assert converter_url.decode_converter_state(encoded)
        == Ok(ConverterState(1, 2781, 0.00000001))
    },
  )
}

pub fn decode_converter_state_accepts_positive_exponents_test() {
  assert converter_url.decode_converter_state("1-2781_1.0e+8")
    == Ok(ConverterState(1, 2781, 100_000_000.0))
}

pub fn decode_converter_state_rejects_invalid_amounts_test() {
  list.each(
    [
      "1-2781_0,5",
      "1-2781_" <> string.repeat("9", 309),
      "1-2781_-3",
      "1-2781_3-",
      "1-2781_1.0e--8",
      "1-2781_1.0e-8-2",
    ],
    fn(encoded) {
      assert converter_url.decode_converter_state(encoded)
        == Error(InvalidAmount)
    },
  )
}

pub fn decode_converter_state_rejects_invalid_exponents_test() {
  list.each(
    ["1-2781_1.0e", "1-2781_1.0e-", "1-2781_1.0e+", "1-2781_1.0e-x"],
    fn(encoded) {
      assert converter_url.decode_converter_state(encoded)
        == Error(InvalidAmount)
    },
  )
}

pub fn converter_state_round_trips_small_and_existing_amounts_test() {
  list.each([0.0, 1.0, 42.0, 1.5, 1.0e-10, 1.0e-8, 1.0e-7, 1.0e-6], fn(amount) {
    let state = ConverterState(1, 2781, amount)
    assert state
      |> converter_url.encode_converter_state
      |> converter_url.decode_converter_state
      == Ok(state)
  })
}

pub fn converter_state_round_trips_large_finite_amounts_test() {
  list.each([1.0e20, 1.0e21, 1.0e308, 1.7976931348623157e308], fn(amount) {
    let state = ConverterState(1, 2781, amount)
    assert state
      |> converter_url.encode_converter_state
      |> converter_url.decode_converter_state
      == Ok(state)
  })
}

// decode

pub fn decode_returns_error_when_version_missing_test() {
  assert converter_url.decode("") == Error(VersionMissing)
  assert converter_url.decode(":") == Error(VersionMissing)
  assert converter_url.decode("1-2781-1") == Error(VersionMissing)
  assert converter_url.decode(":1-2781-1") == Error(VersionMissing)
}

pub fn decode_returns_error_when_version_invalid_test() {
  assert converter_url.decode("x:1-2781-1") == Error(InvalidVersion("x"))
}

pub fn decode_empty_state_test() {
  assert converter_url.decode("v1:") == Ok([])
}

pub fn decode_state_with_one_converter_test() {
  assert converter_url.decode("v1:1-2781-0.5")
    == Ok([ConverterState(1, 2781, 0.5)])
}

pub fn decode_state_with_multiple_converters_test() {
  assert converter_url.decode("v1:1-2781-0.5;2-2781-1")
    == Ok([ConverterState(1, 2781, 0.5), ConverterState(2, 2781, 1.0)])
}

pub fn decode_state_with_empty_amount_test() {
  assert converter_url.decode("v1:1-2781-;2-2781")
    == Ok([ConverterState(1, 2781, 1.0), ConverterState(2, 2781, 1.0)])
}

pub fn client_state_round_trips_multiple_small_amounts_test() {
  let state = [
    ConverterState(1, 2781, 1.0e-10),
    ConverterState(1027, 2781, 1.0e-8),
    ConverterState(1, 1027, 1.0e-7),
    ConverterState(2781, 1, 1.0e-6),
  ]

  assert state
    |> converter_url.encode
    |> converter_url.decode
    == Ok(state)
}

pub fn decode_v2_test() {
  assert converter_url.decode("v2_") == Ok([])
  assert converter_url.decode("v2_1-2781_0.5*2-2781")
    == Ok([
      ConverterState(1, 2781, 0.5),
      ConverterState(2, 2781, 1.0),
    ])
  assert converter_url.decode("v3_1-2781") == Error(InvalidVersion("v3"))
  assert converter_url.decode("v2_1-2781*2-2781_-1") == Error(InvalidAmount)
  assert converter_url.decode("v2_1-2781*") == Error(UnexpectedInput)
}

pub fn decode_legacy_amounts_test() {
  assert converter_url.decode("v1:1-2781-1.0e-8")
    == Ok([ConverterState(1, 2781, 0.00000001)])

  list.each(
    ["-3", "3-", "1.0e--8", "1.0e-8-2", "0,5", string.repeat("9", 309)],
    fn(amount) {
      assert converter_url.decode("v1:1-2781-" <> amount)
        == Error(InvalidAmount)
    },
  )

  assert converter_url.decode("v1:-1-2781") == Error(UnexpectedInput)
  assert converter_url.decode("v1:1--2781") == Error(UnexpectedInput)
}
