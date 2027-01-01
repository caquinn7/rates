//// Native DOM event and observation helpers in an isolated Node worker.
////
//// Single-element helpers use the first match for a CSS selector and throw
//// if no element matches. After dispatching events, await `flush` before
//// checking changes that depend on a render.

import client
import client/support/browser_fixture
import gleam/javascript/promise.{type Promise}
import gleam/json
import shared/page_data.{type PageData}
import shared/rates/rate_response.{type RateResponse}
import shared/subscriptions/subscription_id
import shared/subscriptions/websocket_response.{SubscriptionUpdate}

/// Runs the public function named by `export_name` in a fresh Node worker
/// with browser globals installed. The compiled module path is relative to
/// this fixture. The promise rejects if the scenario fails or times out.
@external(javascript, "./dom_fixture_ffi.mjs", "run")
pub fn run(module_path: String, export_name: String) -> Promise(Nil)

/// Sets the JSON in `#model` that `client.main` reads at startup.
@external(javascript, "./dom_fixture_ffi.mjs", "setPageData")
pub fn set_page_data(json: String) -> Nil

/// Drains microtasks and pending animation frames without advancing app timers.
@external(javascript, "./dom_fixture_ffi.mjs", "flush")
pub fn flush() -> Promise(Nil)

/// Makes the browser report a touch-capable device for this scenario.
@external(javascript, "./dom_fixture_ffi.mjs", "enableTouch")
pub fn enable_touch() -> Nil

/// Clicks the element using its native HTML click behavior. For other
/// elements, such as SVG icons, dispatches a bubbling click event.
@external(javascript, "./dom_fixture_ffi.mjs", "click")
pub fn click(selector: String) -> Nil

/// Sets the element's value and dispatches a bubbling `input` event.
@external(javascript, "./dom_fixture_ffi.mjs", "input")
pub fn input(selector: String, value: String) -> Nil

/// Dispatches a bubbling `keydown` event with the given `key` value.
@external(javascript, "./dom_fixture_ffi.mjs", "keydown")
pub fn keydown(selector: String, key: String) -> Nil

/// Returns the IDs of currency selectors whose dropdowns lack the `hidden`
/// attribute, in document order.
@external(javascript, "./dom_fixture_ffi.mjs", "visibleSelectors")
pub fn visible_selectors() -> List(String)

/// Returns the currency selector ID of the focused filter input, or an
/// empty string if no filter has focus.
@external(javascript, "./dom_fixture_ffi.mjs", "activeSelector")
pub fn active_selector() -> String

/// Returns the current value of the selected form control.
@external(javascript, "./dom_fixture_ffi.mjs", "value")
pub fn value(selector: String) -> String

/// Returns the trimmed text content of every matching element in document
/// order, or an empty list if nothing matches.
@external(javascript, "./dom_fixture_ffi.mjs", "texts")
pub fn texts(selector: String) -> List(String)

/// Returns recorded focus calls in order. Each pair contains the currency
/// selector ID and whether the target was a filter in an open dropdown.
@external(javascript, "./dom_fixture_ffi.mjs", "focusTargets")
pub fn focus_targets() -> List(#(String, Bool))

/// Returns recorded `scrollIntoView` calls in order. Each entry contains the
/// currency selector ID, trimmed target text and whether the target was the
/// highlighted option in an open dropdown.
@external(javascript, "./dom_fixture_ffi.mjs", "scrollTargets")
pub fn scroll_targets() -> List(#(String, String, Bool))

/// Clears the recorded focus and scroll calls.
@external(javascript, "./dom_fixture_ffi.mjs", "clearTargets")
pub fn clear_targets() -> Nil

/// Starts the application with the supplied page data and waits for the
/// initial render, leaving the WebSocket in the connecting state.
pub fn start(data: PageData) -> Promise(Nil) {
  data
  |> page_data.encode
  |> json.to_string
  |> set_page_data
  client.main()
  flush()
}

/// Starts the application, opens the simulated WebSocket and waits for
/// the resulting render updates.
pub fn connect(data: PageData) -> Promise(Nil) {
  use _ <- promise.await(start(data))
  browser_fixture.open_socket()
  flush()
}

/// Delivers a rate update for subscription `id` through the simulated
/// WebSocket and waits for the resulting render updates.
pub fn receive(id: String, response: RateResponse) -> Promise(Nil) {
  SubscriptionUpdate(subscription_id.from_string_unsafe(id), response)
  |> websocket_response.encode
  |> json.to_string
  |> browser_fixture.receive_text_message
  flush()
}

/// Advances the simulated clock by `ms` milliseconds, runs due timers and
/// waits for the resulting render updates.
pub fn advance(ms: Int) -> Promise(Nil) {
  browser_fixture.advance_time(ms)
  flush()
}

/// Requests focus for the selected element.
@external(javascript, "./dom_fixture_ffi.mjs", "focus")
pub fn focus(selector: String) -> Nil

/// Removes focus from the selected element if it has focus.
@external(javascript, "./dom_fixture_ffi.mjs", "blur")
pub fn blur(selector: String) -> Nil

/// Returns the current checked state of a checkbox or radio button.
@external(javascript, "./dom_fixture_ffi.mjs", "checked")
pub fn checked(selector: String) -> Bool

/// Returns the selected form control's `disabled` property.
@external(javascript, "./dom_fixture_ffi.mjs", "disabled")
pub fn disabled(selector: String) -> Bool

/// Returns the named attribute's value, or an empty string if absent.
@external(javascript, "./dom_fixture_ffi.mjs", "attribute")
pub fn attribute(selector: String, name: String) -> String

/// Returns the inline CSS property value, or an empty string if the
/// property is unset. Computed styles are excluded.
@external(javascript, "./dom_fixture_ffi.mjs", "style")
pub fn style(selector: String, name: String) -> String

/// Returns whether the element selected by `selector` matches the CSS `pattern`.
@external(javascript, "./dom_fixture_ffi.mjs", "matches")
pub fn matches(selector: String, pattern: String) -> Bool

/// Stubs the element's `getBoundingClientRect()` to return the supplied
/// top and bottom coordinates in pixels relative to the viewport.
@external(javascript, "./dom_fixture_ffi.mjs", "setRect")
pub fn set_rect(selector: String, top: Int, bottom: Int) -> Nil

/// Creates or updates the simulated visual viewport with the given top
/// offset and height in pixels, then calls its resize listeners. Call this
/// before opening a dropdown to let it register a listener.
@external(javascript, "./dom_fixture_ffi.mjs", "resizeViewport")
pub fn resize_viewport(offset: Int, height: Int) -> Nil

/// Returns the number of active resize listeners on the visual viewport.
@external(javascript, "./dom_fixture_ffi.mjs", "resizeListeners")
pub fn resize_listeners() -> Int

/// Sets the element's vertical scroll offset in pixels.
@external(javascript, "./dom_fixture_ffi.mjs", "setScrollTop")
pub fn set_scroll_top(selector: String, top: Int) -> Nil

/// Returns the element's vertical scroll offset in pixels.
@external(javascript, "./dom_fixture_ffi.mjs", "scrollTop")
pub fn scroll_top(selector: String) -> Int
