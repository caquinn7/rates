import dot_env/env
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import shared/client_log_level.{type Level, Warning}

pub type EnvConfig {
  EnvConfig(
    secret_key_base: String,
    cmc_api_key: String,
    crypto_limit: Int,
    supported_fiat_symbols: List(String),
    log_level: String,
    client_log_level: Level,
    market_feed_enabled: Bool,
    market_catalog_cmc_refresh_interval_ms: Option(Int),
  )
}

pub fn load() -> Result(EnvConfig, String) {
  load_with(env.get_string)
}

pub fn load_with(
  get: fn(String) -> Result(String, String),
) -> Result(EnvConfig, String) {
  use secret_key_base <- result.try(required(get, "SECRET_KEY_BASE"))
  use cmc_api_key <- result.try(required(get, "COIN_MARKET_CAP_API_KEY"))

  let crypto_limit =
    get("CRYPTO_LIMIT")
    |> result.replace_error(Nil)
    |> result.try(int.parse)
    |> result.unwrap(100)

  use supported_fiat_symbols <- result.try(
    get("SUPPORTED_FIAT_SYMBOLS")
    |> result.unwrap("USD")
    |> parse_fiat_symbols,
  )

  let log_level = result.unwrap(get("LOG_LEVEL"), "info")
  let client_log_level =
    get("CLIENT_LOG_LEVEL")
    |> result.map(client_log_level.parse)
    |> result.unwrap(Warning)

  use market_feed_enabled <- result.try(
    get("MARKET_FEED_ENABLED")
    |> result.unwrap("false")
    |> parse_market_feed_enabled,
  )
  use market_catalog_cmc_refresh_interval_ms <- result.try(
    case get("MARKET_CATALOG_CMC_REFRESH_INTERVAL_MS") {
      Ok(value) ->
        value
        |> parse_market_refresh_interval
        |> result.map(Some)
      Error(_) -> Ok(None)
    },
  )

  Ok(EnvConfig(
    secret_key_base:,
    cmc_api_key:,
    crypto_limit:,
    supported_fiat_symbols:,
    log_level:,
    client_log_level:,
    market_feed_enabled:,
    market_catalog_cmc_refresh_interval_ms:,
  ))
}

fn required(
  get: fn(String) -> Result(String, error),
  key: String,
) -> Result(String, String) {
  let value = result.unwrap(get(key), "")
  case string.trim(value) {
    "" -> Error(key <> " is required")
    _ -> Ok(value)
  }
}

fn parse_fiat_symbols(value: String) -> Result(List(String), String) {
  let symbols =
    value
    |> string.split(",")
    |> list.map(string.trim)
    |> list.filter(fn(symbol) { !string.is_empty(symbol) })

  case symbols {
    [] -> Error("SUPPORTED_FIAT_SYMBOLS must contain at least one symbol")
    _ -> Ok(symbols)
  }
}

fn parse_market_feed_enabled(value: String) -> Result(Bool, String) {
  let value =
    value
    |> string.trim
    |> string.lowercase

  case value {
    "true" -> Ok(True)
    "false" -> Ok(False)
    _ -> Error("MARKET_FEED_ENABLED must be true or false")
  }
}

fn parse_market_refresh_interval(value: String) -> Result(Int, String) {
  case int.parse(string.trim(value)) {
    Ok(interval) if interval > 0 -> Ok(interval)
    _ ->
      Error("MARKET_CATALOG_CMC_REFRESH_INTERVAL_MS must be a positive integer")
  }
}
