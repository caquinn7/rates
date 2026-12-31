import gleam/bool
import gleam/float
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import shared/converter_state.{type ConverterState, ConverterState}
import shared/numbers/non_negative_float

/// Encodes the ordered converters for the URL's `state` parameter.
/// For example, `v2_1-2781_0.5*2-2781` stores two converters.
/// Duplicate pairs are preserved. An empty list encodes as `v2_`.
pub fn encode(converters: List(ConverterState)) -> String {
  let entries = list.map(converters, encode_converter_state)
  "v2_" <> string.join(entries, "*")
}

/// Encodes a converter as `from-to` or `from-to_amount`.
///
/// Omits amounts of `1.0` and negative amounts; omitted amounts decode as `1.0`.
/// Whole-number amounts below `1.0e21` use integer notation; others use
/// `float.to_string`.
pub fn encode_converter_state(converter_state: ConverterState) -> String {
  let ConverterState(from:, to:, amount:) = converter_state

  let amount_str = case amount {
    1.0 -> ""
    x if x <. 0.0 -> ""
    // JavaScript's integer string representation uses exponential notation
    // without a decimal point at this magnitude, which float.parse rejects.
    x if x >=. 1.0e21 -> float.to_string(x)
    x -> {
      let truncated = float.truncate(x)
      case x == int.to_float(truncated) {
        True -> int.to_string(truncated)
        False -> float.to_string(x)
      }
    }
  }

  let converter_str = int.to_string(from) <> "-" <> int.to_string(to)
  case amount_str {
    "" -> converter_str
    _ -> converter_str <> "_" <> amount_str
  }
}

/// Failures when decoding the compact URL representation of client state.
pub type DecodeError {
  /// The version prefix or its separator is missing.
  VersionMissing

  /// The version prefix is unsupported. Carries the unrecognized prefix.
  InvalidVersion(String)

  /// A source or target currency ID cannot be parsed as an integer.
  InvalidCurrencyId

  /// An explicit amount is not a finite, non-negative number.
  InvalidAmount

  /// A converter entry is missing a currency ID or has malformed separators.
  UnexpectedInput
}

/// Decodes current links and legacy `v1:from-to-amount;...` links.
/// Any invalid entry causes the entire list to fail decoding.
pub fn decode(encoded: String) -> Result(List(ConverterState), DecodeError) {
  case encoded {
    "v2_" | "v1:" -> Ok([])

    "v2_" <> entries ->
      entries
      |> string.split("*")
      |> list.try_map(decode_converter_state)

    "v1:" <> entries ->
      entries
      |> string.split(";")
      |> list.try_map(decode_entry(_, "-"))

    _ ->
      case string.split_once(string.replace(encoded, ":", "_"), "_") {
        Error(_) | Ok(#("", _)) -> Error(VersionMissing)
        Ok(#(version, _)) -> Error(InvalidVersion(version))
      }
  }
}

/// Decodes a v2 entry. An omitted amount defaults to one.
pub fn decode_converter_state(
  encoded: String,
) -> Result(ConverterState, DecodeError) {
  decode_entry(encoded, "_")
}

/// Split only the first two separators to preserve signed exponents.
fn decode_entry(
  encoded: String,
  amount_separator: String,
) -> Result(ConverterState, DecodeError) {
  use #(from, rest) <- result.try(
    encoded
    |> string.split_once("-")
    |> result.replace_error(UnexpectedInput),
  )
  let #(to, amount) = case string.split_once(rest, amount_separator) {
    Error(_) -> #(rest, Ok(1.0))
    // Only v1 allows an empty amount after an explicit separator.
    Ok(#(to, "")) if amount_separator == "-" -> #(to, Ok(1.0))
    Ok(#(to, value)) -> #(
      to,
      value
        |> non_negative_float.parse
        |> result.map(non_negative_float.unwrap),
    )
  }
  use <- bool.guard(
    from == "" || to == "" || string.starts_with(to, "-"),
    Error(UnexpectedInput),
  )
  use from <- result.try(parse_currency_id(from))
  use to <- result.try(parse_currency_id(to))
  use amount <- result.try(result.replace_error(amount, InvalidAmount))
  Ok(ConverterState(from, to, amount))
}

fn parse_currency_id(str: String) -> Result(Int, DecodeError) {
  str
  |> int.parse
  |> result.replace_error(InvalidCurrencyId)
}
