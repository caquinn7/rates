import gleam/string

/// Severity threshold for client console messages.
pub type Level {
  Debug
  Info
  Warning
  Error
  Off
}

/// Parses a configured level, using Warning for unrecognized values.
pub fn parse(value: String) -> Level {
  case string.lowercase(string.trim(value)) {
    "debug" -> Debug
    "info" -> Info
    "error" -> Error
    "off" -> Off
    _ -> Warning
  }
}

/// Returns the canonical name used in configuration and page data.
pub fn to_string(level: Level) -> String {
  case level {
    Debug -> "debug"
    Info -> "info"
    Warning -> "warning"
    Error -> "error"
    Off -> "off"
  }
}
