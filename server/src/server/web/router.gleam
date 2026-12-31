import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/list
import gleam/result
import mist
import server/currencies/currency_repository.{type CurrencyRepository}
import server/currencies/currency_symbol_cache.{type CurrencySymbolCache}
import server/utils/logger
import server/web/routes/converter_websocket
import server/web/routes/currencies
import server/web/routes/home
import server/web/routes/market_websocket
import server/web/services.{type Services}
import shared/client_log_level.{type Level}
import shared/converter_url
import wisp
import wisp/wisp_mist

/// Runtime configuration used by the web router.
pub type Config {
  Config(
    /// Secret key base supplied to Wisp.
    secret_key_base: String,
    /// Minimum log level for client console messages.
    client_log_level: Level,
  )
}

/// Routes `/ws/converter` and `/ws/market` directly to their Mist WebSocket
/// handlers. All other requests pass through the Wisp HTTP middleware and router.
pub fn route_request(
  req: request.Request(mist.Connection),
  config: Config,
  services: Services,
) -> response.Response(mist.ResponseData) {
  case request.path_segments(req) {
    ["ws", "converter"] ->
      converter_websocket.handle(
        req,
        services.rate_subscriber_factory,
        logger.with_source(services.logger_factory, "converter_websocket"),
      )
    ["ws", "market"] ->
      market_websocket.handle(
        req,
        services.market_feed,
        logger.with_source(services.logger_factory, "market_websocket"),
      )
    _ -> handle_http_request(req, config, services)
  }
}

fn handle_http_request(
  req: request.Request(mist.Connection),
  config: Config,
  services: Services,
) -> response.Response(mist.ResponseData) {
  let handler =
    wisp_mist.handler(
      route_http_request(
        _,
        services.currency_repository,
        services.currency_symbol_cache,
        config.client_log_level,
      ),
      config.secret_key_base,
    )

  handler(req)
}

fn route_http_request(
  req: wisp.Request,
  currency_repository: CurrencyRepository,
  currency_symbol_cache: CurrencySymbolCache,
  client_log_level: Level,
) -> wisp.Response {
  use req <- middleware(req)
  case wisp.path_segments(req) {
    [] -> {
      use <- wisp.require_method(req, http.Get)
      let saved_converters =
        req
        |> wisp.get_query
        |> list.key_find("state")
        |> result.unwrap("")
        |> converter_url.decode
        |> result.unwrap([])
      home.get(
        currency_repository.get_all(),
        saved_converters,
        client_log_level,
      )
    }

    ["api", "currencies"] -> {
      use <- wisp.require_method(req, http.Get)
      currencies.get(req, currency_symbol_cache)
    }

    _ -> wisp.not_found()
  }
}

fn middleware(
  req: wisp.Request,
  handle_request: fn(wisp.Request) -> wisp.Response,
) -> wisp.Response {
  let req = wisp.method_override(req)
  use <- wisp.log_request(req)
  use <- wisp.rescue_crashes
  use req <- wisp.handle_head(req)
  use <- wisp.serve_static(req, under: "/static", from: get_static_directory())
  handle_request(req)
}

fn get_static_directory() -> String {
  let assert Ok(priv_directory) = wisp.priv_directory("server")
  priv_directory <> "/static"
}
