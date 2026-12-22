import gleam/list
import shared/client_log_level

pub fn configured_log_levels_parse_test() {
  assert client_log_level.parse("debug") == client_log_level.Debug
  assert client_log_level.parse(" INFO ") == client_log_level.Info
  assert client_log_level.parse("warning") == client_log_level.Warning
  assert client_log_level.parse("warn") == client_log_level.Warning
  assert client_log_level.parse("error") == client_log_level.Error
  assert client_log_level.parse("off") == client_log_level.Off
  assert client_log_level.parse("") == client_log_level.Warning
  assert client_log_level.parse("invalid") == client_log_level.Warning
}

pub fn canonical_log_level_names_round_trip_test() {
  list.each(
    [
      #(client_log_level.Debug, "debug"),
      #(client_log_level.Info, "info"),
      #(client_log_level.Warning, "warning"),
      #(client_log_level.Error, "error"),
      #(client_log_level.Off, "off"),
    ],
    fn(pair) {
      let #(level, name) = pair
      assert client_log_level.to_string(level) == name
      assert client_log_level.parse(name) == level
    },
  )
}
