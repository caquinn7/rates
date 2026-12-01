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

pub fn handle(
  request: Request(mist.Connection),
  feed: Option(MarketFeed),
) -> Response(mist.ResponseData) {
  case option.then(feed, market_feed.current_publisher) {
    Some(feed) -> {
      case publisher.is_ready(feed) {
        True ->
          mist.websocket(
            request,
            on_init: fn(_) { initialise(feed) },
            handler: handle_message,
            on_close: publisher.detach,
          )
        False -> unavailable()
      }
    }
    _ -> unavailable()
  }
}

fn unavailable() -> Response(mist.ResponseData) {
  response.new(503)
  |> response.set_body(mist.Bytes(bytes_tree.new()))
}

fn initialise(feed: Publisher) {
  let mailbox = process.new_subject()
  let monitor = process.monitor(publisher.process_id(feed))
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
