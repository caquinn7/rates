import client/currency/formatting as currency_formatting
import client/currency/parsing as currency_parsing
import client/ui/auto_resize_input
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/string
import lustre/element.{type Element}
import shared/currency.{type Currency}
import shared/numbers/non_negative_float.{type NonNegativeFloat}

/// State of an individual amount field, including its committed value, display
/// text, rate-change indicator and any active editing session.
pub type AmountInput {
  AmountInput(
    /// Text displayed outside an edit session, including formatted amounts,
    /// invalid input and placeholder text.
    display_text: String,
    /// The full numeric amount used for conversion, when available.
    parsed: Option(NonNegativeFloat),
    /// Ungrouped text retained after a successful user edit to preserve the
    /// entered precision. Calculated amounts have no retained entered text.
    entered_text: Option(String),
    /// Optional border color indicating a rate change.
    border_color: Option(RateChangeColor),
    /// The current editing session, if one is active.
    active_edit: Option(AmountEditSession),
    /// Counter used to identify the current draft and invalidate stale commits.
    revision: Int,
  )
}

/// State of an in-progress edit, including draft text, commit status and any
/// requested cursor or selection adjustment.
pub type AmountEditSession {
  AmountEditSession(
    /// The text displayed during the edit.
    draft: String,
    /// Whether the draft is awaiting a commit.
    pending: Bool,
    /// Selection to restore when the displayed text is rewritten.
    selection: Option(auto_resize_input.Selection),
  )
}

pub type RateChangeColor {
  Increased
  Decreased
  NoChange
}

/// Creates an amount input with the supplied display text, parsed amount and
/// border color. The input starts with no active edit and revision `0`.
pub fn new(
  display_text: String,
  parsed: Option(NonNegativeFloat),
  border_color: Option(RateChangeColor),
) -> AmountInput {
  AmountInput(
    display_text:,
    parsed:,
    entered_text: None,
    border_color:,
    active_edit: None,
    revision: 0,
  )
}

/// Sets the display text and clears the parsed amount and retained entered text.
pub fn with_unparsed_amount(
  input: AmountInput,
  display_text: String,
) -> AmountInput {
  AmountInput(..input, display_text:, parsed: None, entered_text: None)
}

/// Sets a parsed amount and formats its display text for the given currency.
/// Clears any retained entered text.
pub fn with_parsed_amount(
  input: AmountInput,
  currency: Currency,
  amount: NonNegativeFloat,
) -> AmountInput {
  AmountInput(
    ..input,
    display_text: currency_formatting.format_currency_amount(currency, amount),
    parsed: Some(amount),
    entered_text: None,
  )
}

/// Parses `raw` as a non-negative amount and formats valid values for the given
/// currency. Invalid input is retained as display text with no parsed amount.
pub fn with_amount(
  input: AmountInput,
  currency: Currency,
  raw: String,
) -> AmountInput {
  case currency_parsing.parse_amount(raw) {
    Ok(parsed) -> with_parsed_amount(input, currency, parsed)
    Error(_) -> with_unparsed_amount(input, raw)
  }
}

/// Sets the rate-change border color or clears it when `color` is `None`.
pub fn with_border_color(
  input: AmountInput,
  color: Option(RateChangeColor),
) -> AmountInput {
  AmountInput(..input, border_color: color)
}

/// Retains the user's entered precision after a successful amount commit.
/// Formats the supplied text for display and stores an ungrouped version for
/// editing later when a parsed amount is present.
pub fn with_entered_text(input: AmountInput, text: String) -> AmountInput {
  case input.parsed {
    Some(_) -> {
      let display_text = currency_formatting.format_entered_amount(text)
      AmountInput(
        ..input,
        display_text:,
        entered_text: Some(string.replace(display_text, ",", "")),
      )
    }
    None -> input
  }
}

/// Returns whether the active edit contains a draft awaiting a commit.
pub fn has_pending_edit(input: AmountInput) -> Bool {
  case input.active_edit {
    Some(edit) -> edit.pending
    None -> False
  }
}

/// Returns the current draft, if an edit session is active.
pub fn get_edit_draft(input: AmountInput) -> Option(String) {
  option.map(input.active_edit, fn(edit) { edit.draft })
}

/// Starts a new edit session. Chooses the initial draft in this order.
///
/// - `entered_text`, preserving the precision from a previous user edit.
/// - The full round-trippable representation of `parsed`, which lets a user
///   edit a calculated amount at its stored precision even if its display text
///   was rounded.
/// - `display_text`, when neither of the above is available.
///
/// Advances the revision and maps the selection if the draft differs from the
/// input event's text.
pub fn with_started_edit(
  input: AmountInput,
  event: auto_resize_input.InputEvent,
) -> AmountInput {
  let draft = case input.entered_text, input.parsed {
    Some(text), _ -> text
    None, None -> input.display_text
    None, Some(value) -> editing_string(value)
  }
  let revision = input.revision + 1

  AmountInput(
    ..input,
    revision:,
    active_edit: Some(AmountEditSession(
      draft:,
      pending: False,
      selection: selection_for_rewrite(event, draft, revision),
    )),
  )
}

/// Returns an updated input when an active edit receives different text.
/// Removes comma grouping from valid input, preserves invalid text, advances
/// the revision and marks the draft as pending. Returns `None` when there is no
/// active session or the event text matches the current draft.
pub fn update_draft(
  input: AmountInput,
  event: auto_resize_input.InputEvent,
) -> Option(AmountInput) {
  case input.active_edit {
    Some(edit) if event.value == edit.draft -> None
    Some(_) -> {
      let draft = case currency_parsing.parse_amount(event.value) {
        Ok(_) -> string.replace(event.value, ",", "")
        Error(_) -> event.value
      }
      let revision = input.revision + 1

      Some(
        AmountInput(
          ..input,
          revision:,
          active_edit: Some(AmountEditSession(
            draft:,
            pending: True,
            selection: selection_for_rewrite(event, draft, revision),
          )),
        ),
      )
    }
    None -> None
  }
}

/// Returns the draft if an edit is pending and its revision matches the
/// supplied revision.
pub fn get_pending_draft(input: AmountInput, revision: Int) -> Option(String) {
  case input.active_edit {
    Some(edit) if edit.pending && input.revision == revision -> Some(edit.draft)
    _ -> None
  }
}

/// Marks the active edit as committed by clearing its pending flag and
/// selection. Keeps the edit session active for subsequent input.
pub fn with_committed_edit(input: AmountInput) -> AmountInput {
  let active_edit =
    option.map(input.active_edit, fn(edit) {
      AmountEditSession(..edit, pending: False, selection: None)
    })

  AmountInput(..input, active_edit:)
}

/// Returns whether finishing the active edit requires a commit. An edit needs
/// a commit if it is pending or the supplied text differs from both the draft
/// and the current display text.
pub fn should_commit_on_finish(input: AmountInput, text: String) -> Bool {
  case input.active_edit {
    Some(edit) ->
      // Untouched drafts may predate a live-rate update. A very fast blur can
      // also report the display text before the focus rewrite reaches the DOM.
      edit.pending || { text != edit.draft && text != input.display_text }
    None -> False
  }
}

/// Ends the active edit session and advances the revision to invalidate any
/// outstanding commit timer. An input with no active session is returned as-is.
pub fn with_finished_edit(input: AmountInput) -> AmountInput {
  case input.active_edit {
    Some(_) ->
      AmountInput(..input, active_edit: None, revision: input.revision + 1)
    None -> input
  }
}

fn editing_string(value: NonNegativeFloat) -> String {
  // Keep the float's round-trippable representation, including its exponent.
  let text = non_negative_float.to_string(value)
  case string.ends_with(text, ".0") {
    True -> string.drop_end(text, 2)
    False -> text
  }
}

fn selection_for_rewrite(
  event: auto_resize_input.InputEvent,
  text: String,
  revision: Int,
) -> Option(auto_resize_input.Selection) {
  case event.value == text {
    True -> None
    False -> {
      let map_offset = fn(offset) {
        event.value
        |> string.slice(0, offset)
        |> string.replace(",", "")
        |> string.length
        |> int.min(string.length(text))
      }
      Some(auto_resize_input.Selection(
        value: text,
        start: map_offset(event.selection_start),
        end: map_offset(event.selection_end),
        revision:,
      ))
    }
  }
}

fn rate_change_color_to_css_var(color: RateChangeColor) -> String {
  case color {
    Increased -> "--color-success"
    Decreased -> "--color-error"
    NoChange -> "--color-info"
  }
}

/// Renders an auto-resizing amount input with the given ID and disabled state.
/// Displays the active draft or committed text, applies the selection and
/// border color, and connects the supplied focus, change and blur handlers.
pub fn view(
  id: String,
  input: AmountInput,
  disabled: Bool,
  on_focus: fn(auto_resize_input.InputEvent) -> msg,
  on_change: fn(auto_resize_input.InputEvent) -> msg,
  on_blur: fn(auto_resize_input.InputEvent) -> msg,
) -> Element(msg) {
  let border_color =
    option.map(input.border_color, rate_change_color_to_css_var)

  let #(value, selection) = case input.active_edit {
    Some(edit) -> #(edit.draft, edit.selection)
    None -> #(input.display_text, None)
  }

  auto_resize_input.element([
    auto_resize_input.id(id),
    auto_resize_input.value(value),
    auto_resize_input.selection(selection),
    auto_resize_input.min_width(184),
    auto_resize_input.disabled(disabled),
    auto_resize_input.border_color(border_color),
    auto_resize_input.on_focus(on_focus),
    auto_resize_input.on_change(on_change),
    auto_resize_input.on_blur(on_blur),
  ])
}
