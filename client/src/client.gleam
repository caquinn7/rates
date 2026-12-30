import client/browser/document
import client/browser/element as browser_element
import client/browser/event as browser_event
import client/browser/window
import client/converter.{type Converter}
import client/converter/amount_input
import client/converter/currency_selector
import client/converter/quote
import client/converter/side.{Left, Right}
import client/logger
import client/network/currencies
import client/network/rates
import client/ui/auto_resize_input
import client/ui/button_dropdown
import client/ui/clipboard.{type Clipboard}
import client/ui/connection_status
import client/ui/icons
import client/ui/theme_controller
import client/url_state
import gleam/dict
import gleam/float
import gleam/function
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import lustre
import lustre/attribute
import lustre/effect.{type Effect}
import lustre/element.{type Element}
import lustre/element/html
import lustre/element/keyed
import lustre/event
import rsvp
import shared/converter_state.{ConverterState}
import shared/currency.{type Currency}
import shared/page_data.{type PageData}
import shared/rates/rate_request.{type RateRequest, RateRequest}
import shared/rates/rate_response.{RateResponse}
import shared/subscriptions/subscription_id.{type SubscriptionId}

const converter_id_prefix = "converter"

const loading_indicator_delay_ms = 300

/// Starts the client application using the page data embedded in the document.
/// Mounts the Lustre application and forwards document clicks to its update
/// function. Panics if the application cannot be initialized.
pub fn main() -> Nil {
  let assert Ok(json_str) =
    result.map(document.query_selector("#model"), browser_element.text_content)

  let assert Ok(page_data) = json.parse(json_str, page_data.decoder())
  logger.set_level(page_data.client_log_level)

  let app = lustre.application(init, update, view)
  let assert Ok(runtime) = lustre.start(app, "#app", page_data)

  window.start_clock(fn(now) {
    lustre.send(runtime, lustre.dispatch(Tick(now)))
  })

  document.add_event_listener("click", fn(event) {
    event
    |> UserClickedInDocument
    |> lustre.dispatch
    |> lustre.send(runtime, _)
  })
}

/// The current state of the client application.
pub type Model {
  Model(
    /// All currencies currently known to the client and available to converters.
    currencies: List(Currency),
    /// The active converters in display order.
    converters: List(Converter),
    /// The shared WebSocket connection and its reconnect state.
    rate_connection: rates.Connection,
    /// The next converter ID suffix, which increases throughout the lifetime
    /// of the application even when converters are deleted.
    next_converter_id: Int,
    /// The next unique loading indicator token across all converters, used
    /// to distinguish successive requests and their timers.
    next_loading_token: Int,
    /// Shared wall clock for provider ages in Unix milliseconds.
    now: Int,
    /// Pending clipboard operations and per-button feedback.
    clipboard: Clipboard,
    /// The selected appearance and menu visibility.
    theme: theme_controller.State,
  )
}

/// Replaces a converter in the model by ID, preserving its display position.
/// If no matching ID exists, returns the model unchanged.
pub fn model_with_converter(model: Model, converter: Converter) -> Model {
  let converters =
    model.converters
    |> list.map(fn(conv) {
      case converter.get_id(conv) == converter.get_id(converter) {
        True -> converter
        False -> conv
      }
    })

  Model(..model, converters:)
}

/// Initializes the Lustre model, saves its converter state to the URL and
/// returns effects to connect to the rate service and schedule the initial
/// loading indicators. Panics if the catalog lacks a currency required by the
/// default converter.
pub fn init(flags: PageData) -> #(Model, Effect(Msg)) {
  let ConverterState(from:, to:, ..) = converter_state.default_converter
  assert_default_currencies_found(from, to, flags.currencies)

  let model = model_from_page_data(flags)
  let #(model, loading_effects) =
    list.fold(model.converters, #(model, []), fn(acc, target) {
      let #(model, effects) = acc
      let #(model, loading_effect) = schedule_loading_indicator(model, target)
      #(model, [loading_effect, ..effects])
    })
  url_state.save(model.converters)

  let init_websocket_effect = effect.map(rates.connect(), FromRates)
  #(model, effect.batch([init_websocket_effect, ..loading_effects]))
}

fn assert_default_currencies_found(
  from: Int,
  to: Int,
  currencies: List(Currency),
) -> Nil {
  list.each([from, to], fn(id) {
    case list.any(currencies, fn(currency) { currency.id == id }) {
      True -> Nil
      False ->
        panic as {
          "currency catalog is missing default converter currency ID "
          <> int.to_string(id)
        }
    }
  })
}

/// Builds the initial model from the page's currency catalog and converter
/// state. Initializes valid converters to wait for rates and logs and skips
/// any converters that cannot be constructed.
pub fn model_from_page_data(page_data: PageData) -> Model {
  let converters =
    page_data.converters
    |> list.index_map(fn(converter_state, i) {
      converter.new(
        converter_id_prefix <> "-" <> int.to_string(i + 1),
        page_data.currencies,
        #(converter_state.from, converter_state.to),
        float.to_string(converter_state.amount),
      )
      |> result.map(converter.waiting_for_rate)
      |> result.map_error(fn(err) {
        logger.warning("error building converter: " <> string.inspect(err))
      })
    })
    |> list.filter_map(function.identity)

  Model(
    currencies: page_data.currencies,
    converters:,
    rate_connection: rates.new(),
    next_converter_id: list.length(page_data.converters) + 1,
    next_loading_token: 1,
    now: window.now(),
    clipboard: clipboard.new(),
    theme: theme_controller.new(),
  )
}

/// Events that update the client application, including rate connection events,
/// converter interactions, currency search responses and scheduled updates.
pub type Msg {
  /// A WebSocket or reconnect message from the rate connection.
  FromRates(rates.Msg)
  /// An interaction with the appearance menu.
  Theme(theme_controller.Msg)
  /// A message to be processed by the converter with the specified ID.
  ConverterMessage(String, converter.Msg)
  /// The user requested a new converter.
  UserClickedAddConverter
  /// The user requested deletion of the converter with the specified ID.
  UserClickedDeleteConverter(String)
  /// The user clicked in the document, closing open dropdowns that
  /// do not contain the clicked element.
  UserClickedInDocument(browser_event.Event)
  /// The currency search API returned matching currencies or a request error.
  ApiReturnedMatchedCurrencies(Result(List(Currency), rsvp.Error(String)))
  /// The reset is due for a converter ID and indicator revision.
  AppScheduledRateChangeIndicatorReset(String, Int)
  /// The shared clock advanced.
  Tick(Int)
  /// A request to copy an amount or link, the result of the copy, or a
  /// timer to clear the button's feedback.
  Clipboard(clipboard.Msg)
  /// Share a snapshot including edits that have not reached the URL yet.
  CopyLink
  /// The loading indicator delay elapsed for a converter ID and request token.
  /// The indicator is shown only if the converter is still waiting for that rate.
  AppScheduledLoadingIndicator(String, Int)
  /// The delayed save of the current converter state to the URL is due.
  AppScheduledStateSnapshot
}

/// Handles a client application message and returns the updated model and
/// any effects to perform. Coordinates the rate connection, converter
/// interactions, currency search results and scheduled updates.
pub fn update(model: Model, msg: Msg) -> #(Model, Effect(Msg)) {
  case msg {
    FromRates(msg) -> handle_rates_message(model, msg)

    Theme(msg) -> {
      let #(theme, effect) = theme_controller.update(model.theme, msg)
      let converters = case theme.is_open && !model.theme.is_open {
        True -> close_currency_dropdowns(model.converters, None)
        False -> model.converters
      }
      #(Model(..model, theme:, converters:), effect.map(effect, Theme))
    }

    ConverterMessage(converter_id, msg) ->
      handle_converter_message(model, converter_id, msg)

    UserClickedAddConverter -> add_converter(model)

    UserClickedDeleteConverter(converter_id) ->
      delete_converter(model, converter_id)

    UserClickedInDocument(event) -> close_external_dropdowns(model, event)

    ApiReturnedMatchedCurrencies(Error(err)) -> {
      logger.warning("error fetching currencies: " <> string.inspect(err))
      #(model, effect.none())
    }

    ApiReturnedMatchedCurrencies(Ok(matched_currencies)) ->
      merge_matched_currencies(model, matched_currencies)

    Tick(now) -> #(Model(..model, now:), effect.none())

    CopyLink -> {
      let rows = list.map(model.converters, converter.finish_amount_edits)
      case url_state.can_save(rows) {
        True ->
          update(model, Clipboard(clipboard.Copy("link", url_state.url(rows))))
        False -> #(model, effect.none())
      }
    }

    Clipboard(msg) -> {
      let #(clipboard, effect) = clipboard.update(model.clipboard, msg)
      #(Model(..model, clipboard:), effect.map(effect, Clipboard))
    }

    AppScheduledRateChangeIndicatorReset(converter_id, revision) ->
      reset_rate_change_indicator(model, converter_id, revision)

    AppScheduledLoadingIndicator(converter_id, expected_token) ->
      show_loading_indicator(model, converter_id, expected_token)

    AppScheduledStateSnapshot -> {
      url_state.save(model.converters)
      #(model, effect.none())
    }
  }
}

fn handle_rates_message(model: Model, msg: rates.Msg) -> #(Model, Effect(Msg)) {
  let #(connection, connection_effect, event) =
    rates.update(model.rate_connection, msg)

  let model = Model(..model, rate_connection: connection)
  let #(model, app_effect) = handle_rate_event(model, event)
  let connection_effect = effect.map(connection_effect, FromRates)

  #(model, effect.batch([connection_effect, app_effect]))
}

fn handle_rate_event(
  model: Model,
  event: rates.Event,
) -> #(Model, Effect(Msg)) {
  case event {
    rates.NoEvent -> #(model, effect.none())

    rates.ConnectionOpened -> #(
      model,
      model.converters
        |> list.map(subscribe_converter(model, _))
        |> effect.batch,
    )

    rates.RateFailed(sub_id, request, error) ->
      case matching_converter(model, sub_id, request) {
        Ok(converter) -> #(
          model_with_converter(
            model,
            converter.with_rate_error(converter, error),
          ),
          effect.none(),
        )
        Error(_) -> #(model, effect.none())
      }

    rates.RateUpdated(sub_id, response) ->
      handle_rate_update(model, sub_id, response)
  }
}

fn handle_rate_update(
  model: Model,
  sub_id: SubscriptionId,
  response: rate_response.RateResponse,
) -> #(Model, Effect(Msg)) {
  let RateResponse(from, to, rate, source, timestamp) = response

  case matching_converter(model, sub_id, RateRequest(from, to)) {
    Ok(converter) -> {
      let previous_revision = converter.get_quote(converter).revision
      let converter = converter.with_provider(converter, source, timestamp)
      let #(model, app_effect) =
        update_converter(model, converter, converter.RateReceived(rate))
      let assert Ok(updated) =
        find_converter(model, converter.get_id(converter))
      let revision = converter.get_quote(updated).revision
      let reset_indicator_effect = case revision != previous_revision {
        True ->
          schedule_message(
            AppScheduledRateChangeIndicatorReset(
              converter.get_id(converter),
              revision,
            ),
            quote.movement_hold_ms + quote.movement_fade_ms,
          )
        False -> effect.none()
      }
      #(model, effect.batch([reset_indicator_effect, app_effect]))
    }
    Error(_) -> #(model, effect.none())
  }
}

fn handle_converter_message(
  model: Model,
  converter_id: String,
  msg: converter.Msg,
) -> #(Model, Effect(Msg)) {
  case find_converter(model, converter_id) {
    Ok(target) -> update_converter(model, target, msg)
    Error(_) -> #(model, effect.none())
  }
}

fn update_converter(
  model: Model,
  target: Converter,
  msg: converter.Msg,
) -> #(Model, Effect(Msg)) {
  let #(target, converter_effects) = converter.update(target, msg)
  let model = model_with_converter(model, target)
  let #(model, app_effects) =
    list.map_fold(converter_effects, model, fn(model, converter_effect) {
      handle_converter_effect(model, target, converter_effect)
    })
  #(model, effect.batch(app_effects))
}

fn handle_converter_effect(
  model: Model,
  target: Converter,
  converter_effect: converter.Effect,
) -> #(Model, Effect(Msg)) {
  case converter_effect {
    converter.Copy(msg) -> update(model, Clipboard(msg))

    converter.FocusCurrencyButton(side) -> #(
      model,
      focus_currency_button(target, side),
    )

    converter.ScheduleAmountCommit(side, revision) -> {
      let commit_effect =
        schedule_message(
          ConverterMessage(
            converter.get_id(target),
            converter.AmountCommitDue(side, revision),
          ),
          300,
        )

      #(model, commit_effect)
    }

    converter.RestoreAmountSelection(side) -> {
      let selection =
        converter.get_converter_input(target, side).amount_input
        |> amount_input.get_edit_selection

      case selection {
        Some(selection) -> #(
          model,
          auto_resize_input.restore_selection(
            converter.get_amount_input_id(target, side),
            selection,
          ),
        )
        None -> #(model, effect.none())
      }
    }

    converter.AmountCommitted -> #(model, schedule_state_snapshot())

    converter.LeftAmountRestored | converter.CurrencySelected -> {
      url_state.save(model.converters)
      #(model, effect.none())
    }

    converter.FocusOnCurrencyFilter(side) -> #(
      model,
      converter.get_converter_input(target, side).currency_selector
        |> currency_selector.get_id
        |> button_dropdown.focus_filter,
    )

    converter.ScrollToFocusedOption(side) -> #(
      model,
      converter.get_converter_input(target, side).currency_selector
        |> currency_selector.get_id
        |> button_dropdown.scroll_to_focused_option,
    )

    converter.RequestCurrencies(symbol) -> #(
      model,
      currencies.get_currencies(symbol, ApiReturnedMatchedCurrencies),
    )

    converter.RequestRate -> request_converter_rate(model, target)
  }
}

/// Focuses a pair's currency selector after the row has rendered.
fn focus_currency_button(target: Converter, side: side.Side) -> Effect(Msg) {
  converter.get_converter_input(target, side).currency_selector
  |> currency_selector.get_id
  |> button_dropdown.focus_button
}

fn add_converter(model: Model) -> #(Model, Effect(Msg)) {
  let ConverterState(from:, to:, amount:) = converter_state.default_converter

  let assert Ok(new_converter) =
    converter.new(
      get_next_converter_id(model),
      model.currencies,
      #(from, to),
      float.to_string(amount),
    )
  let new_converter = converter.waiting_for_rate(new_converter)

  let model =
    Model(
      ..model,
      converters: list.append(model.converters, [new_converter]),
      next_converter_id: model.next_converter_id + 1,
    )
  let #(model, subscribe_effect) = request_converter_rate(model, new_converter)

  url_state.save(model.converters)

  #(
    model,
    effect.batch([subscribe_effect, focus_currency_button(new_converter, Left)]),
  )
}

fn get_next_converter_id(model: Model) -> String {
  converter_id_prefix <> "-" <> int.to_string(model.next_converter_id)
}

fn delete_converter(
  model: Model,
  converter_id: String,
) -> #(Model, Effect(Msg)) {
  let #(before, remaining) =
    list.split_while(model.converters, fn(target) {
      converter.get_id(target) != converter_id
    })
  case remaining {
    [] -> #(model, effect.none())
    [_, ..after] -> {
      let model = Model(..model, converters: list.append(before, after))
      let unsubscribe =
        rates.unsubscribe_from_rate(
          model.rate_connection,
          subscription_id.from_string_unsafe(converter_id),
        )
      url_state.save(model.converters)
      #(model, effect.batch([unsubscribe, focus_after_removal(before, after)]))
    }
  }
}

/// Prefer the next pair, then the previous pair at the end of the list.
fn focus_after_removal(
  before: List(Converter),
  after: List(Converter),
) -> Effect(Msg) {
  case after {
    [next, ..] -> focus_currency_button(next, Left)
    [] ->
      case list.last(before) {
        Ok(previous) -> focus_currency_button(previous, Left)
        Error(_) ->
          effect.before_paint(fn(_, _) {
            case document.query_selector(".add-pair") {
              Ok(button) -> browser_element.focus(button)
              Error(_) -> Nil
            }
          })
      }
  }
}

fn close_external_dropdowns(
  model: Model,
  event: browser_event.Event,
) -> #(Model, Effect(Msg)) {
  let assert Ok(clicked_elem) =
    event
    |> browser_event.target
    |> browser_element.cast

  let converters =
    close_currency_dropdowns(model.converters, Some(clicked_elem))
  let theme = case
    model.theme.is_open && !theme_controller.contains(clicked_elem)
  {
    True -> theme_controller.State(..model.theme, is_open: False)
    False -> model.theme
  }
  #(Model(..model, converters:, theme:), effect.none())
}

fn close_currency_dropdowns(
  converters: List(Converter),
  except: Option(browser_element.Element),
) {
  let close_dropdown = fn(converter, side) {
    let selector =
      converter.get_converter_input(converter, side).currency_selector
    case currency_selector.is_dropdown_visible(selector), except {
      False, _ -> converter
      True, None -> converter.with_toggled_dropdown(converter, side)
      True, Some(target) ->
        case
          button_dropdown.contains(currency_selector.get_id(selector), target)
        {
          Ok(False) -> converter.with_toggled_dropdown(converter, side)
          _ -> converter
        }
    }
  }

  list.map(converters, fn(converter) {
    converter
    |> close_dropdown(Left)
    |> close_dropdown(Right)
  })
}

fn merge_matched_currencies(
  model: Model,
  matched_currencies: List(Currency),
) -> #(Model, Effect(Msg)) {
  // currently there is no backend persistence, so these added currencies
  // will be lost after a restart
  let master_list = {
    let currencies_to_dict = fn(currencies) {
      currencies
      |> list.map(fn(currency: Currency) { #(currency.id, currency) })
      |> dict.from_list
    }

    // Convert both currency lists to dicts indexed by ID, then merge.
    // This deduplicates currencies while giving server data precedence
    // over existing client data for any conflicts.
    model.currencies
    |> currencies_to_dict
    |> dict.merge(currencies_to_dict(matched_currencies))
    |> dict.values
  }

  let converters =
    list.map(model.converters, fn(conv) {
      converter.with_master_currency_list(conv, master_list)
    })

  let model = Model(..model, currencies: master_list, converters:)

  #(model, effect.none())
}

fn reset_rate_change_indicator(
  model: Model,
  converter_id: String,
  revision: Int,
) -> #(Model, Effect(Msg)) {
  let model = case find_converter(model, converter_id) {
    Ok(converter) ->
      case converter.get_quote(converter).revision == revision {
        True -> model_with_converter(model, converter.clear_movement(converter))
        False -> model
      }
    Error(_) -> model
  }
  #(model, effect.none())
}

fn show_loading_indicator(
  model: Model,
  converter_id: String,
  expected_token: Int,
) -> #(Model, Effect(Msg)) {
  let target =
    find_converter(model, converter_id)
    |> result.try(converter.show_loading_indicator(_, expected_token))

  let model = case target {
    Ok(converter) -> model_with_converter(model, converter)
    Error(_) -> model
  }

  #(model, effect.none())
}

fn request_converter_rate(
  model: Model,
  target: Converter,
) -> #(Model, Effect(Msg)) {
  let #(model, loading_effect) = schedule_loading_indicator(model, target)
  let subscribe_effect = subscribe_converter(model, target)
  #(model, effect.batch([subscribe_effect, loading_effect]))
}

fn subscribe_converter(model: Model, target: Converter) -> Effect(Msg) {
  rates.subscribe_to_rate(
    model.rate_connection,
    subscription_id.from_string_unsafe(converter.get_id(target)),
    converter.to_rate_request(target),
  )
}

fn schedule_loading_indicator(
  model: Model,
  target: Converter,
) -> #(Model, Effect(Msg)) {
  // Model-wide tokens distinguish successive requests for the same converter.
  let token = model.next_loading_token
  case converter.arm_loading_indicator(target, token) {
    Ok(target) -> {
      let model = model_with_converter(model, target)
      let model = Model(..model, next_loading_token: token + 1)
      let effect =
        schedule_message(
          AppScheduledLoadingIndicator(converter.get_id(target), token),
          loading_indicator_delay_ms,
        )
      #(model, effect)
    }
    Error(_) -> #(model, effect.none())
  }
}

fn matching_converter(
  model: Model,
  id: SubscriptionId,
  request: RateRequest,
) -> Result(Converter, Nil) {
  use converter <- result.try(find_converter(
    model,
    subscription_id.to_string(id),
  ))
  case converter.to_rate_request(converter) == request {
    True -> Ok(converter)
    False -> Error(Nil)
  }
}

fn find_converter(
  model: Model,
  converter_id: String,
) -> Result(Converter, Nil) {
  list.find(model.converters, fn(converter) {
    converter.get_id(converter) == converter_id
  })
}

fn schedule_state_snapshot() -> Effect(Msg) {
  schedule_message(AppScheduledStateSnapshot, 1000)
}

fn schedule_message(msg: Msg, delay_ms: Int) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    let _ = window.set_timeout(fn() { dispatch(msg) }, delay_ms)
    Nil
  })
}

/// Renders the client application from the current model, including the
/// header, connection status, protocol error alert when present, and converters.
pub fn view(model: Model) -> Element(Msg) {
  element.fragment([header(model), main_content(model)])
}

fn protocol_error_alert(model: Model) {
  case rates.has_protocol_error(model.rate_connection) {
    True ->
      html.div(
        [
          attribute.role("alert"),
          attribute.class("protocol-error"),
        ],
        [
          icons.alert_triangle(),
          html.text("Unable to update live rates. Reload the page."),
        ],
      )
    False -> element.none()
  }
}

fn header(model: Model) -> Element(Msg) {
  html.header([attribute.class("masthead")], [
    html.h1([], [icons.exchange(), html.text("rates")]),
    connection_status.indicator(rates.get_status(model.rate_connection)),
    element.map(theme_controller.view(model.theme), Theme),
  ])
}

fn main_content(model: Model) -> Element(Msg) {
  let rows =
    list.map(model.converters, fn(target) {
      let id = converter.get_id(target)
      let remove_btn = case list.length(model.converters) > 1 {
        True ->
          html.button(
            [
              attribute.class("remove-pair"),
              attribute.attribute("aria-label", "Remove pair"),
              attribute.attribute("title", "Remove pair"),
              event.on_click(UserClickedDeleteConverter(id)),
            ],
            [icons.x()],
          )
        False -> element.none()
      }

      #(
        id,
        html.div([attribute.class("pair")], [
          target
            |> converter.view(model.now, model.clipboard)
            |> element.map(ConverterMessage(id, _)),
          remove_btn,
        ]),
      )
    })

  let shareable =
    model.converters
    |> list.map(converter.finish_amount_edits)
    |> url_state.can_save

  html.main([attribute.class("converter-panel")], [
    protocol_error_alert(model),
    keyed.div([attribute.class("converters")], rows),
    html.footer([], [
      html.button(
        [attribute.class("add-pair"), event.on_click(UserClickedAddConverter)],
        [icons.plus(), html.text("Add pair")],
      ),
      clipboard.button(model.clipboard, "link", "Copy link", case shareable {
        True -> Some(CopyLink)
        False -> None
      }),
    ]),
  ])
}
