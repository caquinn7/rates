import client/browser/document
import client/browser/element as browser_element
import client/browser/event as browser_event
import client/browser/history
import client/browser/window
import client/converter.{type Converter}
import client/converter/currency_selector
import client/converter/side.{type Side, Left, Right}
import client/network/http_client
import client/network/websocket_client
import client/ui/auto_resize_input
import client/ui/button_dropdown.{Enter}
import client/ui/icons
import client/websocket/websocket.{
  type WebSocket, type WebSocketEvent, InvalidUrl, OnClose, OnOpen,
  OnTextMessage, OnUnsupportedMessageType, SocketInitFailed,
}
import gleam/dict
import gleam/float
import gleam/function
import gleam/int
import gleam/javascript/array
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/pair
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
import shared/client_state.{ClientState, ConverterState}
import shared/currency.{type Currency}
import shared/numbers/non_negative_float
import shared/page_data.{type PageData}
import shared/rates/rate_request.{type RateRequest, RateRequest}
import shared/rates/rate_response.{RateResponse}
import shared/subscriptions/subscription_id
import shared/websocket_response.{
  ProtocolError, SubscriptionFailed, SubscriptionUpdate,
}

const converter_id_prefix = "converter"

const converter_websocket_path = "/ws/converter"

const loading_indicator_delay_ms = 300

pub type Model {
  Model(
    currencies: List(Currency),
    converters: List(Converter),
    socket: Option(WebSocket),
    reconnect_attempts: Int,
    protocol_error: Bool,
    next_loading_token: Int,
  )
}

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
        echo "error building converter: " <> string.inspect(err)
        Nil
      })
    })
    |> list.filter_map(function.identity)

  Model(
    currencies: page_data.currencies,
    converters:,
    socket: None,
    reconnect_attempts: 0,
    protocol_error: False,
    next_loading_token: 1,
  )
}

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

pub fn get_next_converter_id(model: Model) -> String {
  let max_id =
    model.converters
    |> list.map(fn(converter) {
      converter.get_id(converter)
      |> string.split_once("-")
      |> result.map(pair.second)
      |> result.try(int.parse)
      |> result.unwrap(0)
    })
    |> list.fold(0, int.max)

  let next_id = max_id + 1

  converter_id_prefix <> "-" <> int.to_string(next_id)
}

pub fn model_to_client_state(model: Model) {
  let converter_states =
    model.converters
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

pub fn main() -> Nil {
  let assert Ok(json_str) =
    result.map(document.query_selector("#model"), browser_element.inner_text)
    as "failed to find model element"

  let assert Ok(page_data) = json.parse(json_str, page_data.decoder())
    as "failed to decode page_data"

  let assert Ok(_) = auto_resize_input.register()

  let app = lustre.application(init, update, view)
  let assert Ok(runtime) = lustre.start(app, "#app", page_data)

  document.add_event_listener("click", fn(event) {
    event
    |> UserClickedInDocument
    |> lustre.dispatch
    |> lustre.send(runtime, _)
  })
}

pub fn init(flags: PageData) -> #(Model, Effect(Msg)) {
  let model = model_from_page_data(flags)

  let #(model, loading_effects) =
    list.fold(model.converters, #(model, []), fn(acc, target) {
      let #(model, effects) = acc
      let #(model, loading_effect) = schedule_loading_indicator(model, target)
      #(model, [loading_effect, ..effects])
    })

  encode_state_in_url(model)

  let init_websocket_effect =
    converter_websocket_path
    |> websocket.init
    |> effect.map(FromWebSocket)

  #(model, effect.batch([init_websocket_effect, ..loading_effects]))
}

pub type Msg {
  FromWebSocket(WebSocketEvent)
  FromConverter(String, converter.Msg)
  UserClickedAddConverter
  UserClickedDeleteConverter(String)
  UserClickedInDocument(browser_event.Event)
  ApiReturnedMatchedCurrencies(Result(List(Currency), rsvp.Error(String)))
  AppScheduledReconnection
  AppScheduledRateChangeIndicatorReset(String, Side)
  AppScheduledLoadingIndicator(String, Int)
  AppScheduledStateSnapshot
}

pub fn update(model: Model, msg: Msg) -> #(Model, Effect(Msg)) {
  case msg {
    FromWebSocket(InvalidUrl(reason)) ->
      panic as { "invalid url used to open websocket: " <> reason }

    FromWebSocket(SocketInitFailed(reason)) ->
      panic as { "websocket initialization failed: " <> reason }

    FromWebSocket(OnClose(code)) -> {
      echo "socket closed. code: " <> int.to_string(code)
      #(
        Model(..model, socket: None),
        schedule_reconnection(model.reconnect_attempts),
      )
    }

    FromWebSocket(OnOpen(socket)) -> {
      let model =
        Model(
          ..model,
          socket: Some(socket),
          reconnect_attempts: 0,
          protocol_error: False,
        )

      let effect =
        model.converters
        |> list.map(fn(converter) {
          websocket_client.subscribe_to_rate(
            socket,
            subscription_id.from_string_unsafe(converter.get_id(converter)),
            converter.to_rate_request(converter),
          )
        })
        |> effect.batch

      #(model, effect)
    }

    FromWebSocket(OnUnsupportedMessageType) -> {
      echo "received unsupported websocket message type"
      #(Model(..model, protocol_error: True), effect.none())
    }

    FromWebSocket(OnTextMessage(msg)) -> {
      case json.parse(msg, websocket_response.decoder()) {
        Error(_) -> {
          echo "failed to decode conversion response from server: " <> msg
          #(Model(..model, protocol_error: True), effect.none())
        }

        Ok(ProtocolError) -> #(
          Model(..model, protocol_error: True),
          effect.none(),
        )

        Ok(SubscriptionFailed(sub_id, request, error)) -> {
          let model = Model(..model, protocol_error: False)
          let target = matching_converter(model, sub_id, request)
          case target {
            Ok(converter) -> #(
              model_with_converter(
                model,
                converter.with_rate_error(converter, error),
              ),
              effect.none(),
            )
            Error(_) -> #(model, effect.none())
          }
        }

        Ok(SubscriptionUpdate(sub_id, rate_response)) -> {
          let model = Model(..model, protocol_error: False)
          let RateResponse(from, to, rate, _source, _timestamp) = rate_response

          let target_converter =
            matching_converter(model, sub_id, RateRequest(from, to))

          case target_converter {
            Error(_) -> #(model, effect.none())

            Ok(converter) -> {
              let finalized_edit =
                option.is_none(rate)
                && converter.has_pending_amount_edit(converter)
              let updated_converter = converter.with_rate(converter, rate)
              let restored_left_amount =
                option.is_none(converter.get_parsed_amount(converter, Left))
                && option.is_some(converter.get_parsed_amount(
                  updated_converter,
                  Left,
                ))
              let model = model_with_converter(model, updated_converter)

              case restored_left_amount {
                True -> encode_state_in_url(model)
                False -> Nil
              }

              let effect =
                effect.from(fn(dispatch) {
                  let _ =
                    window.set_timeout(
                      fn() {
                        dispatch(AppScheduledRateChangeIndicatorReset(
                          converter.get_id(converter),
                          side.opposite_side(converter.get_last_edited(
                            converter,
                          )),
                        ))
                      },
                      3000,
                    )

                  Nil
                })

              let snapshot_effect = case finalized_edit {
                True -> schedule_state_snapshot()
                False -> effect.none()
              }
              #(model, effect.batch([effect, snapshot_effect]))
            }
          }
        }
      }
    }

    FromConverter(converter_id, converter_msg) -> {
      model.converters
      |> list.find(fn(converter) { converter.get_id(converter) == converter_id })
      |> result.map(fn(target_converter) {
        case converter.update(target_converter, converter_msg) {
          #(converter, converter_effect) -> {
            let model = model_with_converter(model, converter)
            let #(model, loading_effect) = case converter_effect {
              converter.RequestRate ->
                schedule_loading_indicator(model, converter)
              _ -> #(model, effect.none())
            }

            let converter_effect = case converter_effect {
              converter.NoEffect -> effect.none()

              converter.ScheduleAmountCommit(side, revision) ->
                effect.from(fn(dispatch) {
                  let _ =
                    window.set_timeout(
                      fn() {
                        dispatch(FromConverter(
                          converter.get_id(converter),
                          converter.AmountCommitDue(side, revision),
                        ))
                      },
                      300,
                    )
                  Nil
                })

              converter.AmountCommitted -> schedule_state_snapshot()

              converter.FocusOnCurrencyFilter(side) ->
                effect.before_paint(fn(_, _) {
                  let currency_selector_id =
                    currency_selector.get_id(
                      converter.get_converter_input(converter, side).currency_selector,
                    )

                  let assert Ok(filter_elem) =
                    document.query_selector(
                      "#" <> currency_selector_id <> " input",
                    )

                  browser_element.focus(filter_elem)
                })

              converter.ScrollToOption(side, index) ->
                effect.before_paint(fn(_, _) {
                  let currency_selector_id =
                    currency_selector.get_id(
                      converter.get_converter_input(converter, side).currency_selector,
                    )

                  let option_elems =
                    document.query_selector_all(
                      "#"
                      <> currency_selector_id
                      <> " .options-container"
                      <> " .dd-option",
                    )

                  let assert Ok(target_option_elem) =
                    array.get(option_elems, index)

                  browser_element.scroll_into_view(target_option_elem)
                })

              converter.RequestCurrencies(symbol) ->
                http_client.get_currencies(symbol, ApiReturnedMatchedCurrencies)

              converter.RequestRate -> {
                case model.socket {
                  Some(socket) ->
                    websocket_client.subscribe_to_rate(
                      socket,
                      subscription_id.from_string_unsafe(converter.get_id(
                        converter,
                      )),
                      converter.to_rate_request(converter),
                    )
                  None -> {
                    echo "could not request rate. socket not initialized."
                    effect.none()
                  }
                }
              }
            }

            case converter_msg {
              converter.UserPressedKeyInCurrencySelector(_, Enter)
              | converter.UserSelectedCurrency(_, _) ->
                encode_state_in_url(model)
              _ -> Nil
            }

            #(model, effect.batch([converter_effect, loading_effect]))
          }
        }
      })
      |> result.unwrap(or: #(model, effect.none()))
    }

    UserClickedAddConverter -> {
      let ConverterState(from:, to:, amount:) = client_state.default_converter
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
        )
      let #(model, loading_effect) =
        schedule_loading_indicator(model, new_converter)

      let subscribe_effect = case model.socket {
        None -> {
          echo "could not request rate. socket not initialized."
          effect.none()
        }

        Some(socket) ->
          websocket_client.subscribe_to_rate(
            socket,
            subscription_id.from_string_unsafe(converter.get_id(new_converter)),
            converter.to_rate_request(new_converter),
          )
      }

      let _ = encode_state_in_url(model)

      #(model, effect.batch([subscribe_effect, loading_effect]))
    }

    UserClickedDeleteConverter(converter_id) -> {
      let model =
        Model(
          ..model,
          converters: list.filter(model.converters, fn(converter) {
            converter.get_id(converter) != converter_id
          }),
        )

      let effect = case model.socket {
        None -> {
          echo "could not unsubscribe from rate update. socket not initialized."
          effect.none()
        }

        Some(socket) ->
          websocket_client.unsubscribe_from_rate(
            socket,
            subscription_id.from_string_unsafe(converter_id),
          )
      }

      let _ = encode_state_in_url(model)

      #(model, effect)
    }

    UserClickedInDocument(event) -> {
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

        case document.get_element_by_id(currency_selector_id) {
          Ok(currency_selector_elem) -> {
            let clicked_outside_dropdown =
              !browser_element.contains(currency_selector_elem, clicked_elem)

            let should_toggle = dropdown_visible && clicked_outside_dropdown
            case should_toggle {
              False -> converter
              True -> converter.with_toggled_dropdown(converter, side)
            }
          }
          Error(_) -> converter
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

    ApiReturnedMatchedCurrencies(Error(err)) -> {
      echo "error fetching currencies: " <> string.inspect(err)
      #(model, effect.none())
    }

    ApiReturnedMatchedCurrencies(Ok(matched_currencies)) -> {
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

    AppScheduledReconnection -> #(
      Model(..model, reconnect_attempts: model.reconnect_attempts + 1),
      converter_websocket_path
        |> websocket.init
        |> effect.map(FromWebSocket),
    )

    AppScheduledRateChangeIndicatorReset(converter_id, side) -> {
      let target_converter =
        model.converters
        |> list.find(fn(converter) {
          converter.get_id(converter) == converter_id
        })

      let model = case target_converter {
        Error(_) -> model

        Ok(converter) ->
          model_with_converter(
            model,
            converter.with_glow_cleared(converter, side),
          )
      }

      #(model, effect.none())
    }

    AppScheduledLoadingIndicator(converter_id, expected_token) -> {
      let target =
        model.converters
        |> list.find(fn(converter) {
          converter.get_id(converter) == converter_id
        })
        |> result.try(converter.show_loading_indicator(_, expected_token))

      let model = case target {
        Ok(converter) -> model_with_converter(model, converter)
        Error(_) -> model
      }

      #(model, effect.none())
    }

    AppScheduledStateSnapshot -> {
      encode_state_in_url(model)
      #(model, effect.none())
    }
  }
}

fn schedule_loading_indicator(
  model: Model,
  target: Converter,
) -> #(Model, Effect(Msg)) {
  // Model-wide tokens distinguish requests even when a deleted converter ID
  // is reused before its loading timer fires.
  let token = model.next_loading_token
  case converter.arm_loading_indicator(target, token) {
    Ok(target) -> {
      let model = model_with_converter(model, target)
      let model = Model(..model, next_loading_token: token + 1)
      let effect =
        effect.from(fn(dispatch) {
          let _ =
            window.set_timeout(
              fn() {
                dispatch(AppScheduledLoadingIndicator(
                  converter.get_id(target),
                  token,
                ))
              },
              loading_indicator_delay_ms,
            )
          Nil
        })
      #(model, effect)
    }
    Error(_) -> #(model, effect.none())
  }
}

fn matching_converter(
  model: Model,
  id: subscription_id.SubscriptionId,
  request: RateRequest,
) -> Result(Converter, Nil) {
  use converter <- result.try(
    list.find(model.converters, fn(converter) {
      converter.get_id(converter) == subscription_id.to_string(id)
    }),
  )
  case converter.to_rate_request(converter) == request {
    True -> Ok(converter)
    False -> Error(Nil)
  }
}

fn schedule_state_snapshot() -> Effect(Msg) {
  effect.from(fn(dispatch) {
    let _ =
      window.set_timeout(fn() { dispatch(AppScheduledStateSnapshot) }, 1000)
    Nil
  })
}

fn encode_state_in_url(model: Model) {
  // Saved amounts are left-side amounts. Keep the last valid URL while a
  // right-side amount cannot yet be converted into one.
  let missing_left_amount =
    list.any(model.converters, fn(converter) {
      converter.get_last_edited(converter) == Right
      && option.is_some(converter.get_parsed_amount(converter, Right))
      && option.is_none(converter.get_parsed_amount(converter, Left))
    })
  case missing_left_amount {
    True -> Nil
    False -> {
      let encoded_state =
        model
        |> model_to_client_state
        |> client_state.encode

      let updated_url =
        window.get_url_with_updated_query_param("state", encoded_state)

      history.replace_url(updated_url)
    }
  }
}

fn schedule_reconnection(reconnect_attempts: Int) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    // Exponential backoff: 1s, 2s, 4s, 8s... up to 30s, then ±25% jitter (max ~37.5s)
    let delay_ms = {
      let base_delay_ms =
        int.min(1000 * int.bitwise_shift_left(1, reconnect_attempts), 30_000)

      let jitter_range = int.to_float(base_delay_ms) *. 0.25
      let jitter = float.random() *. jitter_range *. 2.0 -. jitter_range
      float.round(int.to_float(base_delay_ms) +. jitter)
    }

    echo "reconnect attempt #"
      <> int.to_string(reconnect_attempts + 1)
      <> " in "
      <> int.to_string(delay_ms / 1000)
      <> " seconds."

    window.set_timeout(fn() { dispatch(AppScheduledReconnection) }, delay_ms)

    Nil
  })
}

pub fn view(model: Model) -> Element(Msg) {
  element.fragment([
    header(model),
    case model.protocol_error {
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
    },
    main_content(model),
  ])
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

  case model.socket, model.reconnect_attempts {
    Some(_), _ -> badge(indicator("status-success"), "Connected")
    None, 0 -> badge(indicator("status-warning"), "Connecting")
    None, attempts ->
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
  let converter_rows =
    list.index_map(model.converters, fn(converter, index) {
      let is_last_converter = list.length(model.converters) - 1 == index
      let is_only_converter = list.length(model.converters) == 1
      let row = converter_row(converter, is_last_converter, is_only_converter)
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
  let button = fn(color_class, icon, on_click) {
    html.button(
      [
        attribute.class(color_class),
        attribute.class("btn btn-circle"),
        event.on_click(on_click),
      ],
      [icon],
    )
  }

  let converter_elem =
    converter
    |> converter.view
    |> element.map(FromConverter(converter.get_id(converter), _))

  let left_column = case show_add {
    False -> element.none()
    True ->
      html.div([attribute.class("w-12 flex justify-center")], [
        button("btn-info", icons.plus(), UserClickedAddConverter),
      ])
  }

  let right_column = case show_delete {
    False ->
      html.div([attribute.class("w-12 flex justify-center")], [
        button(
          "btn-warning",
          icons.x(),
          UserClickedDeleteConverter(converter.get_id(converter)),
        ),
      ])

    True -> element.none()
  }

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
        [left_column],
      ),
      html.div(
        [
          attribute.class(
            "col-span-3 col-start-1 row-start-1 min-w-0 md:col-span-1 md:col-start-2",
          ),
        ],
        [converter_elem],
      ),
      html.div(
        [
          attribute.class("col-start-3 row-start-2 md:row-start-1"),
        ],
        [right_column],
      ),
    ],
  )
}
