/// Schedules `func` to run once after `delay_ms` milliseconds and returns
/// the browser's timer ID.
@external(javascript, "./window_ffi.mjs", "setTimeout")
pub fn set_timeout(func: fn() -> Nil, delay_ms: Int) -> Int

/// Returns the current URL with the query parameter `key` set to `value`.
/// Leaves the browser's location and history unchanged.
@external(javascript, "./window_ffi.mjs", "getUrlWithUpdatedQueryParam")
pub fn get_url_with_updated_query_param(key: String, value: String) -> String

/// Returns the current time in milliseconds since the Unix epoch.
@external(javascript, "./window_ffi.mjs", "now")
pub fn now() -> Int

/// Schedules `tick` to run every second with the current Unix time in
/// milliseconds. Each call starts an independent timer.
@external(javascript, "./window_ffi.mjs", "startClock")
pub fn start_clock(tick: fn(Int) -> Nil) -> Nil

/// Attempts to write `text` to the clipboard. Calls `on_complete` with `True` on
/// success or `False` if the write fails or the Clipboard API is unavailable.
@external(javascript, "./window_ffi.mjs", "copy")
pub fn copy(text: String, on_complete: fn(Bool) -> Nil) -> Nil

/// Reads the appearance resolved by the page before the first paint.
@external(javascript, "./window_ffi.mjs", "readTheme")
pub fn read_theme() -> String

/// Applies the appearance immediately and attempts to persist the preference.
@external(javascript, "./window_ffi.mjs", "applyTheme")
pub fn apply_theme(preference: String) -> Nil

/// Returns whether the device supports touch input.
@external(javascript, "./window_ffi.mjs", "supportsTouch")
pub fn supports_touch() -> Bool
