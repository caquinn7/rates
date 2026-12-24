import client/browser/websocket.{
  OnClose, OnOpen, OnTextMessage, OnUnsupportedMessageType,
}
import client/network/rates
import client/support/browser_fixture
import gleam/json
import gleam/option.{None}
import shared/rates/rate_request.{RateRequest}
import shared/rates/rate_response.{RateResponse}
import shared/rates/source.{Kraken}
import shared/subscriptions/subscription_id
import shared/subscriptions/websocket_response.{
  ProtocolError, RateUnavailable, SubscriptionFailed, SubscriptionUpdate,
}

pub fn closing_and_retrying_updates_connection_status_test() {
  use <- browser_fixture.with_browser
  let connection = rates.new()
  assert rates.get_status(connection) == rates.Connecting

  let #(connection, _, event) =
    rates.update(connection, rates.FromWebSocket(OnClose(1001)))
  assert event == rates.NoEvent
  assert rates.get_status(connection) == rates.Connecting

  let #(connection, _, _) = rates.update(connection, rates.ReconnectDue)
  assert rates.get_status(connection) == rates.Reconnecting(1)

  let #(connection, _, _) =
    rates.update(connection, rates.FromWebSocket(OnClose(1001)))
  assert rates.get_status(connection) == rates.Reconnecting(1)

  let #(connection, _, _) = rates.update(connection, rates.ReconnectDue)
  assert rates.get_status(connection) == rates.Reconnecting(2)

  let #(connection, _, event) =
    rates.update(
      connection,
      rates.FromWebSocket(OnOpen(browser_fixture.socket())),
    )
  assert event == rates.ConnectionOpened
  assert rates.get_status(connection) == rates.Connected

  let #(connection, _, _) =
    rates.update(connection, rates.FromWebSocket(OnClose(1000)))
  assert rates.get_status(connection) == rates.Connecting
}

pub fn valid_rate_update_clears_unsupported_frame_error_test() {
  let id = subscription_id.from_string_unsafe("converter-1")
  let response = RateResponse(1, 2, None, Kraken, 42)

  let #(connection, _, event) =
    rates.update(
      rates.new(),
      rates.FromWebSocket(OnUnsupportedMessageType("Blob")),
    )
  assert event == rates.NoEvent
  assert rates.has_protocol_error(connection)

  let #(connection, _, event) =
    receive(connection, SubscriptionUpdate(id, response))
  assert event == rates.RateUpdated(id, response)
  assert !rates.has_protocol_error(connection)
}

pub fn valid_subscription_failure_clears_invalid_json_error_test() {
  let id = subscription_id.from_string_unsafe("converter-1")
  let request = RateRequest(1, 2)

  let #(connection, _, event) =
    rates.update(rates.new(), rates.FromWebSocket(OnTextMessage("not json")))
  assert event == rates.NoEvent
  assert rates.has_protocol_error(connection)

  let #(connection, _, event) =
    receive(connection, SubscriptionFailed(id, request, RateUnavailable))
  assert event == rates.RateFailed(id, request, RateUnavailable)
  assert !rates.has_protocol_error(connection)
}

pub fn protocol_error_persists_on_close_and_clears_on_open_test() {
  use <- browser_fixture.with_browser
  let #(connection, _, event) = receive(rates.new(), ProtocolError)
  assert event == rates.NoEvent
  assert rates.has_protocol_error(connection)

  let #(connection, _, _) =
    rates.update(connection, rates.FromWebSocket(OnClose(1000)))
  assert rates.has_protocol_error(connection)

  let #(connection, _, _) =
    rates.update(
      connection,
      rates.FromWebSocket(OnOpen(browser_fixture.socket())),
    )
  assert !rates.has_protocol_error(connection)
}

fn receive(connection, response) {
  rates.update(
    connection,
    rates.FromWebSocket(OnTextMessage(
      response
      |> websocket_response.encode
      |> json.to_string,
    )),
  )
}
