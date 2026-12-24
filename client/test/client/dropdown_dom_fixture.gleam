//// Native DOM event and observation helpers in an isolated Node worker.

import gleam/javascript/promise.{type Promise}

/// Starts a fresh Node worker, passing the scenario name as worker data.
/// After installing browser globals, the worker dynamically imports
/// `dropdown_interaction_test` and calls the exported function by that name.
/// Each scenario calls `start()`, which invokes `client.main()` to create
/// its own Lustre runtime via `lustre.start`.
@external(javascript, "./dropdown_dom_fixture_ffi.mjs", "run")
pub fn run(scenario: String) -> Promise(Nil)

@external(javascript, "./dropdown_dom_fixture_ffi.mjs", "setPageData")
pub fn set_page_data(json: String) -> Nil

/// Drains microtasks and pending animation frames without advancing app timers.
@external(javascript, "./dropdown_dom_fixture_ffi.mjs", "flush")
pub fn flush() -> Promise(Nil)

@external(javascript, "./dropdown_dom_fixture_ffi.mjs", "click")
pub fn click(selector: String) -> Nil

@external(javascript, "./dropdown_dom_fixture_ffi.mjs", "input")
pub fn input(selector: String, value: String) -> Nil

@external(javascript, "./dropdown_dom_fixture_ffi.mjs", "keydown")
pub fn keydown(selector: String, key: String) -> Nil

@external(javascript, "./dropdown_dom_fixture_ffi.mjs", "visibleSelectors")
pub fn visible_selectors() -> List(String)

/// The active filter input's selector ID, or an empty string otherwise.
@external(javascript, "./dropdown_dom_fixture_ffi.mjs", "activeSelector")
pub fn active_selector() -> String

@external(javascript, "./dropdown_dom_fixture_ffi.mjs", "value")
pub fn value(selector: String) -> String

@external(javascript, "./dropdown_dom_fixture_ffi.mjs", "texts")
pub fn texts(selector: String) -> List(String)

/// Each focus call's selector ID and whether its target was a visible filter.
@external(javascript, "./dropdown_dom_fixture_ffi.mjs", "focusTargets")
pub fn focus_targets() -> List(#(String, Bool))

/// Each scroll call's selector ID, target text and whether its target was a
/// highlighted option in an open dropdown.
@external(javascript, "./dropdown_dom_fixture_ffi.mjs", "scrollTargets")
pub fn scroll_targets() -> List(#(String, String, Bool))

@external(javascript, "./dropdown_dom_fixture_ffi.mjs", "clearTargets")
pub fn clear_targets() -> Nil
