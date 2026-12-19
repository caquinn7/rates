import lustre/effect.{type Effect}

/// A handle to the browser's native WebSocket connection.
/// Received in `OnOpen` and used with `send` while the connection is open.
pub type WebSocket

pub type WebSocketEvent {
  InvalidUrl
  OnOpen(WebSocket)
  OnTextMessage(String)
  OnUnsupportedMessageType
  OnClose(code: Int)
}

/// Initialize a websocket and dispatch its asynchronous events.
/// Use `effect.map` to wrap events in the application's Lustre messages.
/// Paths are resolved relative to `document.URL`. The browser converts HTTP
/// and HTTPS URLs to WS and WSS respectively.
pub fn init(path: String) -> Effect(WebSocketEvent) {
  effect.from(fn(dispatch) {
    case resolve_url(path) {
      Ok(url) ->
        do_init(
          url,
          fn(ws) { dispatch(OnOpen(ws)) },
          fn(message) {
            dispatch(case message {
              Ok(text) -> OnTextMessage(text)
              Error(Nil) -> OnUnsupportedMessageType
            })
          },
          fn(code) { dispatch(OnClose(code)) },
        )

      Error(Nil) -> dispatch(InvalidUrl)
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
fn resolve_url(path: String) -> Result(String, Nil)

@external(javascript, "./websocket_ffi.mjs", "initSocket")
fn do_init(
  url: String,
  on_open: fn(WebSocket) -> Nil,
  on_message: fn(Result(String, Nil)) -> Nil,
  on_close: fn(Int) -> Nil,
) -> Nil

@external(javascript, "./websocket_ffi.mjs", "sendOverSocket")
fn do_send(ws: WebSocket, msg: String) -> Nil
