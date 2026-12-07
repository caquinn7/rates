import gleam/bytes_tree
import gleam/erlang/process
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/option.{type Option, Some}
import mist
import server/market_feed.{type MarketFeed}
import server/market_feed/publisher.{
  type Delivery, type Publisher, Close, Deliver,
}

/// Upgrades an HTTP request to the market feed WebSocket when `feed` has a
/// ready publisher, or returns 503 if the feed is unavailable or not yet ready.
///
/// Upgraded sockets stream snapshot and delta text frames from the publisher
/// and close on publisher close or exit, send failure, or any client frame.
pub fn handle(
  request: Request(mist.Connection),
  feed: Option(MarketFeed),
) -> Response(mist.ResponseData) {
  handle_with_init_hook(request, feed, fn(_) { Nil })
}

/// Handles a market upgrade with a callback in the socket actor after it
/// installs the publisher monitor.
@internal
pub fn handle_with_init_hook(
  request: Request(mist.Connection),
  feed: Option(MarketFeed),
  on_monitor_installed: fn(Publisher) -> Nil,
) -> Response(mist.ResponseData) {
  case option.then(feed, market_feed.current_publisher) {
    Some(feed) -> {
      case publisher.is_ready(feed) {
        True -> upgrade(request, feed, on_monitor_installed)
        False -> unavailable()
      }
    }
    _ -> unavailable()
  }
}

/// Upgrades an HTTP request directly against `feed` without checking
/// readiness, allowing tests to target a specific or already-exited publisher.
@internal
pub fn upgrade(
  request: Request(mist.Connection),
  feed: Publisher,
  on_monitor_installed: fn(Publisher) -> Nil,
) -> Response(mist.ResponseData) {
  mist.websocket(
    request,
    on_init: fn(_) { initialise(feed, on_monitor_installed) },
    handler: handle_message,
    on_close: publisher.detach,
  )
}

fn unavailable() -> Response(mist.ResponseData) {
  response.new(503)
  |> response.set_body(mist.Bytes(bytes_tree.new()))
}

fn initialise(feed: Publisher, on_monitor_installed: fn(Publisher) -> Nil) {
  let mailbox = process.new_subject()
  let monitor = process.monitor(publisher.process_id(feed))
  on_monitor_installed(feed)
  let selector =
    process.new_selector()
    |> process.select(mailbox)
    |> process.select_specific_monitor(monitor, fn(_) { Close })
  publisher.attach(feed, mailbox)
  #(feed, Some(selector))
}

fn handle_message(
  feed: Publisher,
  message: mist.WebsocketMessage(Delivery),
  connection: mist.WebsocketConnection,
) -> mist.Next(Publisher, Delivery) {
  case message {
    mist.Custom(Deliver(frame)) ->
      case mist.send_text_frame(connection, frame.text) {
        Ok(Nil) -> {
          publisher.sent(feed, frame.revision)
          mist.continue(feed)
        }
        Error(_) -> mist.stop()
      }
    mist.Custom(Close)
    | mist.Text(_)
    | mist.Binary(_)
    | mist.Closed
    | mist.Shutdown -> mist.stop()
  }
}
