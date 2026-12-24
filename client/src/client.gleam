import client/browser/document
import client/browser/element as browser_element
import client/browser/event as browser_event
import client/browser/window
import client/converter.{type Converter}
import client/converter/amount_input
import client/converter/currency_selector
import client/converter/side.{type Side, Left, Right}
import client/logger
import client/network/currencies
import client/network/rates
import client/ui/auto_resize_input
import client/ui/button_dropdown
import client/ui/icons
import client/url_state
import gleam/dict
import gleam/float
import gleam/function
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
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
  )
}

/// Events that update the client application, including rate connection events,
/// converter interactions, currency search responses and scheduled updates.
pub type Msg {
  /// A WebSocket or reconnect message from the rate connection.
  FromRates(rates.Msg)
  /// A message to be processed by the converter with the specified ID.
  ConverterMessage(String, converter.Msg)
  /// The user requested a new converter.
  UserClickedAddConverter
  /// The user requested deletion of the converter with the specified ID.
  UserClickedDeleteConverter(String)
  /// The user clicked in the document, closing open currency dropdowns that
  /// do not contain the clicked element.
  UserClickedInDocument(browser_event.Event)
  /// The currency search API returned matching currencies or a request error.
  ApiReturnedMatchedCurrencies(Result(List(Currency), rsvp.Error(String)))
  /// The reset is due for a converter ID, side and indicator revision.
  AppScheduledRateChangeIndicatorReset(String, Side, Int)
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

    AppScheduledRateChangeIndicatorReset(converter_id, side, revision) ->
      reset_rate_change_indicator(model, converter_id, side, revision)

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
  let RateResponse(from, to, rate, _source, _timestamp) = response

  case matching_converter(model, sub_id, RateRequest(from, to)) {
    Ok(converter) -> {
      let side = side.opposite_side(converter.get_last_edited(converter))
      let previous_revision = indicator_revision(converter, side)
      let #(model, app_effect) =
        update_converter(model, converter, converter.RateReceived(rate))
      let assert Ok(updated) =
        find_converter(model, converter.get_id(converter))
      let revision = indicator_revision(updated, side)
      let reset_indicator_effect = case revision != previous_revision {
        True ->
          schedule_message(
            AppScheduledRateChangeIndicatorReset(
              converter.get_id(converter),
              side,
              revision,
            ),
            3000,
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

  #(model, subscribe_effect)
}

fn get_next_converter_id(model: Model) -> String {
  converter_id_prefix <> "-" <> int.to_string(model.next_converter_id)
}

fn delete_converter(
  model: Model,
  converter_id: String,
) -> #(Model, Effect(Msg)) {
  let model =
    Model(
      ..model,
      converters: list.filter(model.converters, fn(converter) {
        converter.get_id(converter) != converter_id
      }),
    )

  let effect =
    rates.unsubscribe_from_rate(
      model.rate_connection,
      subscription_id.from_string_unsafe(converter_id),
    )

  url_state.save(model.converters)

  #(model, effect)
}

fn close_external_dropdowns(
  model: Model,
  event: browser_event.Event,
) -> #(Model, Effect(Msg)) {
  let assert Ok(clicked_elem) =
    event
    |> browser_event.target
    |> browser_element.cast

  let close_dropdown = fn(converter, side) {
    let currency_selector =
      converter.get_converter_input(converter, side).currency_selector

    let currency_selector_id = currency_selector.get_id(currency_selector)
    let dropdown_visible =
      currency_selector.is_dropdown_visible(currency_selector)

    case
      button_dropdown.contains(currency_selector_id, clicked_elem),
      dropdown_visible
    {
      Ok(False), True -> converter.with_toggled_dropdown(converter, side)
      _, _ -> converter
    }
  }

  let converters =
    model.converters
    |> list.map(fn(converter) {
      converter
      |> close_dropdown(Left)
      |> close_dropdown(Right)
    })

  #(Model(..model, converters:), effect.none())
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
  side: Side,
  revision: Int,
) -> #(Model, Effect(Msg)) {
  let model = case find_converter(model, converter_id) {
    Ok(converter) ->
      case indicator_revision(converter, side) == revision {
        True ->
          model_with_converter(
            model,
            converter.with_glow_cleared(converter, side),
          )
        False -> model
      }
    Error(_) -> model
  }
  #(model, effect.none())
}

fn indicator_revision(converter: Converter, side: Side) -> Int {
  converter.get_converter_input(converter, side).amount_input
  |> amount_input.get_indicator_revision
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
  element.fragment([
    header(model),
    protocol_error_alert(model),
    main_content(model),
  ])
}

fn protocol_error_alert(model: Model) {
  case rates.has_protocol_error(model.rate_connection) {
    True ->
      html.div(
        [
          attribute.role("alert"),
          attribute.class(
            "mx-auto max-w-4xl px-4 py-3 text-sm text-base-content",
          ),
        ],
        [html.text("Unable to update live rates. Reload the page.")],
      )
    False -> element.none()
  }
}

fn header(model: Model) -> Element(Msg) {
  let site_name =
    html.h1(
      [
        attribute.class("w-full max-w-screen-xl text-4xl"),
      ],
      [
        html.text("rates"),
      ],
    )

  html.div([attribute.class("navbar border-b")], [
    html.div([attribute.class("flex-1 pl-4")], [site_name]),
    html.div([attribute.class("flex-none gap-4 pr-4 flex items-center")], [
      connection_status_indicator(model),
      theme_controller(),
    ]),
  ])
}

fn connection_status_indicator(model: Model) -> Element(Msg) {
  let indicator = fn(color_class) {
    html.div([attribute.class("inline-grid *:[grid-area:1/1]")], [
      html.div([attribute.class("status animate-ping " <> color_class)], []),
      html.div([attribute.class("status " <> color_class)], []),
    ])
  }

  let badge = fn(indicator, text) {
    html.div([attribute.class("badge border-none")], [
      indicator,
      html.text(text),
    ])
  }

  case rates.get_status(model.rate_connection) {
    rates.Connected -> badge(indicator("status-success"), "Connected")
    rates.Connecting -> badge(indicator("status-warning"), "Connecting")
    rates.Reconnecting(attempts) ->
      badge(
        indicator("status-error"),
        "Reconnecting (" <> int.to_string(attempts) <> ")",
      )
  }
}

fn theme_controller() {
  html.label([attribute.class("swap swap-rotate")], [
    html.input([
      attribute.type_("checkbox"),
      attribute.class("theme-controller"),
      attribute.value("lofi"),
    ]),
    icons.sun(),
    icons.moon(),
  ])
}

fn main_content(model: Model) -> Element(Msg) {
  let converter_count = list.length(model.converters)
  let converter_rows =
    list.index_map(model.converters, fn(converter, index) {
      let is_last_converter = converter_count - 1 == index
      let row = converter_row(converter, is_last_converter, converter_count > 1)
      #(converter.get_id(converter), row)
    })

  html.div([attribute.class("container max-w-4xl mx-auto px-4")], [
    html.div([attribute.class("flex justify-center")], [
      keyed.div(
        [attribute.class("converters flex flex-col mt-4")],
        converter_rows,
      ),
    ]),
  ])
}

fn converter_row(
  converter: Converter,
  show_add: Bool,
  show_delete: Bool,
) -> Element(Msg) {
  html.div(
    [
      attribute.class(
        "grid grid-cols-[3rem_1fr_3rem] items-center gap-x-4 w-full max-w-fit",
      ),
    ],
    [
      html.div(
        [
          attribute.class("col-start-1 row-start-2 md:row-start-1"),
        ],
        [left_column(show_add)],
      ),
      html.div(
        [
          attribute.class(
            "col-span-3 col-start-1 row-start-1 min-w-0 md:col-span-1 md:col-start-2",
          ),
        ],
        [converter_elem(converter)],
      ),
      html.div(
        [
          attribute.class("col-start-3 row-start-2 md:row-start-1"),
        ],
        [right_column(show_delete, converter)],
      ),
    ],
  )
}

fn converter_elem(converter: Converter) -> Element(Msg) {
  converter
  |> converter.view
  |> element.map(ConverterMessage(converter.get_id(converter), _))
}

fn left_column(show_add: Bool) -> Element(Msg) {
  case show_add {
    True ->
      html.div([attribute.class("w-12 flex justify-center")], [
        button("btn-info", icons.plus(), UserClickedAddConverter),
      ])
    False -> element.none()
  }
}

fn right_column(show_delete: Bool, converter: Converter) -> Element(Msg) {
  case show_delete {
    True ->
      html.div([attribute.class("w-12 flex justify-center")], [
        button(
          "btn-warning",
          icons.x(),
          UserClickedDeleteConverter(converter.get_id(converter)),
        ),
      ])
    False -> element.none()
  }
}

fn button(color_class: String, icon: Element(a), on_click: a) -> Element(a) {
  html.button(
    [
      attribute.class(color_class),
      attribute.class("btn btn-circle"),
      event.on_click(on_click),
    ],
    [icon],
  )
}
