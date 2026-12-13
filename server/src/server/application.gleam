//// Root OTP supervision tree and lifecycle management for the Rates server.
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
////         ├── FeedRegistry (Permanent worker)                [when feed enabled]
////         ├── OptionalFeedSupervisor (OneForOne)             [when feed enabled]
////         │   ├── FeedFactory (Temporary supervisor_child)
////         │   │   └── MarketFeedSupervisor (intensity: 3, period: 60)
////         │   │       └── FeedWorker (Permanent, timeout: 12_000ms)
////         │   │           └── PairSupervisor (OneForOne, AnySignificant)
////         │   │               ├── Publisher (Temporary, significant)
////         │   │               └── Catalog (Temporary, significant)
////         │   └── FeedBootstrap (Transient worker)
////         └── Mist (Permanent supervisor via mist.start)
//// ```
////
//// Because OTP terminates children in reverse start order, shutdown stops Mist
//// first, then drains the market feed while Kraken is still alive, then stops
//// FeedRegistry, Kraken, CurrencySupervisor, and ServiceRegistry.

import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process.{type Name, type Pid, type Subject}
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor.{type Supervisor, OneForOne, RestForOne}
import gleam/otp/supervision.{type ChildSpecification, Permanent}
import gleam/result
import gleam/string
import mist
import server/currencies/currency_repository.{type CurrencyRepository}
import server/currencies/currency_service
import server/currencies/currency_symbol_cache.{type CurrencySymbolCache}
import server/env_config.{type EnvConfig}
import server/integrations/kraken/client.{type KrakenClient} as kraken_client
import server/integrations/kraken/price_store
import server/market_feed
import server/rates/subscriber_factory.{type SubscriberFactory}
import server/services.{Services}
import server/utils/logger.{type LoggerFactory}
import server/web/router

const root_restart_intensity = 3

const root_restart_period_s = 60

const runtime_restart_intensity = 5

const runtime_restart_period_s = 60

const kraken_shutdown_timeout_ms = 5000

const controller_init_timeout_ms = 35_000

const default_shutdown_wait_ms = 20_000

/// Opaque handle to a running Rates application, holding the root supervisor
/// PID and its controller actor subject for orderly shutdown.
pub opaque type Application {
  Application(root_pid: Pid, controller: Subject(ControllerMessage))
}

/// Runtime options and injectable service builders used by `start_with_options`.
@internal
pub type Options {
  Options(
    bind: String,
    port: Int,
    secret_key_base: String,
    cmc_api_key: String,
    logger_factory: LoggerFactory,
    market_feed_enabled: Bool,
    on_mist_started: Option(fn(Pid, Int) -> Nil),
    currency_child: fn(currency_service.RegistryHooks) ->
      ChildSpecification(Supervisor),
    start_kraken: fn() -> actor.StartResult(KrakenClient),
    create_subscriber_factory: fn(CurrencyRepository, KrakenClient) ->
      Result(SubscriberFactory, String),
    optional_feed_child: fn(market_feed.Names, KrakenClient) ->
      ChildSpecification(Supervisor),
  )
}

type ControllerState {
  ControllerState(root_pid: Pid)
}

type ControllerMessage {
  Stop(reply: Subject(Nil))
  TrappedExit(process.ExitMessage)
}

type RegistryState {
  RegistryState(
    currency_repository: Option(CurrencyRepository),
    currency_symbol_cache: Option(CurrencySymbolCache),
    kraken_client: Option(KrakenClient),
  )
}

type RegistryMessage {
  SetCurrencyRepository(CurrencyRepository, Subject(Nil))
  GetCurrencyRepository(Subject(Result(CurrencyRepository, Nil)))
  SetCurrencySymbolCache(CurrencySymbolCache, Subject(Nil))
  SetKrakenClient(KrakenClient, Subject(Nil))
  GetSharedServices(
    Subject(
      Result(#(CurrencyRepository, CurrencySymbolCache, KrakenClient), Nil),
    ),
  )
}

@internal
pub type SignalHandlerId

type RunEvent {
  RootExited(process.Down)
  ShutdownSignal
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

  let root_monitor = process.monitor(app.root_pid)
  // Unlink the controller after monitoring so an unexpected root supervisor
  // exit notifies us via the monitor and runs clean error logging + stop_vm(1).
  case process.subject_owner(app.controller) {
    Ok(controller_pid) -> process.unlink(controller_pid)
    Error(Nil) -> Nil
  }
  let signal_subject = process.new_subject()
  let signal_handler =
    install_sigterm_handler(fn() { process.send(signal_subject, Nil) })

  let selector =
    process.new_selector()
    |> process.select_specific_monitor(root_monitor, RootExited)
    |> process.select_map(signal_subject, fn(_) { ShutdownSignal })

  let event = process.selector_receive_forever(selector)
  process.demonitor_process(root_monitor)
  case signal_handler {
    Ok(id) -> uninstall_sigterm_handler(id)
    Error(_) -> Nil
  }

  case event {
    ShutdownSignal -> {
      app_logger
      |> logger.info("Received SIGTERM; shutting down server")

      stop(app)
      let _ = stop_vm(0)
      Nil
    }
    RootExited(down) -> {
      app_logger
      |> logger.with("reason", string.inspect(down.reason))
      |> logger.error("Application root supervisor exited")

      let _ = stop_vm(1)
      Nil
    }
  }
}

/// Starts the Rates application supervision tree with production dependencies.
pub fn start(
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
      create_subscriber_factory: fn(currency_repository, kraken) {
        subscriber_factory.from_dependencies(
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
  let registry_name = process.new_name("application_service_registry")
  let feed_names = case options.market_feed_enabled {
    True -> Some(market_feed.new_names())
    False -> None
  }

  let registry_child =
    supervision.worker(fn() { start_service_registry(registry_name) })
    |> supervision.restart(Permanent)

  let currency_hooks =
    currency_service.RegistryHooks(
      on_repository_ready: fn(repository) {
        let registry = process.named_subject(registry_name)
        process.call(registry, 5000, SetCurrencyRepository(repository, _))
      },
      get_repository: fn() {
        let registry = process.named_subject(registry_name)
        process.call(registry, 5000, GetCurrencyRepository)
      },
      on_cache_ready: fn(cache) {
        let registry = process.named_subject(registry_name)
        process.call(registry, 5000, SetCurrencySymbolCache(cache, _))
      },
    )

  let currency_child = options.currency_child(currency_hooks)

  let kraken_child =
    supervision.worker(fn() {
      use started <- result.try(options.start_kraken())
      let registry = process.named_subject(registry_name)
      process.call(registry, 5000, SetKrakenClient(started.data, _))
      Ok(started)
    })
    |> supervision.restart(Permanent)
    |> supervision.timeout(kraken_shutdown_timeout_ms)

  let runtime_child =
    supervision.supervisor(fn() {
      start_runtime_supervisor(registry_name, feed_names, options)
    })

  // Note: CurrencySupervisor is ordered before KrakenSession; on a
  // CurrencyStoreOwner exit, RestForOne rebuilds Currency, Kraken, and Runtime.
  // Because static_supervisor invokes child callbacks sequentially, we confirm
  // ServiceRegistry holds the latest handles synchronously before moving to
  // the next child.
  let root_builder =
    static_supervisor.new(RestForOne)
    |> static_supervisor.restart_tolerance(
      intensity: root_restart_intensity,
      period: root_restart_period_s,
    )
    |> static_supervisor.add(registry_child)
    |> static_supervisor.add(currency_child)
    |> static_supervisor.add(kraken_child)
    |> static_supervisor.add(runtime_child)

  start_controller(root_builder)
}

/// Returns the root supervisor's PID.
pub fn pid(app: Application) -> Pid {
  app.root_pid
}

/// Requests an orderly OTP `shutdown` of the application root supervisor and
/// waits for the tree to finish draining. Safe to call from any process and
/// idempotent when called repeatedly.
pub fn stop(app: Application) -> Nil {
  case process.subject_owner(app.controller) {
    Ok(controller_pid) -> {
      let monitor = process.monitor(controller_pid)
      let reply = process.new_subject()
      process.send(app.controller, Stop(reply))
      let _ =
        process.new_selector()
        |> process.select(reply)
        |> process.select_specific_monitor(monitor, fn(_) { Nil })
        |> process.selector_receive(default_shutdown_wait_ms + 1000)
      process.demonitor_process(monitor)
      Nil
    }
    Error(Nil) -> Nil
  }
}

fn start_controller(
  root_builder: static_supervisor.Builder,
) -> Result(Application, actor.StartError) {
  actor.new_with_initialiser(controller_init_timeout_ms, fn(self) {
    process.trap_exits(True)
    use started <- result.try(
      static_supervisor.start(root_builder)
      |> result.map_error(fn(error) {
        "Failed to start application root supervisor: " <> string.inspect(error)
      }),
    )
    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_trapped_exits(TrappedExit)

    ControllerState(root_pid: started.pid)
    |> actor.initialised
    |> actor.selecting(selector)
    |> actor.returning(Application(root_pid: started.pid, controller: self))
    |> Ok
  })
  |> actor.on_message(handle_controller_message)
  |> actor.start
  |> result.map(fn(started) { started.data })
}

fn handle_controller_message(
  state: ControllerState,
  message: ControllerMessage,
) -> actor.Next(ControllerState, ControllerMessage) {
  case message {
    Stop(reply) -> {
      shutdown_root(state.root_pid)
      process.send(reply, Nil)
      actor.stop()
    }

    TrappedExit(process.ExitMessage(pid, reason)) if pid == state.root_pid ->
      exit_with_reason(reason)

    TrappedExit(process.ExitMessage(_, process.Normal)) -> actor.continue(state)

    TrappedExit(process.ExitMessage(_, reason)) -> {
      shutdown_root(state.root_pid)
      exit_with_reason(reason)
    }
  }
}

fn shutdown_root(root_pid: Pid) -> Nil {
  let monitor = process.monitor(root_pid)
  process.send_abnormal_exit(root_pid, atom.create("shutdown"))
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(default_shutdown_wait_ms)
  process.demonitor_process(monitor)
  Nil
}

fn exit_with_reason(
  reason: process.ExitReason,
) -> actor.Next(ControllerState, ControllerMessage) {
  case reason {
    process.Normal -> actor.stop()
    process.Killed -> {
      process.trap_exits(False)
      process.kill(process.self())
      actor.stop()
    }
    process.Abnormal(reason) -> {
      process.trap_exits(False)
      process.send_abnormal_exit(process.self(), reason)
      actor.stop()
    }
  }
}

fn start_runtime_supervisor(
  registry_name: Name(RegistryMessage),
  feed_names: Option(market_feed.Names),
  options: Options,
) -> actor.StartResult(Supervisor) {
  let registry = process.named_subject(registry_name)
  use #(currency_repository, currency_symbol_cache, kraken) <- result.try(
    registry
    |> process.call(5000, GetSharedServices)
    |> result.replace_error(actor.InitFailed(
      "Shared services unavailable during runtime startup",
    )),
  )

  use create_rate_subscriber <- result.try(
    options.create_subscriber_factory(currency_repository, kraken)
    |> result.map_error(actor.InitFailed),
  )

  let mist_child =
    supervision.supervisor(fn() {
      let market_feed_handle = option.map(feed_names, market_feed.lookup_feed)

      let services =
        Services(
          currency_repository:,
          currency_symbol_cache:,
          create_rate_subscriber:,
          market_feed: market_feed_handle,
          logger_factory: options.logger_factory,
        )

      let builder =
        router.route_request(_, options.secret_key_base, services)
        |> mist.new
        |> mist.bind(options.bind)
        |> mist.port(options.port)

      case options.on_mist_started {
        Some(callback) -> {
          let port_subject = process.new_subject()
          let builder =
            mist.after_start(builder, fn(port, _, _) {
              process.send(port_subject, port)
            })
          use started <- result.try(mist.start(builder))
          let port =
            process.receive(port_subject, 1000)
            |> result.unwrap(options.port)
          callback(started.pid, port)
          Ok(started)
        }
        None -> mist.start(builder)
      }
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
      |> static_supervisor.add(market_feed.supervised_registry(
        feed_names,
        logger.with_source(options.logger_factory, "market_feed"),
      ))
      |> static_supervisor.add(options.optional_feed_child(feed_names, kraken))
    None -> builder
  }

  builder
  |> static_supervisor.add(mist_child)
  |> static_supervisor.start
}

fn start_service_registry(
  name: Name(RegistryMessage),
) -> actor.StartResult(Subject(RegistryMessage)) {
  RegistryState(
    currency_repository: None,
    currency_symbol_cache: None,
    kraken_client: None,
  )
  |> actor.new
  |> actor.named(name)
  |> actor.on_message(handle_registry_message)
  |> actor.start
}

fn handle_registry_message(
  state: RegistryState,
  message: RegistryMessage,
) -> actor.Next(RegistryState, RegistryMessage) {
  case message {
    SetCurrencyRepository(repository, reply) -> {
      process.send(reply, Nil)
      actor.continue(
        RegistryState(..state, currency_repository: Some(repository)),
      )
    }

    GetCurrencyRepository(reply) -> {
      let result = option.to_result(state.currency_repository, Nil)
      process.send(reply, result)
      actor.continue(state)
    }

    SetCurrencySymbolCache(cache, reply) -> {
      process.send(reply, Nil)
      actor.continue(RegistryState(..state, currency_symbol_cache: Some(cache)))
    }

    SetKrakenClient(kraken, reply) -> {
      process.send(reply, Nil)
      actor.continue(RegistryState(..state, kraken_client: Some(kraken)))
    }

    GetSharedServices(reply) -> {
      let result = case
        state.currency_repository,
        state.currency_symbol_cache,
        state.kraken_client
      {
        Some(repository), Some(cache), Some(kraken) ->
          Ok(#(repository, cache, kraken))
        _, _, _ -> Error(Nil)
      }
      process.send(reply, result)
      actor.continue(state)
    }
  }
}

/// Replaces Erlang's default `erl_signal_handler` on `erl_signal_server` so
/// `SIGTERM` invokes `callback` instead of stopping the VM immediately.
@external(erlang, "application_signal_ffi", "install_sigterm_handler")
@internal
pub fn install_sigterm_handler(
  callback: fn() -> Nil,
) -> Result(SignalHandlerId, Dynamic)

/// Restores the previous `erl_signal_server` handler state using the token
/// returned by `install_sigterm_handler`.
@external(erlang, "application_signal_ffi", "uninstall_sigterm_handler")
@internal
pub fn uninstall_sigterm_handler(id: SignalHandlerId) -> Nil

@external(erlang, "init", "stop")
fn stop_vm(code: Int) -> Dynamic
