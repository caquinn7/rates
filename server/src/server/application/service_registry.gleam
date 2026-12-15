//// Exchanges service handles between children during supervised startup.

import gleam/erlang/process.{type Name, type Subject}
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/supervision.{type ChildSpecification}
import gleam/result
import server/currencies/currency_repository.{type CurrencyRepository}
import server/currencies/currency_symbol_cache.{type CurrencySymbolCache}
import server/integrations/kraken/client.{type KrakenClient}

const call_timeout_ms = 5000

/// A handle that locates the registry by process name and can be reused after
/// the supervisor restarts the registry process.
pub opaque type Registry {
  Registry(name: Name(Message))
}

/// The service handles needed to start the runtime supervisor.
/// `get_shared_services` succeeds once all three handles are registered.
pub type SharedServices {
  SharedServices(
    currency_repository: CurrencyRepository,
    currency_symbol_cache: CurrencySymbolCache,
    kraken: KrakenClient,
  )
}

type State {
  State(
    currency_repository: Option(CurrencyRepository),
    currency_symbol_cache: Option(CurrencySymbolCache),
    kraken: Option(KrakenClient),
  )
}

type Message {
  RegisterRepository(CurrencyRepository, Subject(Nil))
  RegisterSymbolCache(CurrencySymbolCache, Subject(Nil))
  RegisterKraken(KrakenClient, Subject(Nil))
  GetRepository(Subject(Result(CurrencyRepository, Nil)))
  GetSharedServices(Subject(Result(SharedServices, Nil)))
}

/// Allocates a registry name for an application instance. Pass the returned
/// handle to `supervised` to define its worker.
pub fn new() -> Registry {
  Registry(name: process.new_name("application_service_registry"))
}

/// Returns a permanent worker specification that starts an empty registry
/// under the supplied name. Add it to the supervisor before children that use
/// the registry.
pub fn supervised(registry: Registry) -> ChildSpecification(Nil) {
  supervision.worker(fn() {
    State(currency_repository: None, currency_symbol_cache: None, kraken: None)
    |> actor.new
    |> actor.named(registry.name)
    |> actor.on_message(handle_message)
    |> actor.start
    |> result.map(fn(started) { actor.Started(pid: started.pid, data: Nil) })
  })
}

pub fn register_repository(
  registry: Registry,
  repository: CurrencyRepository,
) -> Nil {
  registry.name
  |> process.named_subject
  |> process.call(call_timeout_ms, RegisterRepository(repository, _))
}

pub fn register_symbol_cache(
  registry: Registry,
  cache: CurrencySymbolCache,
) -> Nil {
  registry.name
  |> process.named_subject
  |> process.call(call_timeout_ms, RegisterSymbolCache(cache, _))
}

pub fn register_kraken(registry: Registry, kraken: KrakenClient) -> Nil {
  registry.name
  |> process.named_subject
  |> process.call(call_timeout_ms, RegisterKraken(kraken, _))
}

pub fn get_repository(registry: Registry) -> Result(CurrencyRepository, Nil) {
  registry.name
  |> process.named_subject
  |> process.call(call_timeout_ms, GetRepository)
}

pub fn get_shared_services(registry: Registry) -> Result(SharedServices, Nil) {
  registry.name
  |> process.named_subject
  |> process.call(call_timeout_ms, GetSharedServices)
}

fn handle_message(
  state: State,
  message: Message,
) -> actor.Next(State, Message) {
  case message {
    RegisterRepository(repository, reply) -> {
      process.send(reply, Nil)
      actor.continue(State(..state, currency_repository: Some(repository)))
    }

    RegisterSymbolCache(cache, reply) -> {
      process.send(reply, Nil)
      actor.continue(State(..state, currency_symbol_cache: Some(cache)))
    }

    RegisterKraken(kraken, reply) -> {
      process.send(reply, Nil)
      actor.continue(State(..state, kraken: Some(kraken)))
    }

    GetRepository(reply) -> {
      process.send(reply, option.to_result(state.currency_repository, Nil))
      actor.continue(state)
    }

    GetSharedServices(reply) -> {
      let services = case
        state.currency_repository,
        state.currency_symbol_cache,
        state.kraken
      {
        Some(currency_repository), Some(currency_symbol_cache), Some(kraken) ->
          Ok(SharedServices(
            currency_repository:,
            currency_symbol_cache:,
            kraken:,
          ))
        _, _, _ -> Error(Nil)
      }
      process.send(reply, services)
      actor.continue(state)
    }
  }
}
