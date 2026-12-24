import client/browser/document
import client/browser/element as browser_element
import gleam/dynamic/decode.{type Decoder}
import gleam/int
import gleam/option.{type Option, None, Some}
import lustre/attribute
import lustre/effect.{type Effect}
import lustre/element.{type Element}
import lustre/element/html
import lustre/event

/// Configuration for a content-sized native input.
pub type AutoResizeInput(msg) {
  AutoResizeInput(
    /// Unique DOM identifier.
    id: String,
    /// Controlled input value.
    value: String,
    /// Minimum width in pixels.
    min_width: Int,
    /// Whether editing is disabled.
    disabled: Bool,
    /// CSS variable for the rate-change animation, if present.
    border_color: Option(String),
    /// Selection to restore after rendering, if requested.
    selection: Option(Selection),
    /// Handler for focus events.
    on_focus: fn(InputEvent) -> msg,
    /// Handler for input events.
    on_change: fn(InputEvent) -> msg,
    /// Handler for blur events.
    on_blur: fn(InputEvent) -> msg,
  )
}

/// A snapshot of the native input when it receives a focus, input, or blur
/// event. Selection offsets count UTF-16 code units from the start of the
/// value. Equal offsets indicate a caret position.
pub type InputEvent {
  InputEvent(
    /// The input's text at the time of the event.
    value: String,
    /// The start offset of the selection.
    selection_start: Int,
    /// The exclusive end offset of the selection.
    selection_end: Int,
  )
}

/// The range of text to highlight in the input after rendering. When `start`
/// and `end` are equal, the range gives the position of the text cursor.
/// Offsets count UTF-16 code units from the start of the expected value.
///
/// In `1,234.56`, `start: 2` and `end: 5` highlight `234`. The end offset
/// points to the decimal point, which falls outside the highlighted range.
///
/// In the same amount, `start: 5` and `end: 5` place the text cursor between
/// `4` and the decimal point.
pub type Selection {
  Selection(
    /// The value the rendered input must have before restoring the selection.
    value: String,
    /// The start offset to restore.
    start: Int,
    /// The exclusive end offset to restore. Use `start` to place a caret.
    end: Int,
    /// The revision that must match the rendered selection request.
    revision: Int,
  )
}

/// Restores a current selection after rendering, if the input still matches.
pub fn restore_selection(id: String, selection: Selection) -> Effect(msg) {
  effect.before_paint(fn(_, _) {
    case document.get_element_by_id(id) {
      Ok(input) ->
        case
          browser_element.get_attribute(input, "data-selection-revision")
          == Ok(int.to_string(selection.revision))
        {
          True ->
            browser_element.set_selection_range(
              input,
              selection.value,
              selection.start,
              selection.end,
            )
          _ -> Nil
        }
      Error(_) -> Nil
    }
  })
}

/// Renders the configured input and connects its native events.
pub fn view(input: AutoResizeInput(msg)) -> Element(msg) {
  html.input([
    attribute.id(input.id),
    attribute.class(
      "auto-resize-input px-3 py-3 border-2 rounded-l-lg focus:outline-none font-light text-3xl text-center",
    ),
    attribute.styles([
      #("font-family", "var(--font-mono)"),
      #("--auto-resize-input-min-width", int.to_string(input.min_width) <> "px"),
    ]),
    attribute.value(input.value),
    attribute.disabled(input.disabled),
    case input.disabled {
      True -> attribute.class("opacity-75")
      False -> attribute.none()
    },
    case input.border_color {
      Some(_) -> attribute.class("animate-glow")
      None -> attribute.none()
    },
    case input.border_color {
      Some(color) -> attribute.style("--glow-color", "var(" <> color <> ")")
      None -> attribute.none()
    },
    case input.selection {
      Some(selection) ->
        attribute.attribute(
          "data-selection-revision",
          int.to_string(selection.revision),
        )
      None -> attribute.none()
    },
    event.on(
      "focus",
      decode.map(decode.at(["target"], input_event_decoder()), input.on_focus),
    ),
    case input.disabled {
      True -> attribute.none()
      False ->
        event.on(
          "input",
          decode.map(
            decode.at(["target"], input_event_decoder()),
            input.on_change,
          ),
        )
    },
    event.on(
      "blur",
      decode.map(decode.at(["target"], input_event_decoder()), input.on_blur),
    ),
  ])
}

fn input_event_decoder() -> Decoder(InputEvent) {
  use value <- decode.field("value", decode.string)
  use selection_start <- decode.field("selectionStart", decode.int)
  use selection_end <- decode.field("selectionEnd", decode.int)
  decode.success(InputEvent(value:, selection_start:, selection_end:))
}
