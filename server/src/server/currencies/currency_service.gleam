import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor.{type Supervisor, AnySignificant, RestForOne}
import gleam/otp/supervision.{type ChildSpecification, Permanent, Temporary}
import gleam/result
import gleam/string
import server/currencies/currency_catalog_loader.{type LoadError}
import server/currencies/currency_repository.{type CurrencyRepository}
import server/currencies/currency_store
import server/currencies/currency_symbol_cache.{type CurrencySymbolCache}
import server/currencies/currency_symbol_cache/factory as currency_symbol_cache_factory
import server/integrations/coin_market_cap/client.{
  type CmcRequestError, type CmcResponse,
} as cmc_client
import server/integrations/coin_market_cap/cmc_crypto_currency.{
  type CmcCryptoCurrency,
}
import server/utils/logger.{type Logger}
import shared/currency.{type Currency}

const currency_fetch_timeout_ms = 10_000

// Leave headroom beyond the catalog fetch deadline for actor startup.
const store_init_timeout_ms = 15_000

// Leave one second for processing within the startup fetch deadline.
const cmc_catalog_timeout_ms = 9000

const cmc_symbol_lookup_timeout_ms = 3000

/// Hooks used by `supervised` to exchange fresh currency handles with the
/// application's service registry across restarts.
pub type RegistryHooks {
  RegistryHooks(
    on_repository_ready: fn(CurrencyRepository) -> Nil,
    get_repository: fn() -> Result(CurrencyRepository, Nil),
    on_cache_ready: fn(CurrencySymbolCache) -> Nil,
  )
}

/// Returns a `CurrencySupervisor` child specification (`RestForOne`,
/// `AnySignificant`) with:
/// 1. A `Temporary`, significant store-owner worker that creates and owns the
///    `CurrencyStore` ETS table in its own process and loads the startup catalog.
/// 2. A `Permanent`, named `CurrencySymbolCache` worker that restarts in place
///    without reloading the catalog or restarting downstream services.
///
/// If the store owner exits, `CurrencySupervisor` shuts down so the root
/// `RestForOne` supervisor rebuilds the runtime with a fresh store handle.
pub fn supervised(
  cmc_api_key: String,
  crypto_limit: Int,
  supported_fiat_symbols: List(String),
  logger: Logger,
  hooks: RegistryHooks,
) -> ChildSpecification(Supervisor) {
  let load_catalog =
    make_catalog_loader(cmc_api_key, crypto_limit, supported_fiat_symbols)
  let request_cryptos_by_symbol =
    make_symbol_requester(cmc_api_key, crypto_limit)

  let start_cache = fn(name, repository) {
    currency_symbol_cache_factory.start(
      name,
      repository,
      request_cryptos_by_symbol,
      log_cmc_error(logger, _),
    )
  }

  supervised_with_dependencies(load_catalog, start_cache, logger, hooks)
}

/// Builds `CurrencySupervisor` with injectable catalog loader and cache
/// starter for deterministic supervision tests.
@internal
pub fn supervised_with_dependencies(
  load_catalog: fn() -> Result(List(Currency), LoadError),
  start_cache: fn(currency_symbol_cache.Name, CurrencyRepository) ->
    actor.StartResult(CurrencySymbolCache),
  logger: Logger,
  hooks: RegistryHooks,
) -> ChildSpecification(Supervisor) {
  let cache_name = currency_symbol_cache.new_name()

  let store_child =
    supervision.worker(fn() {
      use started <- result.try(start_store(load_catalog, logger))
      hooks.on_repository_ready(started.data)
      Ok(started)
    })
    |> supervision.restart(Temporary)
    |> supervision.significant(True)

  let cache_child =
    supervision.worker(fn() {
      use repository <- result.try(
        hooks.get_repository()
        |> result.replace_error(actor.InitFailed(
          "Currency repository unavailable",
        )),
      )
      use started <- result.try(start_cache(cache_name, repository))
      hooks.on_cache_ready(started.data)
      Ok(started)
    })
    |> supervision.restart(Permanent)

  static_supervisor.new(RestForOne)
  |> static_supervisor.restart_tolerance(intensity: 3, period: 60)
  |> static_supervisor.auto_shutdown(AnySignificant)
  |> static_supervisor.add(store_child)
  |> static_supervisor.add(cache_child)
  |> static_supervisor.supervised
}

/// Starts a worker actor that creates and owns the `CurrencyStore` ETS table
/// and loads the startup currency catalog. The table is destroyed when the
/// worker exits.
fn start_store(
  load_catalog: fn() -> Result(List(Currency), LoadError),
  logger: Logger,
) -> actor.StartResult(CurrencyRepository) {
  actor.new_with_initialiser(store_init_timeout_ms, fn(_subject) {
    use store <- result.try(
      currency_store.new()
      |> result.map_error(fn(reason) {
        "Failed to create currency store: " <> reason
      }),
    )

    case load_catalog() {
      Ok(currencies) -> {
        let repository = currency_repository.new(store)
        repository.insert(currencies)
        log_currency_count(logger, list.length(currencies))

        store
        |> actor.initialised
        |> actor.returning(repository)
        |> Ok
      }
      Error(reason) -> {
        currency_store.delete(store)
        Error("Failed to load currency catalog: " <> string.inspect(reason))
      }
    }
  })
  |> actor.on_message(fn(store, _msg: Nil) { actor.continue(store) })
  |> actor.start
}

fn make_catalog_loader(
  cmc_api_key: String,
  crypto_limit: Int,
  supported_fiat_symbols: List(String),
) -> fn() -> Result(List(Currency), LoadError) {
  let crypto_limit = Some(crypto_limit)
  let request_crypto_catalog = fn() {
    cmc_client.get_crypto_currencies(
      cmc_api_key,
      crypto_limit,
      None,
      cmc_catalog_timeout_ms,
    )
  }
  let request_fiat_catalog = fn() {
    cmc_client.get_fiat_currencies(
      cmc_api_key,
      Some(100),
      cmc_catalog_timeout_ms,
    )
  }

  fn() {
    currency_catalog_loader.get_currencies(
      supported_fiat_symbols,
      request_crypto_catalog,
      request_fiat_catalog,
      currency_fetch_timeout_ms,
    )
  }
}

fn make_symbol_requester(
  cmc_api_key: String,
  crypto_limit: Int,
) -> fn(Option(String)) ->
  Result(CmcResponse(List(CmcCryptoCurrency)), CmcRequestError) {
  cmc_client.get_crypto_currencies(
    cmc_api_key,
    Some(crypto_limit),
    _,
    cmc_symbol_lookup_timeout_ms,
  )
}

fn log_cmc_error(logger: Logger, err) -> Nil {
  logger
  |> logger.with("error", string.inspect(err))
  |> logger.error("Error getting cryptos from CMC")
}

fn log_currency_count(logger: Logger, count: Int) -> Nil {
  logger
  |> logger.with("count", int.to_string(count))
  |> logger.info("fetched currencies from cmc")
}
