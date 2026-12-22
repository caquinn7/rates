/// Severity threshold for client console messages.
pub type Level {
  Debug
  Info
  Warning
  Error
  Off
}

/// Change the threshold for subsequent messages.
pub fn set_level(level: Level) -> Nil {
  set_threshold(case level {
    Debug -> 0
    Info -> 1
    Warning -> 2
    Error -> 3
    Off -> 4
  })
}

@external(javascript, "./logger_ffi.mjs", "setThreshold")
fn set_threshold(level: Int) -> Nil

/// Log a debug message.
@external(javascript, "./logger_ffi.mjs", "debug")
pub fn debug(message: String) -> Nil

/// Log an informational message.
@external(javascript, "./logger_ffi.mjs", "info")
pub fn info(message: String) -> Nil

/// Log a warning.
@external(javascript, "./logger_ffi.mjs", "warning")
pub fn warning(message: String) -> Nil

/// Log an error.
@external(javascript, "./logger_ffi.mjs", "error")
pub fn error(message: String) -> Nil
