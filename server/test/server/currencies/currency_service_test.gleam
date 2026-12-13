import exception
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Pid}
import gleam/list
import gleam/option.{Some}
import gleam/otp/actor
import gleam/otp/supervision
import gleam/result
import server/currencies/currency_catalog_loader
import server/currencies/currency_repository.{type CurrencyRepository}
import server/currencies/currency_service
import server/currencies/currency_symbol_cache
import server/utils/logger
import server/utils/retry
import server/utils/single_value_store
import shared/currency.{Crypto, Fiat}

pub fn catalog_load_failure_releases_the_allocated_store_test() {
  let store_owner = process.new_subject()
  let reason =
    currency_catalog_loader.EmptyCatalog(currency_catalog_loader.FiatRequest)
  let hooks =
    currency_service.RegistryHooks(
      on_repository_ready: fn(_) {
        panic as "Catalog failure must not publish a repository"
      },
      get_repository: fn() { Error(Nil) },
      on_cache_ready: fn(_) {
        panic as "Catalog failure must not start the cache"
      },
    )

  let spec =
    currency_service.supervised_with_dependencies(
      fn() {
        assert list.length(owned_ets_tables()) == 1
        process.send(store_owner, process.self())
        Error(reason)
      },
      fn(_, _) { panic as "Cache startup requires a loaded catalog" },
      logger.noop(),
      hooks,
    )

  let assert Error(_) = start_unlinked(spec)
  let assert Ok(store_pid) = process.receive(store_owner, 1000)
  assert !process.is_alive(store_pid)
}

pub fn cache_start_failure_releases_the_allocated_store_test() {
  let currency = Fiat(2781, "US Dollar", "USD", "$")
  let store_owner = process.new_subject()
  let assert Ok(repo_holder) = single_value_store.new(single_value_store.Public)
  use <- exception.defer(fn() { single_value_store.delete(repo_holder) })

  let hooks =
    currency_service.RegistryHooks(
      on_repository_ready: single_value_store.write(repo_holder, _),
      get_repository: fn() {
        case single_value_store.read(repo_holder) {
          Ok(Some(repo)) -> Ok(repo)
          _ -> Error(Nil)
        }
      },
      on_cache_ready: fn(_) {
        panic as "Cache start failure must not publish a cache handle"
      },
    )

  let spec =
    currency_service.supervised_with_dependencies(
      fn() {
        process.send(store_owner, process.self())
        Ok([currency])
      },
      fn(_, repository: CurrencyRepository) {
        assert repository.get_by_id(currency.id) == Ok(currency)
        Error(actor.InitFailed("Cache initialization failed"))
      },
      logger.noop(),
      hooks,
    )

  let assert Error(_) = start_unlinked(spec)
  let assert Ok(store_pid) = process.receive(store_owner, 1000)
  assert !process.is_alive(store_pid)

  let assert Ok(Some(repository)) = single_value_store.read(repo_holder)
  let assert Error(exception.Errored(reason)) =
    exception.rescue(fn() { repository.get_by_id(currency.id) })
  assert decode.run(reason, atom.decoder()) == Ok(atom.create("badarg"))
}

pub fn supervised_cache_crash_restarts_only_the_cache_in_place_test() {
  let usd = Fiat(2781, "US Dollar", "USD", "$")
  let btc = Crypto(1, "Bitcoin", "BTC", Some(1))
  let catalog_loads = process.new_subject()
  let cache_pids = process.new_subject()
  let assert Ok(repo_holder) = single_value_store.new(single_value_store.Public)
  let cache_holder = process.new_subject()

  let hooks =
    currency_service.RegistryHooks(
      on_repository_ready: single_value_store.write(repo_holder, _),
      get_repository: fn() {
        case single_value_store.read(repo_holder) {
          Ok(Some(repo)) -> Ok(repo)
          _ -> Error(Nil)
        }
      },
      on_cache_ready: process.send(cache_holder, _),
    )

  let spec =
    currency_service.supervised_with_dependencies(
      fn() {
        process.send(catalog_loads, Nil)
        Ok([usd])
      },
      fn(name, repo) {
        currency_symbol_cache.start_named(name, repo.get_by_symbol, fn(symbol) {
          case symbol {
            "BTC" -> {
              repo.insert([btc])
              Ok([btc])
            }
            _ -> Error(Nil)
          }
        })
        |> result.map(fn(started) {
          process.send(cache_pids, started.pid)
          started
        })
      },
      logger.noop(),
      hooks,
    )

  let assert Ok(started) = spec.start()
  use <- exception.defer(fn() { stop_supervisor(started.pid) })

  assert process.receive(catalog_loads, 1000) == Ok(Nil)
  let assert Ok(first_cache_pid) = process.receive(cache_pids, 1000)
  let assert Ok(cache_handle) = process.receive(cache_holder, 1000)

  process.kill(first_cache_pid)
  let assert Ok(second_cache_pid) = process.receive(cache_pids, 1000)
  assert second_cache_pid != first_cache_pid
  assert process.receive(catalog_loads, 100) == Error(Nil)
  assert process.is_alive(started.pid)

  // The original handle resolves misses through the replacement named cache.
  assert currency_symbol_cache.get_by_symbol(cache_handle, "BTC") == Ok([btc])
  assert currency_symbol_cache.get_by_symbol(cache_handle, "USD") == Ok([usd])
}

pub fn supervised_store_exit_shuts_down_currency_supervisor_test() {
  let usd = Fiat(2781, "US Dollar", "USD", "$")
  let store_pids = process.new_subject()
  let cache_pids = process.new_subject()
  let assert Ok(repo_holder) = single_value_store.new(single_value_store.Public)

  let hooks =
    currency_service.RegistryHooks(
      on_repository_ready: single_value_store.write(repo_holder, _),
      get_repository: fn() {
        case single_value_store.read(repo_holder) {
          Ok(Some(repo)) -> Ok(repo)
          _ -> Error(Nil)
        }
      },
      on_cache_ready: fn(_) { Nil },
    )

  let spec =
    currency_service.supervised_with_dependencies(
      fn() {
        process.send(store_pids, process.self())
        Ok([usd])
      },
      fn(name, repo) {
        currency_symbol_cache.start_named(name, repo.get_by_symbol, fn(_) {
          Error(Nil)
        })
        |> result.map(fn(started) {
          process.send(cache_pids, started.pid)
          started
        })
      },
      logger.noop(),
      hooks,
    )

  let assert Ok(started) = spec.start()
  process.unlink(started.pid)
  let sup_monitor = process.monitor(started.pid)
  let assert Ok(store_pid) = process.receive(store_pids, 1000)
  let assert Ok(cache_pid) = process.receive(cache_pids, 1000)

  process.kill(store_pid)

  let down =
    process.new_selector()
    |> process.select_specific_monitor(sup_monitor, fn(down) { down })
    |> process.selector_receive(1000)
  let assert Ok(process.ProcessDown(_, _, _)) = down

  let assert Ok(Nil) =
    retry.attempt(
      fn() {
        case !process.is_alive(cache_pid) {
          True -> Ok(Nil)
          False -> Error(Nil)
        }
      },
      100,
      10,
    )
}

fn start_unlinked(
  spec: supervision.ChildSpecification(a),
) -> actor.StartResult(a) {
  let reply = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      process.trap_exits(True)
      process.send(reply, spec.start())
    })
  let assert Ok(result) = process.receive(reply, 2000)
  result
}

fn stop_supervisor(pid: Pid) -> Nil {
  process.unlink(pid)
  let monitor = process.monitor(pid)
  process.send_abnormal_exit(pid, atom.create("shutdown"))
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(1000)
  Nil
}

type TableId

@external(erlang, "process_test_ffi", "owned_ets_tables")
fn owned_ets_tables() -> List(TableId)
