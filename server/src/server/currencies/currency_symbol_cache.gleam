//// Currency symbol lookups with direct cache reads and serialized cache misses.
////
//// Cache hits are returned in the calling process, so they do not wait behind
//// slow CoinMarketCap requests. Misses go through an actor that checks the cache
//// again before fetching. Once a successful fetch populates the cache, queued
//// lookups reuse its results instead of making duplicate API calls.
////
//// Fetches for different symbols remain serialized. Empty results and failures
//// are not cached, so subsequent requests may fetch those symbols again.
//// Expired queued requests are skipped. Started fetches may finish and populate
//// the cache after their callers time out; their late replies are discarded.

import gleam/erlang/process.{type Subject}
import gleam/option.{Some}
import gleam/otp/actor
import gleam/result
import server/currencies/internal/cache_request.{type Reply}
import server/utils/single_value_store.{type SingleValueStore, Protected}
import server/utils/time
import shared/currency.{type Currency}

/// Pre-allocated name for a supervised `CurrencySymbolCache` actor.
/// Allocate once at startup and reuse across restarts so handles keep resolving
/// replacement actors without allocating new Erlang atoms on restart.
pub opaque type Name {
  Name(single_value_store.Name(Subject(Message)))
}

type Target {
  Direct(Subject(Message))
  Named(SingleValueStore(Subject(Message)))
}

/// A shareable handle for currency symbol lookups.
///
/// Holds a callback for direct cache reads and a target actor subject for
/// serialized cache misses. Copies of the handle share the same actor and
/// backing cache.
pub opaque type CurrencySymbolCache {
  CurrencySymbolCache(target: Target, get_cached: fn(String) -> List(Currency))
}

type Message {
  GetBySymbol(
    reply_to: Reply(Result(List(Currency), Nil)),
    symbol: String,
    deadline_ms: Int,
  )
}

/// Allocates a unique name for a supervised `CurrencySymbolCache`.
pub fn new_name() -> Name {
  Name(single_value_store.new_name("currency_symbol_cache"))
}

/// Starts a named cache actor suitable for OTP supervision.
///
/// The actor publishes its PID-bound subject in a named `Protected` ETS store
/// owned by the actor process, so callers resolve a single destination PID for
/// both monitoring and sending and automatically follow replacement actors
/// after in-place restarts.
pub fn start_named(
  name: Name,
  get_cached: fn(String) -> List(Currency),
  fetch_and_cache: fn(String) -> Result(List(Currency), Nil),
) -> actor.StartResult(CurrencySymbolCache) {
  let Name(store_name) = name

  actor.new_with_initialiser(1000, fn(self) {
    use store <- result.try(single_value_store.new_named(store_name, Protected))
    single_value_store.write(store, self)

    actor.initialised(Nil)
    |> actor.returning(CurrencySymbolCache(
      target: Named(single_value_store.named(store_name)),
      get_cached:,
    ))
    |> Ok
  })
  |> actor.on_message(fn(_, msg) {
    handle_msg(get_cached, fetch_and_cache, msg)
  })
  |> actor.start
}

/// Starts an unnamed linked cache actor for lightweight tests and stubs,
/// returning both the actor PID and cache handle. Production code should use
/// `start_named` for OTP supervision.
///
/// `get_cached` must support concurrent calls from different processes.
/// `fetch_and_cache` must store successful results before returning them so that
/// queued requests can find them when the actor checks the cache again.
@internal
pub fn start(
  get_cached: fn(String) -> List(Currency),
  fetch_and_cache: fn(String) -> Result(List(Currency), Nil),
) -> actor.StartResult(CurrencySymbolCache) {
  actor.new(Nil)
  |> actor.on_message(fn(_, msg) {
    handle_msg(get_cached, fetch_and_cache, msg)
  })
  |> actor.start
  |> result.map(fn(started) {
    actor.Started(
      pid: started.pid,
      data: CurrencySymbolCache(target: Direct(started.data), get_cached:),
    )
  })
}

/// Returns cached currencies directly, or fetches them through the actor.
///
/// Misses wait up to five seconds, including queue time. Timeout, actor
/// termination, and fetch failures return `Error(Nil)`.
pub fn get_by_symbol(
  cache: CurrencySymbolCache,
  symbol: String,
) -> Result(List(Currency), Nil) {
  get_by_symbol_with_timeout(cache, symbol, 5000)
}

/// Overrides the miss timeout for controlled tests. Cache hits do not wait.
/// Nonpositive budgets return `Error(Nil)` on misses without sending a request.
@internal
pub fn get_by_symbol_with_timeout(
  cache: CurrencySymbolCache,
  symbol: String,
  timeout_ms: Int,
) -> Result(List(Currency), Nil) {
  let CurrencySymbolCache(target:, get_cached:) = cache

  case get_cached(symbol) {
    [] ->
      case timeout_ms <= 0 {
        True -> Error(Nil)
        False -> {
          use subject <- result.try(resolve_subject(target))
          use pid <- result.try(process.subject_owner(subject))
          let deadline_ms = time.monotonic_time_ms() + timeout_ms

          cache_request.call(pid, deadline_ms, fn(reply_to) {
            process.send(subject, GetBySymbol(reply_to, symbol, deadline_ms))
          })
          |> result.flatten
        }
      }
    currencies -> Ok(currencies)
  }
}

fn resolve_subject(target: Target) -> Result(Subject(Message), Nil) {
  case target {
    Direct(subject) -> Ok(subject)
    Named(store) ->
      case single_value_store.read(store) {
        Ok(Some(subject)) -> Ok(subject)
        _ -> Error(Nil)
      }
  }
}

fn handle_msg(
  get_cached: fn(String) -> List(Currency),
  fetch_and_cache: fn(String) -> Result(List(Currency), Nil),
  msg: Message,
) -> actor.Next(Nil, Message) {
  let GetBySymbol(reply_to:, symbol:, deadline_ms:) = msg

  let result = case time.monotonic_time_ms() >= deadline_ms {
    True -> Error(Nil)
    False ->
      case get_cached(symbol) {
        [] ->
          case time.monotonic_time_ms() >= deadline_ms {
            True -> Error(Nil)
            False -> fetch_and_cache(symbol)
          }
        currencies -> Ok(currencies)
      }
  }

  cache_request.reply(reply_to, result)
  actor.continue(Nil)
}
