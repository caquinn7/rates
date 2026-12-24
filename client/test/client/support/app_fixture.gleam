//// Shared page data and effect helpers for client app tests. Run helpers that
//// perform effects or read browser state inside `browser_fixture.with_browser`.

import client.{type Model, type Msg, FromRates}
import client/browser/websocket.{OnTextMessage}
import client/network/rates
import client/support/browser_fixture
import gleam/dynamic
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/string
import lustre/effect.{type Effect}
import lustre/element
import shared/client_log_level.{Warning}
import shared/client_state.{type ClientState, ConverterState}
import shared/currency.{Crypto, Fiat}
import shared/numbers/non_negative_float.{type NonNegativeFloat}
import shared/numbers/positive_float.{type PositiveFloat}
import shared/page_data.{type PageData, PageData}
import shared/rates/rate_response.{type RateResponse, Kraken, RateResponse}
import shared/subscriptions/subscription_id
import shared/websocket_response.{type WebsocketResponse, SubscriptionUpdate}

pub fn page_data() -> PageData {
  PageData(
    client_log_level: Warning,
    currencies: [
      Crypto(1, "Bitcoin", "BTC", Some(1)),
      Crypto(1027, "Ethereum", "ETH", Some(2)),
      Fiat(2781, "US Dollar", "USD", "$"),
    ],
    converters: [
      ConverterState(1, 2781, 0.00000001),
      ConverterState(1027, 2781, 20.0),
      ConverterState(1, 2781, 30.0),
    ],
  )
}

pub fn two_current_converters() -> Model {
  let data =
    PageData(..page_data(), converters: [
      ConverterState(1, 2781, 10.0),
      ConverterState(1, 2781, 20.0),
    ])
  let #(initial, effects) = client.init(data)

  perform(effects)
  browser_fixture.open_socket()

  initial
  |> deliver_messages
  |> receive_response(SubscriptionUpdate(
    subscription_id.from_string_unsafe("converter-1"),
    quote(1, 2781, Some(rate(2.0))),
  ))
  |> receive_response(SubscriptionUpdate(
    subscription_id.from_string_unsafe("converter-2"),
    quote(1, 2781, Some(rate(2.0))),
  ))
}

pub fn quote(from, to, rate) -> RateResponse {
  RateResponse(from, to, rate, Kraken, 123)
}

pub fn rate(value: Float) -> PositiveFloat {
  positive_float.from_float_unsafe(value)
}

pub fn amount(value: Float) -> NonNegativeFloat {
  non_negative_float.from_float_unsafe(value)
}

pub fn saved_state() -> ClientState {
  let assert Ok(state) = client_state.decode(browser_fixture.encoded_state())
  state
}

pub fn update(model: Model, message: Msg) -> Model {
  let #(model, effects) = client.update(model, message)
  perform(effects)
  model
}

pub fn receive_response(model: Model, response: WebsocketResponse) -> Model {
  update(
    model,
    FromRates(
      rates.FromWebSocket(OnTextMessage(
        response
        |> websocket_response.encode
        |> json.to_string,
      )),
    ),
  )
}

pub fn perform(effects: Effect(Msg)) -> Nil {
  effect.perform(
    effects,
    browser_fixture.record_message,
    fn(_, _) { Nil },
    fn(_) { Nil },
    dynamic.nil,
    fn(_, _) { Nil },
    fn(_, _) { Nil },
    fn(_) { Nil },
  )
}

pub fn deliver_messages(model: Model) -> Model {
  list.fold(browser_fixture.take_messages(), model, update)
}

pub fn render(model: Model) -> String {
  model
  |> client.view
  |> element.to_string
}

pub fn has_spinner(model: Model) -> Bool {
  string.contains(render(model), "aria-label=\"Loading rate\"")
}
