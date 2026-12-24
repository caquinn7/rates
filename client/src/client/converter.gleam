import client/converter/amount_input.{
  type AmountInput, type RateChangeColor, Decreased, Increased, NoChange,
}
import client/converter/currency_selector.{type CurrencySelector}
import client/converter/side.{type Side, Left, Right}
import client/ui/auto_resize_input
import client/ui/button_dropdown.{type NavKey, ArrowDown, ArrowUp, Enter, Other}
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/pair
import gleam/result
import lustre/attribute
import lustre/element.{type Element}
import lustre/element/html
import shared/currency.{type Currency}
import shared/numbers/non_negative_float.{type NonNegativeFloat}
import shared/numbers/positive_float.{type PositiveFloat}
import shared/rates/rate_request.{type RateRequest, RateRequest}
import shared/subscriptions/websocket_response.{
  type SubscriptionError, CurrencyNotFound, RateUnavailable,
}

/// State of a currency converter, including both inputs, the exchange rate,
/// the direction of conversion and the status of the rate request.
pub opaque type Converter {
  Converter(
    /// Unique identifier for this converter and its associated controls.
    id: String,
    /// All currencies currently known to the converter.
    master_currency_list: List(Currency),
    /// The left and right inputs, in that order.
    inputs: #(ConverterInput, ConverterInput),
    /// Units of the selected right currency per unit of the selected left
    /// currency. May contain the last known rate after a rate request fails.
    rate: Option(PositiveFloat),
    /// The input that drives the calculation of the opposite side.
    last_edited: Side,
    /// Current status of the exchange rate for the selected currency pair.
    rate_status: RateStatus,
  )
}

/// Status of the exchange rate for a converter's selected currency pair.
pub type RateStatus {
  /// Awaiting a rate. The token identifies the current loading timer, with `0`
  /// indicating that no timer has been armed. `show_indicator` controls
  /// whether the loading spinner is visible.
  Waiting(token: Int, show_indicator: Bool)
  /// A rate has been received and is available for conversion.
  Current
  /// No tracked rate is available for the selected pair.
  NotTracked
  /// The rate request failed. A previously received rate may still be usable.
  Failed(SubscriptionError)
}

/// Snapshot of one side of a converter, containing its amount field and
/// currency selector.
pub type ConverterInput {
  ConverterInput(
    /// The displayed amount and its editing state.
    amount_input: AmountInput,
    /// The selected currency and dropdown state.
    currency_selector: CurrencySelector,
  )
}

/// Errors that prevent a converter from being initialized with its selected
/// currencies.
pub type NewConverterError {
  /// The supplied currency list is empty.
  EmptyCurrencyList
  /// A requested currency ID does not exist in the supplied currency list.
  SelectedCurrencyNotFound(Int)
}

/// Creates a converter with the specified left and right currency IDs and an
/// initial left amount. Initializes the currency options and starts without an
/// exchange rate.
///
/// Returns an error if the currency list is empty or a selected currency is
/// missing. An invalid left amount is retained as unparsed display text.
pub fn new(
  id: String,
  currencies: List(Currency),
  selected_currency_ids: #(Int, Int),
  left_amount: String,
) -> Result(Converter, NewConverterError) {
  use <- bool.guard(list.is_empty(currencies), Error(EmptyCurrencyList))

  let find_currency = fn(id) {
    currencies
    |> list.find(fn(c) { c.id == id })
    |> result.replace_error(SelectedCurrencyNotFound(id))
  }
  use from_currency <- result.try(find_currency(selected_currency_ids.0))
  use to_currency <- result.try(find_currency(selected_currency_ids.1))

  let new_input = fn(side, currency) {
    ConverterInput(
      amount_input.new(),
      currency_selector.new(
        "currency-selector-" <> id <> "-" <> side.to_string(side),
        currency,
        currencies,
      ),
    )
  }

  Converter(
    id,
    currencies,
    #(new_input(Left, from_currency), new_input(Right, to_currency)),
    None,
    Left,
    NotTracked,
  )
  |> with_amount(Left, left_amount)
  |> Ok
}

/// Replaces the master currency list and refreshes both selectors' options
/// using their current filter text and selected currencies.
pub fn with_master_currency_list(
  converter: Converter,
  currencies: List(Currency),
) -> Converter {
  let filter_currencies = fn(converter, side) {
    let filter_text =
      currency_selector.get_currency_filter(
        get_converter_input(converter, side).currency_selector,
      )

    with_filtered_currencies(converter, side, filter_text)
  }

  Converter(..converter, master_currency_list: currencies)
  |> filter_currencies(Left)
  |> filter_currencies(Right)
}

/// Updates the exchange rate and its status. When a rate is available,
/// recalculates the opposite input from the last edited side's parsed amount.
/// If an edit is pending, stores the new rate for use when the draft commits.
///
/// When `rate` is `None`, clears the stored rate, finishes active edits and
/// marks the pair as `NotTracked`. Displays "price not tracked" on the opposite
/// side when a valid entered amount is available.
///
/// If a conversion overflows, preserves the entered amount and rate and
/// displays "amount too large" on the calculated side.
pub fn with_rate(
  converter: Converter,
  rate: Option(PositiveFloat),
) -> Converter {
  let converter =
    Converter(..converter, rate_status: case rate {
      Some(_) -> Current
      None -> NotTracked
    })
  let converter = case rate {
    Some(_) -> converter
    None -> finish_amount_edits(Converter(..converter, rate: None))
  }
  apply_rate(converter, rate)
}

/// Records a failed rate request and clears both amount inputs' rate-change
/// indicators. Retains a previously received rate and calculated amount if
/// available, or clears the calculated amount if no rate is available.
pub fn with_rate_error(
  converter: Converter,
  error: SubscriptionError,
) -> Converter {
  let converter =
    Converter(..converter, rate_status: Failed(error))
    |> with_glow_cleared(Left)
    |> with_glow_cleared(Right)
  case converter.rate {
    Some(_) -> converter
    None -> clear_calculated_amount(converter)
  }
}

/// Prepares the converter to receive a new rate. Finishes active amount edits
/// using the existing rate, then clears that rate, the calculated amount and
/// both rate-change indicators.
///
/// Initializes `Waiting` with a zero token and a hidden loading indicator.
pub fn waiting_for_rate(converter: Converter) -> Converter {
  let converter = finish_amount_edits(converter)

  Converter(..converter, rate: None, rate_status: Waiting(0, False))
  |> clear_calculated_amount
  |> with_glow_cleared(Left)
  |> with_glow_cleared(Right)
}

/// Associates a positive loading timer token with a converter awaiting a rate.
/// Hides the loading indicator until that timer expires. The caller is
/// responsible for allocating unique tokens and scheduling the timer.
/// Returns `Error(Nil)` if the token is invalid or the converter is no longer
/// waiting for a rate.
pub fn arm_loading_indicator(
  converter: Converter,
  token: Int,
) -> Result(Converter, Nil) {
  case converter.rate_status {
    Waiting(_, _) if token > 0 ->
      Ok(Converter(..converter, rate_status: Waiting(token, False)))
    _ -> Error(Nil)
  }
}

/// Shows the loading indicator if the converter is still waiting for a rate
/// and its armed token matches the supplied token. Returns `Error(Nil)` for an
/// invalid or stale token, or if the converter is no longer waiting.
pub fn show_loading_indicator(
  converter: Converter,
  expected_token: Int,
) -> Result(Converter, Nil) {
  case converter.rate_status {
    Waiting(token, _) if token > 0 && token == expected_token ->
      Ok(Converter(..converter, rate_status: Waiting(token, True)))
    _ -> Error(Nil)
  }
}

fn clear_calculated_amount(converter: Converter) -> Converter {
  map_amount_input(
    converter,
    side.opposite_side(converter.last_edited),
    amount_input.with_cleared_amount,
  )
}

fn apply_rate(converter: Converter, rate: Option(PositiveFloat)) -> Converter {
  // When a new exchange rate comes in, we want to:
  // - Recalculate the opposite input field if the user previously entered a number
  // - Leave the inputs unchanged if there’s no valid parsed input
  // - Always update the stored rate

  let previous_rate = converter.rate
  let edited_side = converter.last_edited
  let opposite_side = side.opposite_side(edited_side)

  // Try to get the parsed amount from the side the user last edited
  let edited_side_parsed_amount = get_parsed_amount(converter, edited_side)

  use <- bool.guard(
    has_pending_amount_edit(converter),
    Converter(..converter, rate:),
  )

  // Decide how to update the inputs based on whether we have both a rate and parsed amount
  let converter = case rate, edited_side_parsed_amount {
    None, Some(_) -> {
      // Rate is None but user has entered an amount, show "price not tracked" on opposite side
      map_amount_input(
        converter,
        opposite_side,
        amount_input.with_untracked_price,
      )
    }

    None, None | Some(_), None -> converter

    Some(rate_value), Some(parsed_amount) ->
      case convert_amount(parsed_amount, rate_value, edited_side) {
        Ok(converted_amount) -> {
          let currency =
            currency_selector.get_selected_currency(
              get_converter_input(converter, opposite_side).currency_selector,
            )

          map_amount_input(converter, opposite_side, fn(input) {
            input
            |> amount_input.with_parsed_amount(currency, converted_amount)
            |> amount_input.with_border_color(border_color_from_rate_change(
              previous_rate,
              rate,
            ))
          })
        }
        Error(Nil) ->
          map_amount_input(
            converter,
            opposite_side,
            amount_input.with_conversion_overflow,
          )
      }
  }

  Converter(..converter, rate:)
}

/// Determines the amount input's rate-change color by comparing the previous
/// and new rates. Returns `NoChange` for equal rates or when the previous rate
/// is absent. With a previous rate and no new rate, returns `None`.
fn border_color_from_rate_change(
  previous_rate: Option(PositiveFloat),
  new_rate: Option(PositiveFloat),
) -> Option(RateChangeColor) {
  case previous_rate, new_rate {
    Some(x), Some(y) if x == y -> Some(NoChange)
    Some(x), Some(y) ->
      case positive_float.is_less_than(x, y) {
        True -> Some(Increased)
        False -> Some(Decreased)
      }
    None, _ -> Some(NoChange)
    Some(_), None -> None
  }
}

/// Clears the rate-change border color on the specified amount input.
pub fn with_glow_cleared(converter: Converter, side: Side) -> Converter {
  map_amount_input(converter, side, amount_input.with_border_color(_, None))
}

/// Parses and sets the amount on the given side and marks it as the input that
/// drives conversion. Recalculates the opposite side when both a valid amount
/// and an exchange rate are available, or clears the opposite side otherwise.
///
/// Invalid input is retained as display text. If a conversion overflows,
/// preserves the entered amount and rate and displays "amount too large" on
/// the calculated side.
pub fn with_amount(
  converter: Converter,
  side: Side,
  raw_amount: String,
) -> Converter {
  let edited_input = get_converter_input(converter, side)
  let amount =
    amount_input.with_amount(
      edited_input.amount_input,
      currency_selector.get_selected_currency(edited_input.currency_selector),
      raw_amount,
    )
  apply_amount(converter, side, amount)
}

fn apply_amount(
  converter: Converter,
  side: Side,
  amount: AmountInput,
) -> Converter {
  let converter = map_amount_input(converter, side, fn(_) { amount })
  let opposite_side = side.opposite_side(side)

  // Calculate the opposite field when both the entered amount and rate exist.
  let converter = case amount_input.get_parsed(amount), converter.rate {
    Some(parsed), Some(rate) ->
      case convert_amount(parsed, rate, side) {
        Ok(converted) -> {
          let currency =
            currency_selector.get_selected_currency(
              get_converter_input(converter, opposite_side).currency_selector,
            )

          map_amount_input(
            converter,
            opposite_side,
            amount_input.with_parsed_amount(_, currency, converted),
          )
        }
        Error(Nil) ->
          map_amount_input(
            converter,
            opposite_side,
            amount_input.with_conversion_overflow,
          )
      }
    _, _ ->
      map_amount_input(
        converter,
        opposite_side,
        amount_input.with_cleared_amount,
      )
  }

  Converter(..converter, last_edited: side)
}

fn convert_amount(
  amount: NonNegativeFloat,
  rate: PositiveFloat,
  edited_side: Side,
) -> Result(NonNegativeFloat, Nil) {
  case edited_side {
    Left -> non_negative_float.multiply_by_positive(amount, rate)
    Right -> non_negative_float.divide_by_positive(amount, rate)
  }
}

/// Toggles the currency dropdown on the specified side.
pub fn with_toggled_dropdown(converter: Converter, side: Side) -> Converter {
  map_currency_selector(
    converter,
    side,
    currency_selector.with_toggled_dropdown,
  )
}

/// Finishes active amount edits and changes the selected currency on the given
/// side. A different currency ID invalidates the rate and calculated amount
/// and puts the converter into the `Waiting` state.
///
/// Selecting the same currency ID preserves the existing rate and status.
pub fn with_selected_currency(
  converter: Converter,
  side: Side,
  currency: Currency,
) -> Converter {
  let converter = finish_amount_edits(converter)
  let changed = get_selected_currency_id(converter, side) != currency.id
  let converter =
    map_currency_selector(
      converter,
      side,
      currency_selector.with_selected_currency(
        _,
        currency,
        converter.master_currency_list,
      ),
    )
  case changed {
    True -> waiting_for_rate(converter)
    False -> converter
  }
}

/// Clears keyboard focus in the specified currency selector.
fn with_cleared_focus(converter: Converter, side: Side) -> Converter {
  map_currency_selector(converter, side, currency_selector.with_cleared_focus)
}

/// Rebuilds the options of the specified currency selector using the master
/// currency list, excluding its selected currency.
fn with_filtered_currencies(
  converter: Converter,
  side: Side,
  filter_text: String,
) -> Converter {
  map_currency_selector(converter, side, fn(selector) {
    currency_selector.with_filtered_currencies(
      selector,
      converter.master_currency_list,
      filter_text,
    )
  })
}

fn map_currency_selector(
  converter: Converter,
  side: Side,
  apply: fn(CurrencySelector) -> CurrencySelector,
) -> Converter {
  converter_with_mapped_inputs(converter, side, fn(input) {
    ConverterInput(..input, currency_selector: apply(input.currency_selector))
  })
}

fn map_amount_input(
  converter: Converter,
  side: Side,
  apply: fn(AmountInput) -> AmountInput,
) -> Converter {
  converter_with_mapped_inputs(converter, side, fn(input) {
    ConverterInput(..input, amount_input: apply(input.amount_input))
  })
}

fn converter_with_mapped_inputs(
  converter: Converter,
  side: Side,
  apply: fn(ConverterInput) -> ConverterInput,
) -> Converter {
  Converter(
    ..converter,
    inputs: map_converter_inputs(converter.inputs, side, apply),
  )
}

/// Applies a function to one input in a left-right input pair and returns the
/// updated pair.
fn map_converter_inputs(
  inputs: #(ConverterInput, ConverterInput),
  side: Side,
  apply: fn(ConverterInput) -> ConverterInput,
) -> #(ConverterInput, ConverterInput) {
  case side {
    Left -> pair.map_first(inputs, apply)
    Right -> pair.map_second(inputs, apply)
  }
}

/// Returns the unique identifier of the converter.
pub fn get_id(converter: Converter) -> String {
  converter.id
}

/// Returns the side whose amount drives the conversion.
pub fn get_last_edited(converter: Converter) -> Side {
  converter.last_edited
}

/// Returns the stored left-to-right exchange rate, if available. A failed
/// request may retain the last known rate.
pub fn get_rate(converter: Converter) -> Option(PositiveFloat) {
  converter.rate
}

/// Returns the exchange rate status for the selected currency pair.
pub fn get_rate_status(converter: Converter) -> RateStatus {
  converter.rate_status
}

/// Returns the full list of currencies known to the converter.
pub fn get_master_currency_list(converter: Converter) -> List(Currency) {
  converter.master_currency_list
}

/// Returns a snapshot of the converter input for the specified side.
pub fn get_converter_input(converter: Converter, side: Side) -> ConverterInput {
  case side {
    Left -> converter.inputs.0
    Right -> converter.inputs.1
  }
}

/// Returns the ID of the currency selected on the specified side.
pub fn get_selected_currency_id(converter: Converter, side: Side) -> Int {
  currency_selector.get_selected_currency(
    get_converter_input(converter, side).currency_selector,
  ).id
}

/// Returns the current parsed amount on the specified side, if available.
/// A pending draft only contributes its numeric value after it is committed.
pub fn get_parsed_amount(
  converter: Converter,
  side: Side,
) -> Option(NonNegativeFloat) {
  amount_input.get_parsed(get_converter_input(converter, side).amount_input)
}

/// Builds a rate request from the selected left currency to the selected right
/// currency, regardless of which side was last edited.
pub fn to_rate_request(converter: Converter) -> RateRequest {
  RateRequest(
    get_selected_currency_id(converter, Left),
    get_selected_currency_id(converter, Right),
  )
}

/// Returns whether either amount input has a draft awaiting a commit.
fn has_pending_amount_edit(converter: Converter) -> Bool {
  list.any([Left, Right], fn(side) {
    amount_input.has_pending_edit(
      get_converter_input(converter, side).amount_input,
    )
  })
}

fn finish_amount_edits(converter: Converter) -> Converter {
  list.fold([Left, Right], converter, fn(converter, side) {
    let amount = get_converter_input(converter, side).amount_input
    case amount_input.get_edit_draft(amount) {
      None -> converter
      Some(draft) -> finish_amount_edit(converter, side, draft).0
    }
  })
}

fn finish_amount_edit(
  converter: Converter,
  side: Side,
  text: String,
) -> #(Converter, Bool) {
  let amount = get_converter_input(converter, side).amount_input
  let #(amount, committed) = amount_input.finish_edit(amount, text)
  let converter = case committed {
    True -> apply_amount(converter, side, amount)
    False -> map_amount_input(converter, side, fn(_) { amount })
  }
  #(converter, committed)
}

/// Events that can update a converter's amount inputs, currency selectors or rate.
pub type Msg {
  /// An updated exchange rate was received for the selected currency pair.
  RateReceived(Option(PositiveFloat))
  /// An amount field received focus.
  UserFocusedAmount(Side, auto_resize_input.InputEvent)
  /// The text of an amount field changed during an edit.
  UserEnteredAmount(Side, auto_resize_input.InputEvent)
  /// An amount field lost focus, allowing any pending edit to be committed.
  UserBlurredAmount(Side, auto_resize_input.InputEvent)
  /// The delayed commit is due for a particular side and edit revision.
  AmountCommitDue(Side, Int)
  /// The user clicked a currency selector button.
  UserClickedCurrencySelector(Side)
  /// The user changed the filter text in a currency dropdown.
  UserFilteredCurrencies(Side, String)
  /// The user pressed a navigation key while interacting with a dropdown.
  UserPressedKeyInCurrencySelector(Side, NavKey)
  /// The user selected a currency for the specified side.
  UserSelectedCurrency(Side, Currency)
}

/// Effects returned by converter updates for the caller to interpret and perform.
pub type Effect {
  /// Schedule a delayed `AmountCommitDue` message for a side and edit revision.
  ScheduleAmountCommit(Side, Int)
  /// Restore the active amount selection after rendering.
  RestoreAmountSelection(Side)
  /// An amount edit was committed and the persisted state may need updating.
  AmountCommitted
  /// A rate update made the previously unparsed left amount available.
  LeftAmountRestored
  /// A currency was selected and the persisted state may need updating.
  CurrencySelected
  /// Focus the filter field in the specified currency dropdown.
  FocusOnCurrencyFilter(Side)
  /// Scroll the specified dropdown so that its focused option is visible.
  ScrollToFocusedOption(Side)
  /// Request the exchange rate for the selected currency pair.
  RequestRate
  /// Request currencies matching filter text when no local options are found.
  RequestCurrencies(String)
}

/// Handles a converter event and returns the updated converter and any effects
/// for the caller to perform. Coordinates amount edits, rate updates and
/// dropdown interactions across the two inputs. An empty list means no effects.
pub fn update(converter: Converter, msg: Msg) -> #(Converter, List(Effect)) {
  case msg {
    RateReceived(rate) -> {
      let finalized_edit =
        option.is_none(rate) && has_pending_amount_edit(converter)
      let updated_converter = with_rate(converter, rate)
      let restored_left_amount =
        option.is_none(get_parsed_amount(converter, Left))
        && option.is_some(get_parsed_amount(updated_converter, Left))

      let effects = case finalized_edit {
        True -> [AmountCommitted]
        False -> []
      }
      let effects = case restored_left_amount {
        True -> [LeftAmountRestored, ..effects]
        False -> effects
      }

      #(updated_converter, effects)
    }

    UserFocusedAmount(side, input_event) -> {
      let changed = has_pending_amount_edit(converter)
      let converter = finish_amount_edits(converter)
      let converter =
        map_amount_input(converter, side, amount_input.with_started_edit(
          _,
          input_event,
        ))
      let effects = case changed {
        True -> [AmountCommitted]
        False -> []
      }
      #(converter, selection_effects(converter, side, effects))
    }

    UserEnteredAmount(side, input_event) -> {
      let amount = get_converter_input(converter, side).amount_input
      case amount_input.update_draft(amount, input_event) {
        Ok(#(amount, revision)) -> {
          let converter = map_amount_input(converter, side, fn(_) { amount })
          #(
            Converter(..converter, last_edited: side),
            selection_effects(converter, side, [
              ScheduleAmountCommit(side, revision),
            ]),
          )
        }
        Error(Nil) -> #(converter, [])
      }
    }

    UserBlurredAmount(side, input_event) -> {
      let #(converter, changed) =
        finish_amount_edit(converter, side, input_event.value)
      let effects = case changed {
        True -> [AmountCommitted]
        False -> []
      }
      #(converter, effects)
    }

    AmountCommitDue(side, revision) -> {
      let amount = get_converter_input(converter, side).amount_input
      case amount_input.commit_pending_edit(amount, revision) {
        Ok(amount) -> #(apply_amount(converter, side, amount), [AmountCommitted])
        Error(Nil) -> #(converter, [])
      }
    }

    UserClickedCurrencySelector(side) -> {
      let converter =
        with_filtered_currencies(converter, side, "")
        |> with_cleared_focus(side)
        |> with_toggled_dropdown(side)

      let effects = {
        let dropdown_visible =
          currency_selector.is_dropdown_visible(
            get_converter_input(converter, side).currency_selector,
          )
        case dropdown_visible {
          True -> [FocusOnCurrencyFilter(side)]
          False -> []
        }
      }

      #(converter, effects)
    }

    UserFilteredCurrencies(side, filter_text) -> {
      let converter = with_filtered_currencies(converter, side, filter_text)
      let effects = {
        let currency_selector =
          get_converter_input(converter, side).currency_selector
        case currency_selector.has_matches(currency_selector) {
          True -> []
          False -> [RequestCurrencies(filter_text)]
        }
      }
      #(converter, effects)
    }

    UserPressedKeyInCurrencySelector(side, key) -> {
      case key {
        ArrowDown | ArrowUp -> {
          let converter =
            map_currency_selector(converter, side, currency_selector.move_focus(
              _,
              key,
            ))

          let focused_index =
            currency_selector.get_focused_index(
              get_converter_input(converter, side).currency_selector,
            )

          let effects = case focused_index {
            Some(_) -> [ScrollToFocusedOption(side)]
            None -> []
          }

          #(converter, effects)
        }

        Enter -> {
          let selector = get_converter_input(converter, side).currency_selector
          case currency_selector.focused_currency(selector) {
            Ok(currency) ->
              update(converter, UserSelectedCurrency(side, currency))
            Error(Nil) -> #(converter, [])
          }
        }

        Other -> #(converter, [])
      }
    }

    UserSelectedCurrency(side, currency) -> {
      let converter =
        converter
        |> with_selected_currency(side, currency)
        |> with_toggled_dropdown(side)

      #(converter, [RequestRate, CurrencySelected])
    }
  }
}

fn selection_effects(
  converter: Converter,
  side: Side,
  effects: List(Effect),
) -> List(Effect) {
  case
    amount_input.get_edit_selection(
      get_converter_input(converter, side).amount_input,
    )
  {
    Some(_) -> list.append(effects, [RestoreAmountSelection(side)])
    None -> effects
  }
}

/// Renders both amount fields and currency selectors, the conversion indicator
/// and the rate status message. Maps interactions to converter messages.
pub fn view(converter: Converter) -> Element(Msg) {
  let inputs =
    html.div(
      [
        attribute.class(
          "flex flex-col md:flex-row "
          <> "items-center py-4 "
          <> "space-y-4 md:space-y-0 md:space-x-4",
        ),
      ],
      [
        conversion_input(converter, Left),
        conversion_indicator(converter),
        conversion_input(converter, Right),
      ],
    )
  html.div([attribute.class("min-w-0")], [inputs, rate_error_message(converter)])
}

/// Renders the amount field and currency selector for one side of the converter.
fn conversion_input(converter: Converter, side: Side) -> Element(Msg) {
  let target_input = get_converter_input(converter, side)

  html.span([attribute.class("flex flex-row items-center space-x-2")], [
    amount_input.view(
      get_amount_input_id(converter, side),
      target_input.amount_input,
      option.is_none(converter.rate),
      UserFocusedAmount(side, _),
      UserEnteredAmount(side, _),
      UserBlurredAmount(side, _),
    ),
    currency_selector.view(
      target_input.currency_selector,
      UserClickedCurrencySelector(side),
      UserFilteredCurrencies(side, _),
      UserPressedKeyInCurrencySelector(side, _),
      UserSelectedCurrency(side, _),
    ),
  ])
}

/// Renders the equals sign or the loading spinner when it is visible.
fn conversion_indicator(converter: Converter) -> Element(Msg) {
  let symbol = case converter.rate_status {
    Waiting(_, True) ->
      html.span(
        [
          attribute.class(
            "loading loading-spinner size-5 motion-reduce:animate-none",
          ),
          attribute.role("status"),
          attribute.attribute("aria-label", "Loading rate"),
          attribute.attribute("aria-live", "polite"),
        ],
        [],
      )
    _ -> html.span([attribute.class("text-2xl")], [html.text("=")])
  }

  html.span(
    [
      attribute.id("rate-indicator-" <> converter.id),
      attribute.class("inline-flex size-6 shrink-0 items-center justify-center"),
    ],
    [symbol],
  )
}

/// Renders a rate failure message, including whether the last known rate is in use.
fn rate_error_message(converter: Converter) -> Element(Msg) {
  case converter.rate_status {
    Failed(error) -> {
      let reason = case error {
        CurrencyNotFound(_) -> "Unable to load this currency right now."
        RateUnavailable -> "Rate unavailable. Retrying automatically."
      }
      let prefix = case converter.rate {
        Some(_) -> "Using last known rate. "
        None -> ""
      }

      html.p(
        [
          attribute.id("rate-status-" <> converter.id),
          attribute.role("status"),
          attribute.attribute("aria-live", "polite"),
          attribute.class(
            "text-sm max-w-xl pb-2 text-base-content border-l-2 border-warning pl-3",
          ),
        ],
        [html.text(prefix <> reason)],
      )
    }

    _ -> element.none()
  }
}

/// Returns the DOM identifier of the amount input on the given side.
pub fn get_amount_input_id(converter: Converter, side: Side) -> String {
  "amount-input-" <> converter.id <> "-" <> side.to_string(side)
}
