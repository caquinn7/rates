import gleam/bytes_tree
import gleam/erlang/process
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/option.{type Option, Some}
import gleam/string
import mist
import server/market_feed.{type MarketFeed}
import server/market_feed/publisher.{
  type Delivery, type Publisher, Close, Deliver,
}
import server/utils/logger.{type Logger}

/// Upgrades an HTTP request to the market feed WebSocket when `feed` has a
/// ready publisher, or returns 503 if the feed is unavailable or not yet ready.
///
/// Upgraded sockets stream snapshot and delta text frames from the publisher
/// and close on publisher close or exit, send failure, or any client frame.
pub fn handle(
  request: Request(mist.Connection),
  feed: Option(MarketFeed),
  logger: Logger,
) -> Response(mist.ResponseData) {
  handle_with_init_hook(request, feed, logger, fn(_) { Nil })
}

/// Handles a market upgrade with a callback in the socket actor after it
/// installs the publisher monitor.
@internal
pub fn handle_with_init_hook(
  request: Request(mist.Connection),
  feed: Option(MarketFeed),
  logger: Logger,
  on_monitor_installed: fn(Publisher) -> Nil,
) -> Response(mist.ResponseData) {
  case option.then(feed, market_feed.current_publisher) {
    Some(feed) -> {
      case publisher.is_ready(feed) {
        True -> upgrade(request, feed, logger, on_monitor_installed)
        False -> unavailable(logger, "Publisher not ready")
      }
    }
    _ -> unavailable(logger, "Publisher unavailable")
  }
}

/// Upgrades an HTTP request directly against `feed` without checking
/// readiness, allowing tests to target a specific or already-exited publisher.
@internal
pub fn upgrade(
  request: Request(mist.Connection),
  feed: Publisher,
  logger: Logger,
  on_monitor_installed: fn(Publisher) -> Nil,
) -> Response(mist.ResponseData) {
  mist.websocket(
    request,
    on_init: fn(_) { on_init(feed, logger, on_monitor_installed) },
    handler: fn(feed, message, connection) {
      handle_message(feed, message, connection, logger)
    },
    on_close: on_close(_, logger),
  )
}

fn unavailable(logger: Logger, reason: String) -> Response(mist.ResponseData) {
  logger
  |> logger.with("reason", reason)
  |> logger.warning("Market WebSocket unavailable")

  response.new(503)
  |> response.set_body(mist.Bytes(bytes_tree.new()))
}

fn on_init(
  feed: Publisher,
  logger: Logger,
  on_monitor_installed: fn(Publisher) -> Nil,
) {
  let mailbox = process.new_subject()
  let monitor = process.monitor(publisher.process_id(feed))
  on_monitor_installed(feed)

  let selector =
    process.new_selector()
    |> process.select(mailbox)
    |> process.select_specific_monitor(monitor, fn(_) { Close })

  publisher.attach(feed, mailbox)

  logger.debug(logger, "Socket initialized")
  #(feed, Some(selector))
}

fn handle_message(
  feed: Publisher,
  message: mist.WebsocketMessage(Delivery),
  connection: mist.WebsocketConnection,
  logger: Logger,
) -> mist.Next(Publisher, Delivery) {
  log_message_received(logger, message)

  case message {
    mist.Custom(Deliver(frame)) ->
      case mist.send_text_frame(connection, frame.text) {
        Ok(Nil) -> {
          publisher.sent(feed, frame.revision)
          mist.continue(feed)
        }
        Error(reason) -> {
          logger
          |> logger.with("revision", int.to_string(frame.revision))
          |> logger.with("reason", string.inspect(reason))
          |> logger.warning("Failed to send WebSocket frame")

          mist.stop()
        }
      }
    mist.Custom(Close)
    | mist.Text(_)
    | mist.Binary(_)
    | mist.Closed
    | mist.Shutdown -> mist.stop()
  }
}

fn on_close(feed: Publisher, logger: Logger) -> Nil {
  publisher.detach(feed)
  logger.debug(logger, "Socket closed")
}

fn log_message_received(
  logger: Logger,
  message: mist.WebsocketMessage(Delivery),
) -> Nil {
  logger.debug_lazy(logger, fn(logger) {
    let context = case message {
      mist.Custom(Deliver(frame)) ->
        logger
        |> logger.with("received", "Custom(Deliver)")
        |> logger.with("revision", int.to_string(frame.revision))
      _ -> logger.with(logger, "received", string.inspect(message))
    }
    #(context, "Received websocket message")
  })
}
