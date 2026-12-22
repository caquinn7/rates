import gleam/result
import lustre/effect.{type Effect}

/// A handle to the browser's native WebSocket connection.
/// Received in `OnOpen` and used with `send` while the connection is open.
pub type WebSocket

pub type WebSocketEvent {
  InvalidUrl(reason: String)
  SocketInitFailed(reason: String)
  OnOpen(WebSocket)
  OnTextMessage(String)
  OnUnsupportedMessageType(message_type: String)
  OnClose(code: Int)
}

/// Initialize a websocket and dispatch its asynchronous events.
/// Use `effect.map` to wrap events in the application's Lustre messages.
/// Paths are resolved relative to `document.URL`. The browser converts HTTP
/// and HTTPS URLs to WS and WSS respectively.
pub fn init(path: String) -> Effect(WebSocketEvent) {
  effect.from(fn(dispatch) {
    let initialized =
      path
      |> resolve_url
      |> result.map_error(InvalidUrl)
      |> result.try(fn(url) {
        do_init(
          url,
          fn(ws) { dispatch(OnOpen(ws)) },
          fn(message) {
            dispatch(case message {
              Ok(text) -> OnTextMessage(text)
              Error(message_type) -> OnUnsupportedMessageType(message_type)
            })
          },
          fn(code) { dispatch(OnClose(code)) },
        )
        |> result.map_error(SocketInitFailed)
      })

    case initialized {
      Ok(Nil) -> Nil
      Error(event) -> dispatch(event)
    }
  })
}

/// Send a text message over the web socket. This is asynchronous. There is no
/// expectation of a reply. See `init`. Only works on a Non-Closed socket.
/// Returns a `Effect(a)` that you must pass as second entry in the lustre `update` return.
pub fn send(ws: WebSocket, msg: String) -> Effect(a) {
  effect.from(fn(_) { do_send(ws, msg) })
}

@external(javascript, "./websocket_ffi.mjs", "resolveUrl")
fn resolve_url(path: String) -> Result(String, String)

@external(javascript, "./websocket_ffi.mjs", "initSocket")
fn do_init(
  url: String,
  on_open: fn(WebSocket) -> Nil,
  on_message: fn(Result(String, String)) -> Nil,
  on_close: fn(Int) -> Nil,
) -> Result(Nil, String)

@external(javascript, "./websocket_ffi.mjs", "sendOverSocket")
fn do_send(ws: WebSocket, msg: String) -> Nil
