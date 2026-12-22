//// Root OTP supervision tree and production dependencies for the Rates server.
////
//// Tree structure:
////
//// ```text
//// ApplicationController (actor, traps exits, OTP parent of root supervisor)
//// └── Application root supervisor (RestForOne, intensity: 3, period: 60)
////     ├── ServiceRegistry (Permanent worker, named)
////     ├── CurrencySupervisor (RestForOne, AnySignificant)
////     │   ├── CurrencyStoreOwner (Temporary, significant)
////     │   └── CurrencySymbolCache (Permanent, named)
////     ├── KrakenSession (Permanent worker, timeout: 5000ms)
////     └── RuntimeSupervisor (OneForOne, intensity: 5, period: 60)
////         ├── OptionalFeedSupervisor (OneForAll)             [when feed enabled]
////         │   ├── FeedFactory (Permanent, intensity: 0, period: 1)
////         │   │   └── MarketFeedSupervisor (OneForAll, intensity: 3, period: 60)
////         │   │       ├── PairFactory (Permanent, intensity: 0, period: 1)
////         │   │       │   └── PairSupervisor (OneForOne, AnySignificant)
////         │   │       │       ├── Publisher (Temporary, significant)
////         │   │       │       └── Catalog (Temporary, significant)
////         │   │       └── FeedWorker (Permanent, owns named publisher store)
////         │   └── FeedLauncher (Transient worker)
////         └── Mist (Permanent supervisor via mist.start)
//// ```
////
//// Because OTP terminates children in reverse start order, shutdown stops Mist
//// first, then stops `FeedLauncher` and `FeedWorker` (deleting the publisher
//// store immediately), drains `PairFactory` while Kraken is still alive, and
//// finally stops Kraken, CurrencySupervisor, and ServiceRegistry.

import gleam/erlang/process.{type Pid}
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor.{type Supervisor, OneForOne, RestForOne}
import gleam/otp/supervision.{type ChildSpecification, Permanent}
import gleam/result
import gleam/string
import server/application/lifecycle.{type Application}
import server/application/service_registry.{type Registry, SharedServices}
import server/converter/rate_subscriber/factory.{type RateSubscriberFactory} as rate_subscriber_factory
import server/currencies/currency_repository.{type CurrencyRepository}
import server/currencies/currency_service
import server/env_config.{type EnvConfig}
import server/integrations/kraken/client.{type KrakenClient} as kraken_client
import server/integrations/kraken/price_store
import server/market_feed
import server/utils/logger.{type LoggerFactory}
import server/web/listener
import server/web/services.{Services}
import shared/client_log_level.{type Level}

const root_restart_intensity = 3

const root_restart_period_s = 60

const runtime_restart_intensity = 5

const runtime_restart_period_s = 60

const kraken_shutdown_timeout_ms = 5000

/// Runtime options and injectable service builders used by `start_with_options`.
@internal
pub type Options {
  Options(
    bind: String,
    port: Int,
    secret_key_base: String,
    cmc_api_key: String,
    logger_factory: LoggerFactory,
    client_log_level: Level,
    market_feed_enabled: Bool,
    on_mist_started: Option(fn(Pid, Int) -> Nil),
    currency_child: fn(currency_service.RegistryHooks) ->
      ChildSpecification(Supervisor),
    start_kraken: fn() -> actor.StartResult(KrakenClient),
    create_rate_subscriber_factory: fn(CurrencyRepository, KrakenClient) ->
      Result(RateSubscriberFactory, String),
    optional_feed_child: fn(market_feed.Names, KrakenClient) ->
      ChildSpecification(Supervisor),
  )
}

/// Starts the full Rates application supervision tree and blocks until either
/// `SIGTERM` triggers graceful shutdown or the root supervisor exits.
pub fn run(config: EnvConfig, logger_factory: LoggerFactory) -> Nil {
  let app_logger = logger.with_source(logger_factory, "application")
  let app = case start(config, logger_factory) {
    Ok(app) -> app
    Error(error) ->
      panic as {
        "Failed to start application supervision tree: "
        <> string.inspect(error)
      }
  }

  lifecycle.run(app, app_logger)
}

/// Starts the Rates application supervision tree with production dependencies.
fn start(
  config: EnvConfig,
  logger_factory: LoggerFactory,
) -> Result(Application, actor.StartError) {
  let options =
    Options(
      bind: "0.0.0.0",
      port: 8080,
      secret_key_base: config.secret_key_base,
      cmc_api_key: config.cmc_api_key,
      logger_factory:,
      client_log_level: config.client_log_level,
      market_feed_enabled: config.market_feed_enabled,
      on_mist_started: None,
      currency_child: currency_service.supervised(
        config.cmc_api_key,
        config.crypto_limit,
        config.supported_fiat_symbols,
        logger.with_source(logger_factory, "currency_service"),
        _,
      ),
      start_kraken: fn() {
        kraken_client.start(
          logger.with_source(logger_factory, "kraken"),
          price_store.new,
        )
      },
      create_rate_subscriber_factory: fn(currency_repository, kraken) {
        rate_subscriber_factory.from_dependencies(
          currency_repository.get_by_id,
          kraken,
          config.cmc_api_key,
          logger.with_source(logger_factory, "subscriber"),
        )
      },
      optional_feed_child: fn(feed_names, kraken) {
        market_feed.supervised_optional(
          feed_names,
          kraken,
          config.cmc_api_key,
          logger.with_source(logger_factory, "market_feed"),
          logger.with_source(logger_factory, "market_catalog"),
          config.market_catalog_cmc_refresh_interval_ms,
        )
      },
    )

  start_with_options(options)
}

/// Starts the root supervision tree with injectable options for integration
/// tests.
@internal
pub fn start_with_options(
  options: Options,
) -> Result(Application, actor.StartError) {
  let registry = service_registry.new()
  let feed_names = case options.market_feed_enabled {
    True -> Some(market_feed.new_names())
    False -> None
  }

  let currency_child =
    options.currency_child(
      currency_service.RegistryHooks(
        on_repository_ready: service_registry.register_repository(registry, _),
        get_repository: fn() { service_registry.get_repository(registry) },
        on_cache_ready: service_registry.register_symbol_cache(registry, _),
      ),
    )

  let kraken_child =
    supervision.worker(fn() {
      use started <- result.try(options.start_kraken())
      service_registry.register_kraken(registry, started.data)
      Ok(started)
    })
    |> supervision.restart(Permanent)
    |> supervision.timeout(kraken_shutdown_timeout_ms)

  let runtime_child =
    supervision.supervisor(fn() {
      start_runtime_supervisor(registry, feed_names, options)
    })

  // RestForOne rebuilds downstream children in order. Each service registers
  // its fresh handle before the supervisor starts the next child.
  static_supervisor.new(RestForOne)
  |> static_supervisor.restart_tolerance(
    intensity: root_restart_intensity,
    period: root_restart_period_s,
  )
  |> static_supervisor.add(service_registry.supervised(registry))
  |> static_supervisor.add(currency_child)
  |> static_supervisor.add(kraken_child)
  |> static_supervisor.add(runtime_child)
  |> lifecycle.start
}

fn start_runtime_supervisor(
  registry: Registry,
  feed_names: Option(market_feed.Names),
  options: Options,
) -> actor.StartResult(Supervisor) {
  use SharedServices(currency_repository:, currency_symbol_cache:, kraken:) <- result.try(
    service_registry.get_shared_services(registry)
    |> result.replace_error(actor.InitFailed(
      "Shared services unavailable during runtime startup",
    )),
  )

  use rate_subscriber_factory <- result.try(
    options.create_rate_subscriber_factory(currency_repository, kraken)
    |> result.map_error(actor.InitFailed),
  )

  let mist_child =
    supervision.supervisor(fn() {
      let services =
        Services(
          currency_repository:,
          currency_symbol_cache:,
          rate_subscriber_factory:,
          market_feed: option.map(feed_names, market_feed.lookup_feed),
          logger_factory: options.logger_factory,
        )

      listener.start(
        options.bind,
        options.port,
        options.secret_key_base,
        options.client_log_level,
        services,
        options.on_mist_started,
      )
    })

  let builder =
    static_supervisor.new(OneForOne)
    |> static_supervisor.restart_tolerance(
      intensity: runtime_restart_intensity,
      period: runtime_restart_period_s,
    )

  let builder = case feed_names {
    Some(feed_names) ->
      builder
      |> static_supervisor.add(options.optional_feed_child(feed_names, kraken))
    None -> builder
  }

  builder
  |> static_supervisor.add(mist_child)
  |> static_supervisor.start
}
