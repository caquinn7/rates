//// Shared browser stubs and effect helpers for client tests. Call the fixture
//// helpers inside the callback passed to `with_browser` or `with_browser_async`.

import client/browser/websocket.{type WebSocket}
import gleam/javascript/promise.{type Promise}

/// Runs a synchronous test with isolated `window`, `document`, `history`, and
/// `WebSocket` stubs. Restores the previous globals when `run` returns or throws.
@external(javascript, "./browser_fixture_ffi.mjs", "withBrowser")
pub fn with_browser(run: fn() -> Nil) -> Nil

/// Returns the active test URL's `state` query parameter, or an empty string
/// when it is absent.
@external(javascript, "./browser_fixture_ffi.mjs", "encodedState")
pub fn encoded_state() -> String

/// Returns the last text written to the clipboard stub, or an empty string
/// before the first write. Writes stay pending until finished with `finish_copy`.
@external(javascript, "./browser_fixture_ffi.mjs", "copiedText")
pub fn copied_text() -> String

/// Returns the current page URL.
@external(javascript, "./browser_fixture_ffi.mjs", "pageUrl")
pub fn page_url() -> String

/// Returns the number of `history.replaceState` calls in the current scope.
@external(javascript, "./browser_fixture_ffi.mjs", "urlWriteCount")
pub fn url_write_count() -> Int

/// Returns the current browser history state as JSON, or an empty string
/// if the state is undefined.
@external(javascript, "./browser_fixture_ffi.mjs", "historyState")
pub fn history_state() -> String

/// Sets the current page URL without recording a history write.
@external(javascript, "./browser_fixture_ffi.mjs", "setPageUrl")
pub fn set_page_url(url: String) -> Nil

/// Returns a WebSocket stub whose `send` method records outgoing messages.
@external(javascript, "./browser_fixture_ffi.mjs", "socket")
pub fn socket() -> WebSocket

/// Queues a message dispatched by an effect for later delivery.
/// Use the same message type for `record_message` and `take_messages` within
/// each fixture scope.
@external(javascript, "./browser_fixture_ffi.mjs", "recordMessage")
pub fn record_message(message: msg) -> Nil

/// Returns queued messages in dispatch order and clears the message queue.
/// The result's message type must match the type passed to `record_message`.
@external(javascript, "./browser_fixture_ffi.mjs", "takeMessages")
pub fn take_messages() -> List(msg)

/// Captures the message of a Gleam panic or let assertion, rethrowing other
/// JavaScript errors.
@external(javascript, "./browser_fixture_ffi.mjs", "capturePanic")
pub fn capture_panic(run: fn() -> a) -> Result(String, Nil)

/// Returns recorded outgoing WebSocket messages in send order without clearing them.
@external(javascript, "./browser_fixture_ffi.mjs", "sentMessages")
pub fn sent_messages() -> List(String)

/// Returns the URLs of WebSocket stubs created by the browser in creation order.
@external(javascript, "./browser_fixture_ffi.mjs", "socketUrls")
pub fn socket_urls() -> List(String)

/// Makes subsequent calls to the WebSocket constructor throw a DOM exception.
@external(javascript, "./browser_fixture_ffi.mjs", "setSocketConstructorError")
pub fn set_socket_constructor_error(name: String, message: String) -> Nil

/// Fires the open callback on the most recently created WebSocket stub.
@external(javascript, "./browser_fixture_ffi.mjs", "openSocket")
pub fn open_socket() -> Nil

/// Fires the close callback on the most recently created WebSocket stub.
@external(javascript, "./browser_fixture_ffi.mjs", "closeSocket")
pub fn close_socket(code: Int) -> Nil

/// Delivers a text frame to the most recently created WebSocket stub.
@external(javascript, "./browser_fixture_ffi.mjs", "receiveTextMessage")
pub fn receive_text_message(text: String) -> Nil

/// Delivers a Blob and an ArrayBuffer to the most recently created WebSocket stub.
@external(javascript, "./browser_fixture_ffi.mjs", "receiveBinaryMessages")
pub fn receive_binary_messages() -> Nil

/// Returns the number of pending one-shot timeouts, excluding intervals.
@external(javascript, "./browser_fixture_ffi.mjs", "pendingTimerCount")
pub fn pending_timer_count() -> Int

/// Advances the fake clock by `milliseconds`, firing all due timers in order.
/// Use `take_messages` afterward to retrieve any messages queued by the callbacks.
@external(javascript, "./browser_fixture_ffi.mjs", "advanceTime")
pub fn advance_time(milliseconds: Int) -> Nil

/// Sets the random value used by subsequent calls to `float.random`.
/// The original function is restored when the browser scope ends.
@external(javascript, "./browser_fixture_ffi.mjs", "setRandom")
pub fn set_random(value: Float) -> Nil

/// Runs an asynchronous test with isolated browser globals and deferred fetches.
@external(javascript, "./browser_fixture_ffi.mjs", "withBrowserAsync")
pub fn with_browser_async(run: fn() -> Promise(Nil)) -> Promise(Nil)

/// Returns request IDs, methods, and URLs in dispatch order.
@external(javascript, "./browser_fixture_ffi.mjs", "requests")
pub fn requests() -> List(#(Int, String, String))

/// Completes a pending HTTP request with a response.
@external(javascript, "./browser_fixture_ffi.mjs", "completeRequest")
pub fn complete_request(
  id: Int,
  status: Int,
  content_type: String,
  body: String,
) -> Nil

/// Rejects a pending HTTP request as a network failure.
@external(javascript, "./browser_fixture_ffi.mjs", "rejectRequest")
pub fn reject_request(id: Int) -> Nil

/// All attempted writes in request order, including failed and pending writes.
@external(javascript, "./browser_fixture_ffi.mjs", "clipboardWrites")
pub fn clipboard_writes() -> List(#(Int, String))

/// Resolves the pending clipboard write with the given ID when `success` is
/// `True`, or rejects it with a permission error when `False`. Throws if the
/// ID from `clipboard_writes` is unknown or the write has already finished.
@external(javascript, "./browser_fixture_ffi.mjs", "finishCopy")
pub fn finish_copy(id: Int, success: Bool) -> Nil
