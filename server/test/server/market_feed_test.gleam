import exception
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/otp/system
import gleam/result
import glight
import server/integrations/coin_market_cap/client.{CmcApiSuccess, CmcStatus}
import server/market_catalog
import server/market_feed.{type MarketFeed}
import server/market_feed/publisher.{type Publisher}
import server/support/cmc_listings
import server/utils/logger
import server/utils/retry

type CatalogStarter =
  fn(fn(List(market_catalog.Entry)) -> Nil) ->
    Result(
      actor.Started(market_catalog.MarketCatalog),
      market_catalog.StartError,
    )

type CatalogAttempt {
  CatalogAttempt(
    supervisor: Pid,
    links: List(Pid),
    reply: Subject(CatalogStarter),
  )
}

type PendingRetry {
  PendingRetry(owner: Pid, resume: Subject(fn() -> Nil))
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
  process.send(pending.resume, fn() { Nil })

  let next_attempt = receive(fixture.attempts, 3000)
  assert market_feed.current_publisher(fixture.feed) == None
  process.send(next_attempt.reply, start_catalog)

  let replacement = await_ready_publisher(fixture.feed)
  assert publisher.process_id(replacement) != first_publisher
}

pub fn caller_exit_cancels_a_pending_feed_retry_test() {
  use fixture <- with_feed
  let #(_, pending) = fail_first_catalog_attempt(fixture)
  let caller_exit = observe_exit(fixture.caller)
  let owner_exit = observe_exit(pending.owner)

  process.send(fixture.stop_caller, Nil)
  assert process.selector_receive(caller_exit, 1000) == Ok(process.Normal)
  process.send(pending.resume, fn() { Nil })

  assert process.selector_receive(owner_exit, 1000) == Ok(process.Normal)
  assert process.receive(fixture.attempts, 0) == Error(Nil)
}

pub fn caller_exit_during_startup_never_advertises_the_pair_test() {
  use fixture <- with_feed
  let attempt = receive(fixture.attempts, 1000)
  let owner = stop_caller_during_startup(fixture)
  let owner_exit = observe_exit(owner)
  let supervisor_exit = observe_exit(attempt.supervisor)
  let catalog_started = process.new_subject()
  let cleanup = process.new_subject()

  {
    // Let the child callbacks finish before the owner can handle the caller's exit.
    assert suspend_process(owner)
    use <- exception.defer(fn() {
      let _ = resume_process(owner)
      Nil
    })

    process.send(attempt.reply, fn(on_publish) {
      use started <- result.try(
        start_catalog_with(on_publish, blocked_fetch, fn(_) {
          let resume = process.new_subject()
          process.send(cleanup, resume)
          let _ = process.receive(resume, 3000)
          Nil
        }),
      )
      process.send(catalog_started, started.pid)
      Ok(started)
    })
    let _ = system.get_state(attempt.supervisor)
    assert market_feed.current_publisher(fixture.feed) == None
  }

  let catalog = receive(catalog_started, 1000)
  let resume_cleanup = receive(cleanup, 1000)
  use <- exception.defer(fn() { process.send(resume_cleanup, Nil) })
  assert process.is_alive(catalog)
  assert market_feed.current_publisher(fixture.feed) == None

  process.send(resume_cleanup, Nil)
  let assert Ok(_) = process.selector_receive(supervisor_exit, 1000)
  assert process.selector_receive(owner_exit, 1000) == Ok(process.Normal)
  assert process.receive(fixture.retries, 0) == Error(Nil)
  assert process.receive(fixture.attempts, 0) == Error(Nil)
}

pub fn caller_exit_during_failed_startup_does_not_retry_test() {
  use fixture <- with_feed
  let attempt = receive(fixture.attempts, 1000)
  let owner = stop_caller_during_startup(fixture)
  let owner_exit = observe_exit(owner)
  process.send(attempt.reply, fn(_) {
    Error(market_catalog.InvalidRefreshInterval)
  })

  assert process.receive(fixture.retries, 250) == Error(Nil)
  assert process.selector_receive(owner_exit, 1000) == Ok(process.Normal)
  assert process.receive(fixture.attempts, 0) == Error(Nil)
}

pub fn catalog_exit_makes_the_live_publisher_unavailable_test() {
  use fixture <- with_feed
  let attempt = receive(fixture.attempts, 1000)
  let catalog_started = process.new_subject()
  process.send(attempt.reply, fn(on_publish) {
    use started <- result.try(start_catalog(on_publish))
    process.send(catalog_started, started.pid)
    Ok(started)
  })
  let catalog = receive(catalog_started, 1000)
  let old_publisher = await_ready_publisher(fixture.feed)
  let catalog_exit = observe_exit(catalog)

  // Keep the publisher alive while the catalog exits.
  system.suspend(attempt.supervisor)
  use <- exception.defer(fn() { system.resume(attempt.supervisor) })
  process.kill(catalog)

  assert process.selector_receive(catalog_exit, 1000) == Ok(process.Killed)
  assert process.is_alive(publisher.process_id(old_publisher))
  assert publisher.is_ready(old_publisher)
  assert market_feed.current_publisher(fixture.feed) == None
}

pub fn unrelated_linked_exit_keeps_the_running_feed_pair_test() {
  use fixture <- with_feed
  let #(_, pending) = fail_first_catalog_attempt(fixture)
  let helper = resume_with_linked_helper(pending)
  use <- exception.defer(fn() { process.kill(helper) })

  let attempt = receive(fixture.attempts, 3000)
  process.send(attempt.reply, start_catalog)
  let current = await_ready_publisher(fixture.feed)

  stop_linked_helper(helper)
  assert process.receive(fixture.retries, 250) == Error(Nil)
  assert process.is_alive(attempt.supervisor)
  assert market_feed.current_publisher(fixture.feed) == Some(current)
}

pub fn unrelated_linked_exit_keeps_the_owner_waiting_for_shutdown_test() {
  use fixture <- with_feed
  let #(_, pending) = fail_first_catalog_attempt(fixture)
  let helper = resume_with_linked_helper(pending)
  use <- exception.defer(fn() { process.kill(helper) })

  let attempt = receive(fixture.attempts, 3000)
  let fetches = process.new_subject()
  let cleanup = process.new_subject()
  process.send(attempt.reply, fn(on_publish) {
    start_catalog_with(
      on_publish,
      fn() {
        let reply = process.new_subject()
        process.send(fetches, reply)
        receive(reply, 3000)
      },
      fn(_) {
        let resume = process.new_subject()
        process.send(cleanup, resume)
        let _ = process.receive(resume, 3000)
        Nil
      },
    )
  })
  let _ = receive(fetches, 1000)

  let owner_exit = observe_exit(pending.owner)
  let supervisor_exit = observe_exit(attempt.supervisor)
  process.send(fixture.stop_caller, Nil)
  let resume_cleanup = receive(cleanup, 1000)
  use <- exception.defer(fn() { process.send(resume_cleanup, Nil) })

  stop_linked_helper(helper)
  assert process.selector_receive(owner_exit, 250) == Error(Nil)
  assert process.is_alive(attempt.supervisor)

  process.send(resume_cleanup, Nil)
  let assert Ok(_) = process.selector_receive(supervisor_exit, 1000)
  assert process.selector_receive(owner_exit, 1000) == Ok(process.Normal)
}

fn stop_caller_during_startup(fixture: Fixture) -> Pid {
  let assert [owner] = monitoring_processes(fixture.caller)
  let caller_exit = observe_exit(fixture.caller)
  process.send(fixture.stop_caller, Nil)
  assert process.selector_receive(caller_exit, 1000) == Ok(process.Normal)
  let assert Ok(Nil) =
    retry.attempt(
      fn() {
        case has_process_down(owner, fixture.caller) {
          True -> Ok(Nil)
          False -> Error(Nil)
        }
      },
      100,
      10,
    )
  owner
}

fn fail_first_catalog_attempt(fixture: Fixture) -> #(Pid, PendingRetry) {
  let first_attempt = receive(fixture.attempts, 1000)
  assert market_feed.current_publisher(fixture.feed) == None
  process.send(first_attempt.reply, fn(_) {
    Error(market_catalog.InvalidRefreshInterval)
  })

  let pending = receive(fixture.retries, 1000)
  // The supervisor links to its owner and the publisher it has started.
  let assert [first_publisher] =
    list.filter(first_attempt.links, fn(pid) { pid != pending.owner })
  assert !process.is_alive(first_publisher)
  assert market_feed.current_publisher(fixture.feed) == None
  #(first_publisher, pending)
}

fn resume_with_linked_helper(pending: PendingRetry) -> Pid {
  let started = process.new_subject()
  // The retry callback runs in the feed owner, so this process links to it.
  process.send(pending.resume, fn() {
    let helper = process.spawn(process.sleep_forever)
    process.send(started, helper)
  })
  receive(started, 1000)
}

fn stop_linked_helper(helper: Pid) -> Nil {
  let helper_exit = observe_exit(helper)
  process.kill(helper)
  assert process.selector_receive(helper_exit, 1000) == Ok(process.Killed)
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
      case process.receive(resume, 3000) {
        Ok(resume) -> resume()
        Error(Nil) -> Nil
      }
    })

  let caller =
    process.spawn_unlinked(fn() {
      let stop = process.new_subject()
      let assert Ok(feed) =
        market_feed.start_with_catalog(feed_logger, fn(on_publish) {
          let supervisor = process.self()
          let reply = process.new_subject()
          process.send(
            attempts,
            CatalogAttempt(
              supervisor:,
              links: linked_processes(supervisor),
              reply:,
            ),
          )
          case process.receive(reply, 3000) {
            Ok(start) -> start(on_publish)
            Error(Nil) -> Error(market_catalog.InvalidRefreshInterval)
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
  start_catalog_with(
    on_publish,
    fn() {
      Ok(CmcApiSuccess(CmcStatus(0, None), cmc_listings.complete_listings([])))
    },
    fn(_) { Nil },
  )
}

fn blocked_fetch() {
  process.receive_forever(process.new_subject())
}

fn start_catalog_with(on_publish, fetch_listings, replace_ticker_interests) {
  market_catalog.start_with_dependencies(
    market_catalog.Dependencies(
      fetch_listings:,
      supports_symbol: fn(_) { False },
      get_price: fn(_) { Error(Nil) },
      replace_ticker_interests:,
      now_ms: fn() { 0 },
      on_publish:,
    ),
    logger.new(),
    None,
    None,
  )
}

fn await_ready_publisher(feed: MarketFeed) -> Publisher {
  let assert Ok(current) =
    fn() {
      case market_feed.current_publisher(feed) {
        Some(current) ->
          case publisher.is_ready(current) {
            True -> Ok(current)
            False -> Error(Nil)
          }
        None -> Error(Nil)
      }
    }
    |> retry.attempt(100, 10)
  current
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

@external(erlang, "process_test_ffi", "monitoring_processes")
fn monitoring_processes(pid: Pid) -> List(Pid)

@external(erlang, "process_test_ffi", "has_process_down")
fn has_process_down(pid: Pid, target: Pid) -> Bool

@external(erlang, "erlang", "suspend_process")
fn suspend_process(pid: Pid) -> Bool

@external(erlang, "erlang", "resume_process")
fn resume_process(pid: Pid) -> Bool
