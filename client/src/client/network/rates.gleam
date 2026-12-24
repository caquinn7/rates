/// Connection management and subscription messages for live conversion rates.
import client/browser/websocket.{type WebSocket}
import client/browser/window
import client/logger
import gleam/float
import gleam/int
import gleam/json
import gleam/option.{type Option, None, Some}
import lustre/effect.{type Effect}
import shared/rates/rate_request.{type RateRequest}
import shared/rates/rate_response.{type RateResponse}
import shared/subscriptions/subscription_id.{type SubscriptionId}
import shared/subscriptions/subscription_request.{SubscriptionRequest}
import shared/subscriptions/websocket_request.{
  type WebsocketRequest, Subscribe, Unsubscribe,
}
import shared/subscriptions/websocket_response.{
  type SubscriptionError, ProtocolError, SubscriptionFailed, SubscriptionUpdate,
}

/// The current rate connection and its reconnect state.
pub opaque type Connection {
  Connection(socket: Option(WebSocket), attempts: Int, protocol_error: Bool)
}

/// Status of the connection for display.
pub type ConnectionStatus {
  Connecting
  Reconnecting(attempts: Int)
  Connected
}

/// Transport events and scheduled reconnects handled by this module.
pub type Msg {
  FromWebSocket(websocket.WebSocketEvent)
  ReconnectDue
}

/// Decoded events for the application to handle synchronously.
pub type Event {
  NoEvent
  ConnectionOpened
  RateUpdated(SubscriptionId, RateResponse)
  RateFailed(SubscriptionId, RateRequest, SubscriptionError)
}

/// Create a disconnected connection.
pub fn new() -> Connection {
  Connection(socket: None, attempts: 0, protocol_error: False)
}

/// Start a connection to the rate endpoint.
pub fn connect() -> Effect(Msg) {
  effect.map(websocket.init("/ws/converter"), FromWebSocket)
}

/// Process a transport or reconnect message.
pub fn update(
  connection: Connection,
  msg: Msg,
) -> #(Connection, Effect(Msg), Event) {
  case msg {
    FromWebSocket(websocket.InvalidUrl(reason)) ->
      panic as { "invalid url used to open websocket: " <> reason }

    FromWebSocket(websocket.SocketInitFailed(reason)) ->
      panic as { "websocket initialization failed: " <> reason }

    FromWebSocket(websocket.OnClose(code)) -> {
      logger.debug("socket closed. code: " <> int.to_string(code))
      #(
        Connection(..connection, socket: None),
        schedule_reconnection(connection.attempts),
        NoEvent,
      )
    }

    FromWebSocket(websocket.OnOpen(socket)) -> #(
      Connection(Some(socket), 0, False),
      effect.none(),
      ConnectionOpened,
    )

    FromWebSocket(websocket.OnUnsupportedMessageType(message_type)) -> {
      logger.warning(
        "received unsupported websocket message type: " <> message_type,
      )
      #(Connection(..connection, protocol_error: True), effect.none(), NoEvent)
    }

    FromWebSocket(websocket.OnTextMessage(text)) ->
      case json.parse(text, websocket_response.decoder()) {
        Ok(SubscriptionUpdate(id, response)) -> #(
          Connection(..connection, protocol_error: False),
          effect.none(),
          RateUpdated(id, response),
        )
        Ok(SubscriptionFailed(id, request, error)) -> #(
          Connection(..connection, protocol_error: False),
          effect.none(),
          RateFailed(id, request, error),
        )
        Ok(ProtocolError) -> #(
          Connection(..connection, protocol_error: True),
          effect.none(),
          NoEvent,
        )
        Error(_) -> {
          logger.error(
            "failed to decode conversion response from server: " <> text,
          )
          #(
            Connection(..connection, protocol_error: True),
            effect.none(),
            NoEvent,
          )
        }
      }

    ReconnectDue -> #(
      Connection(..connection, attempts: connection.attempts + 1),
      connect(),
      NoEvent,
    )
  }
}

fn schedule_reconnection(attempts: Int) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    let base_delay_ms =
      int.min(1000 * int.bitwise_shift_left(1, attempts), 30_000)
    let jitter_range = int.to_float(base_delay_ms) *. 0.25
    let jitter = float.random() *. jitter_range *. 2.0 -. jitter_range
    let delay_ms = float.round(int.to_float(base_delay_ms) +. jitter)

    logger.debug(
      "reconnect attempt #"
      <> int.to_string(attempts + 1)
      <> " in "
      <> int.to_string(delay_ms)
      <> " milliseconds.",
    )

    let _ = window.set_timeout(fn() { dispatch(ReconnectDue) }, delay_ms)
    Nil
  })
}

/// Return the status used by the connection indicator.
pub fn get_status(connection: Connection) -> ConnectionStatus {
  case connection.socket, connection.attempts {
    Some(_), _ -> Connected
    None, 0 -> Connecting
    None, attempts -> Reconnecting(attempts)
  }
}

/// Whether the last protocol message indicated an error.
pub fn has_protocol_error(connection: Connection) -> Bool {
  connection.protocol_error
}

/// Send a subscription if the connection is open.
pub fn subscribe_to_rate(
  connection: Connection,
  subscription_id: SubscriptionId,
  rate_request: RateRequest,
) -> Effect(a) {
  case connection.socket {
    Some(socket) ->
      [SubscriptionRequest(subscription_id, rate_request)]
      |> Subscribe
      |> send(socket, _)

    None -> effect.none()
  }
}

/// Send an unsubscription if the connection is open.
pub fn unsubscribe_from_rate(
  connection: Connection,
  subscription_id: SubscriptionId,
) -> Effect(a) {
  case connection.socket {
    Some(socket) ->
      subscription_id
      |> Unsubscribe
      |> send(socket, _)

    None -> effect.none()
  }
}

fn send(socket: WebSocket, request: WebsocketRequest) -> Effect(a) {
  request
  |> websocket_request.encode
  |> json.to_string
  |> websocket.send(socket, _)
}
