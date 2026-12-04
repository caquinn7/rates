import exception
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{None, Some}
import glight
import server/integrations/coin_market_cap/client.{CmcApiSuccess, CmcStatus}
import server/market_catalog
import server/market_feed.{type MarketFeed}
import server/market_feed/publisher
import server/support/cmc_listings
import server/utils/logger
import server/utils/retry

type CatalogDecision {
  FailStartup
  StartCatalog
}

type CatalogAttempt {
  CatalogAttempt(links: List(Pid), reply: Subject(CatalogDecision))
}

type PendingRetry {
  PendingRetry(owner: Pid, resume: Subject(Nil))
}

type Fixture {
  Fixture(
    feed: MarketFeed,
    caller: Pid,
    stop_caller: Subject(Nil),
    attempts: Subject(CatalogAttempt),
    retries: Subject(PendingRetry),
  )
}

pub fn catalog_startup_failure_cleans_up_the_publisher_and_retries_test() {
  use fixture <- with_feed
  let #(first_publisher, pending) = fail_first_catalog_attempt(fixture)
  process.send(pending.resume, Nil)

  let next_attempt = receive(fixture.attempts, 3000)
  assert market_feed.current_publisher(fixture.feed) == None
  process.send(next_attempt.reply, StartCatalog)

  let assert Ok(replacement) =
    fn() {
      case market_feed.current_publisher(fixture.feed) {
        Some(current) ->
          case publisher.is_ready(current) {
            True -> Ok(current)
            False -> Error(Nil)
          }
        None -> Error(Nil)
      }
    }
    |> retry.attempt(100, 10)
  assert publisher.process_id(replacement) != first_publisher
}

pub fn caller_exit_cancels_a_pending_feed_retry_test() {
  use fixture <- with_feed
  let #(_, pending) = fail_first_catalog_attempt(fixture)
  let caller_exit = observe_exit(fixture.caller)
  let owner_exit = observe_exit(pending.owner)

  process.send(fixture.stop_caller, Nil)
  assert process.selector_receive(caller_exit, 1000) == Ok(process.Normal)
  process.send(pending.resume, Nil)

  assert process.selector_receive(owner_exit, 1000) == Ok(process.Normal)
  assert process.receive(fixture.attempts, 0) == Error(Nil)
}

fn fail_first_catalog_attempt(fixture: Fixture) -> #(Pid, PendingRetry) {
  let first_attempt = receive(fixture.attempts, 1000)
  assert market_feed.current_publisher(fixture.feed) == None
  process.send(first_attempt.reply, FailStartup)

  let pending = receive(fixture.retries, 1000)
  // The supervisor links to its owner and the publisher it has started.
  let assert [first_publisher] =
    list.filter(first_attempt.links, fn(pid) { pid != pending.owner })
  assert !process.is_alive(first_publisher)
  assert market_feed.current_publisher(fixture.feed) == None
  #(first_publisher, pending)
}

fn with_feed(run: fn(Fixture) -> a) -> a {
  let attempts = process.new_subject()
  let retries = process.new_subject()
  let started = process.new_subject()
  let feed_logger =
    logger.new_with_sink(glight.Error, fn(_) {
      let resume = process.new_subject()
      process.send(retries, PendingRetry(process.self(), resume))
      // The sink runs in the feed owner, just before it waits for retry.
      let _ = process.receive(resume, 3000)
      Nil
    })

  let caller =
    process.spawn_unlinked(fn() {
      let stop = process.new_subject()
      let assert Ok(feed) =
        market_feed.start_with_catalog(feed_logger, fn(on_publish) {
          let reply = process.new_subject()
          process.send(
            attempts,
            CatalogAttempt(linked_processes(process.self()), reply),
          )
          case process.receive(reply, 3000) {
            Ok(StartCatalog) -> start_catalog(on_publish)
            Ok(FailStartup) | Error(Nil) ->
              Error(market_catalog.InvalidRefreshInterval)
          }
        })
      process.send(started, #(feed, stop))
      let _ = process.receive(stop, 10_000)
      Nil
    })
  use <- exception.defer(fn() { process.kill(caller) })

  let #(feed, stop_caller) = receive(started, 1000)
  run(Fixture(feed:, caller:, stop_caller:, attempts:, retries:))
}

fn start_catalog(on_publish) {
  market_catalog.start_with_dependencies(
    market_catalog.Dependencies(
      fetch_listings: fn() {
        Ok(CmcApiSuccess(CmcStatus(0, None), cmc_listings.complete_listings([])))
      },
      supports_symbol: fn(_) { False },
      get_price: fn(_) { Error(Nil) },
      replace_ticker_interests: fn(_) { Nil },
      now_ms: fn() { 0 },
      on_publish:,
    ),
    logger.new(),
    None,
    None,
  )
}

fn observe_exit(pid: Pid) -> process.Selector(process.ExitReason) {
  process.new_selector()
  |> process.select_specific_monitor(process.monitor(pid), fn(down) {
    down.reason
  })
}

fn receive(subject: Subject(a), timeout: Int) -> a {
  let assert Ok(value) = process.receive(subject, timeout)
  value
}

@external(erlang, "process_test_ffi", "linked_processes")
fn linked_processes(pid: Pid) -> List(Pid)
