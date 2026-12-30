//// Handles asynchronous clipboard writes and shows temporary feedback on
//// the button that requested each write.

import client/browser/window
import client/ui/icons
import gleam/dict.{type Dict}
import gleam/option.{type Option, None, Some}
import lustre/attribute
import lustre/effect.{type Effect}
import lustre/element.{type Element}
import lustre/element/html
import lustre/event

/// Tracks the latest copy request and its outcome independently for each button.
pub opaque type Clipboard {
  Clipboard(
    /// The last request number issued across all buttons.
    revision: Int,
    /// Maps each active button's key to its request number and write status.
    controls: Dict(String, #(Int, WriteStatus)),
  )
}

type WriteStatus {
  Pending
  Succeeded
  Failed
}

/// Creates an initial state with no pending writes or visible feedback.
pub fn new() -> Clipboard {
  Clipboard(0, dict.new())
}

/// Events in the lifecycle of a clipboard write.
pub type Msg {
  /// Request a write for the given button key and text, in that order.
  Copy(String, String)
  /// Report the button key, request number and whether the write succeeded.
  Finished(String, Int, Bool)
  /// Clear feedback for the given button key and request number.
  Clear(String, Int)
}

/// Returns the updated state and an effect to perform the write or schedule
/// feedback removal 1.5 seconds after the write finishes.
///
/// A new request supersedes earlier requests for the same button. Results
/// and timers from those requests are ignored so they cannot overwrite or
/// clear newer feedback.
pub fn update(clipboard: Clipboard, msg: Msg) -> #(Clipboard, Effect(Msg)) {
  case msg {
    Copy(key, text) -> {
      let revision = clipboard.revision + 1
      let controls = dict.insert(clipboard.controls, key, #(revision, Pending))
      #(
        Clipboard(revision, controls),
        effect.from(fn(dispatch) {
          window.copy(text, fn(ok) { dispatch(Finished(key, revision, ok)) })
        }),
      )
    }
    Finished(key, revision, ok) ->
      case dict.get(clipboard.controls, key) {
        Ok(#(current, Pending)) if revision == current -> {
          let status = case ok {
            True -> Succeeded
            False -> Failed
          }
          let controls =
            dict.insert(clipboard.controls, key, #(revision, status))
          #(
            Clipboard(..clipboard, controls:),
            effect.from(fn(dispatch) {
              let _ =
                window.set_timeout(
                  fn() { dispatch(Clear(key, revision)) },
                  1500,
                )
              Nil
            }),
          )
        }
        _ -> #(clipboard, effect.none())
      }
    Clear(key, revision) ->
      case dict.get(clipboard.controls, key) {
        Ok(#(current, _)) if revision == current -> #(
          Clipboard(..clipboard, controls: dict.delete(clipboard.controls, key)),
          effect.none(),
        )
        _ -> #(clipboard, effect.none())
      }
  }
}

/// Renders a copy button with `label` as its accessible name and tooltip.
/// A click dispatches the supplied `action`. Passing `None` disables the button.
///
/// Use the same stable `key` here and in the corresponding `Copy` message.
/// The reserved key `"link"` displays the label alongside the link icon.
/// Amount buttons use their input IDs and show only an icon until a write fails.
pub fn button(
  clipboard: Clipboard,
  key: String,
  label: String,
  action: Option(msg),
) -> Element(msg) {
  let is_link = key == "link"
  let control = dict.get(clipboard.controls, key)
  let #(content, feedback) = case control {
    Ok(#(_, Succeeded)) -> #(icons.check(), "Copied")
    Ok(#(_, Failed)) -> #(icons.x(), "Copy failed")
    _ if is_link -> #(element.fragment([icons.link(), html.text(label)]), "")
    _ -> #(icons.copy(), "")
  }

  html.button(
    [
      attribute.class(case is_link {
        True -> "copy-link"
        False -> "copy-amount"
      }),
      attribute.attribute("aria-label", label),
      attribute.attribute("title", label),
      case action {
        Some(msg) -> event.on_click(msg)
        None -> attribute.disabled(True)
      },
    ],
    [
      content,
      html.span(
        [
          attribute.role("status"),
          attribute.class(case is_link, control {
            True, _ -> "link-feedback"
            False, Ok(#(_, Failed)) -> "copy-error"
            False, _ -> "sr-only"
          }),
        ],
        [html.text(feedback)],
      ),
    ],
  )
}
