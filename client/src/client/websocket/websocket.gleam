import lustre/effect.{type Effect}

pub type WebSocket

pub type WebSocketEvent {
  InvalidUrl
  OnOpen(WebSocket)
  OnTextMessage(String)
  OnUnsupportedMessageType
  OnClose(code: Int)
}

/// Initialize a websocket and wrap its asynchronous events in Lustre messages.
/// Paths are resolved relative to `document.URL`. The browser converts HTTP
/// and HTTPS URLs to WS and WSS respectively.
pub fn init(path: String, wrapper: fn(WebSocketEvent) -> a) -> Effect(a) {
  effect.from(fn(dispatch) {
    case resolve_url(path) {
      Ok(url) ->
        do_init(
          url,
          fn(ws) { dispatch(wrapper(OnOpen(ws))) },
          fn(message) {
            dispatch(
              wrapper(case message {
                Ok(text) -> OnTextMessage(text)
                Error(Nil) -> OnUnsupportedMessageType
              }),
            )
          },
          fn(code) { dispatch(wrapper(OnClose(code))) },
        )

      _ -> dispatch(wrapper(InvalidUrl))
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
