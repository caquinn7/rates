import client/browser/history
import client/browser/window
import client/converter.{type Converter}
import client/converter/side.{Left, Right}
import gleam/list
import gleam/option.{type Option, None, Some}
import shared/converter_state.{ConverterState}
import shared/converter_url.{type ClientState, ClientState}
import shared/numbers/non_negative_float

/// Converts the displayed converters to the state stored in the URL.
/// An unparseable left amount defaults to 1.0.
pub fn from_converters(converters: List(Converter)) -> ClientState {
  let converter_states =
    converters
    |> list.map(fn(converter) {
      let amount =
        converter
        |> converter.get_parsed_amount(Left)
        |> option.map(non_negative_float.unwrap)
        |> option.unwrap(1.0)

      ConverterState(
        converter.get_selected_currency_id(converter, Left),
        converter.get_selected_currency_id(converter, Right),
        amount,
      )
    })

  ClientState(converters: converter_states)
}

/// Replaces the URL state unless a parsed right-side amount is waiting for
/// its calculated left-side amount. In that case, keeps the last saved URL.
pub fn save(converters: List(Converter)) -> Nil {
  case can_save(converters) {
    True -> history.replace_url(url(converters))
    False -> Nil
  }
}

/// Resolves pending edits on a copy of the converters for sharing.
/// Returns `None` if the resulting amounts cannot be saved to the URL.
pub fn shareable_snapshot(
  converters: List(Converter),
) -> Option(List(Converter)) {
  let snapshot = list.map(converters, converter.finish_amount_edits)
  case can_save(snapshot) {
    True -> Some(snapshot)
    False -> None
  }
}

/// Returns whether the current converters can be saved to the URL.
/// Returns `False` if any converter was last edited on the right and has
/// a parsed right amount but no calculated left amount to store.
pub fn can_save(converters: List(Converter)) -> Bool {
  !list.any(converters, fn(converter) {
    converter.get_last_edited(converter) == Right
    && option.is_some(converter.get_parsed_amount(converter, Right))
    && option.is_none(converter.get_parsed_amount(converter, Left))
  })
}

/// Returns the current URL with the converters encoded in the `state` query
/// parameter. Preserves other query parameters and the fragment without
/// changing the browser's location or history.
pub fn url(converters: List(Converter)) -> String {
  let encoded_state =
    converters
    |> from_converters
    |> converter_url.encode

  window.get_url_with_updated_query_param("state", encoded_state)
}
