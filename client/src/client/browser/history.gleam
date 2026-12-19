/// Updates the current history entry's URL while preserving its state.
@external(javascript, "./history_ffi.mjs", "replaceUrl")
pub fn replace_url(url: String) -> Nil
