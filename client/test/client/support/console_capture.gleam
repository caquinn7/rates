/// Captures console output during `run` and restores the console methods before
/// calling `cleanup`.
@external(javascript, "./console_capture_ffi.mjs", "capture")
pub fn capture(run: fn() -> Nil, cleanup: fn() -> Nil) -> String
