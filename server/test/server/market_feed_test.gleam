import exception
import gleam/dict
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor.{OneForOne}
import gleam/otp/system
import gleam/result
import glight
import server/integrations/coin_market_cap/client.{CmcApiSuccess, CmcStatus}
import server/integrations/kraken/client as kraken_client
import server/integrations/kraken/price_store
import server/market_catalog
import server/market_feed.{type MarketFeed}
import server/market_feed/publisher.{type Publisher}
import server/support/cmc_listings
import server/support/kraken_fixture
import server/utils/logger.{type LogEntry}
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
  PendingRetry(worker: Pid, resume: Subject(fn() -> Nil))
}

type ScheduledRetry {
  ScheduledRetry(worker: Pid, delay: Int, resume: Subject(Nil))
}

type Fixture {
  Fixture(
    feed: MarketFeed,
    supervisor: Pid,
    attempts: Subject(CatalogAttempt),
    retries: Subject(PendingRetry),
    scheduled_retries: Subject(ScheduledRetry),
    retry_cancelled: Subject(Nil),
    logs: Subject(LogEntry),
  )
}

pub fn rejects_nonpositive_refresh_intervals_test() {
  use _, url <- kraken_fixture.with_server([])
  let assert Ok(started_kraken) =
    kraken_client.start_with_url(logger.noop(), price_store.new, url)
  use <- exception.defer(fn() {
    kraken_fixture.stop_process(started_kraken.pid)
  })
  let kraken = started_kraken.data

  [0, -1]
  |> list.each(fn(interval) {
    let logs_subject = process.new_subject()
    let feed_logger =
      logger.factory_with_sink(glight.Error, process.send(logs_subject, _))
      |> logger.with_source("market_feed")
    let names = market_feed.new_names()
    let assert Ok(started) =
      static_supervisor.new(OneForOne)
      |> static_supervisor.add(market_feed.supervised_registry(
        names,
        feed_logger,
      ))
      |> static_supervisor.add(market_feed.supervised_optional(
        names,
        kraken,
        "unused",
        feed_logger,
        logger.noop(),
        Some(interval),
      ))
      |> static_supervisor.start
    use <- exception.defer(fn() { stop_supervisor(started.pid) })

    let feed = market_feed.lookup_feed(names)
    let entry = receive(logs_subject, 1000)
    assert entry.level == glight.Error
    assert entry.message == "Could not start market feed"
    assert dict.get(entry.fields, "reason")
      == Ok("Market catalog refresh interval must be a positive integer")
    assert process.is_alive(started.pid)
    assert market_feed.current_publisher(feed) == None
  })
}

pub fn catalog_startup_failure_cleans_up_the_publisher_and_retries_test() {
  use fixture <- with_feed
  let #(first_publisher, pending) = fail_first_catalog_attempt(fixture)
  process.send(pending.resume, fn() { Nil })

  let scheduled = receive(fixture.scheduled_retries, 1000)
  assert scheduled.delay == 1000
  process.send(scheduled.resume, Nil)

  let next_attempt = receive(fixture.attempts, 1000)
  assert market_feed.current_publisher(fixture.feed) == None
  process.send(next_attempt.reply, start_catalog)

  let replacement = await_ready_publisher(fixture.feed)
  assert publisher.process_id(replacement) != first_publisher
}

pub fn shutdown_cancels_a_pending_pair_retry_test() {
  use fixture <- with_feed
  let #(_, pending) = fail_first_catalog_attempt(fixture)
  let worker_exit = observe_exit(pending.worker)
  process.send(pending.resume, fn() { Nil })

  let scheduled = receive(fixture.scheduled_retries, 1000)
  stop_supervisor_async(fixture.supervisor)

  receive(fixture.retry_cancelled, 1000)
  let assert Ok(_) = process.selector_receive(worker_exit, 1000)
  process.send(scheduled.resume, Nil)
  assert process.receive(fixture.attempts, 0) == Error(Nil)
}

pub fn shutdown_during_startup_never_advertises_the_pair_test() {
  use fixture <- with_feed
  let attempt = receive(fixture.attempts, 1000)
  let worker = attempt_worker(attempt)
  let worker_exit = observe_exit(worker)
  let supervisor_exit = observe_exit(attempt.supervisor)
  let catalog_started = process.new_subject()
  let cleanup = process.new_subject()

  {
    // Hold the feed worker while requesting supervisor shutdown so child
    // callbacks finish before the worker processes the shutdown exit.
    assert suspend_process(worker)
    use <- exception.defer(fn() {
      let _ = resume_process(worker)
      Nil
    })

    stop_supervisor_async(fixture.supervisor)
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
  let assert Ok(_) = process.selector_receive(worker_exit, 1000)
  assert process.receive(fixture.retries, 0) == Error(Nil)
  assert process.receive(fixture.attempts, 0) == Error(Nil)
}

pub fn pair_exit_during_startup_schedules_retry_and_recovers_test() {
  use fixture <- with_feed
  let attempt = receive(fixture.attempts, 1000)
  let worker = attempt_worker(attempt)
  let supervisor_exit = observe_exit(attempt.supervisor)
  let catalog_started = process.new_subject()

  {
    // Pause FeedWorker across the startup window so PairSupervisor finishes
    // starting and then exits before FeedWorker checks for parent shutdown.
    assert suspend_process(worker)
    use <- exception.defer(fn() {
      let _ = resume_process(worker)
      Nil
    })

    process.send(attempt.reply, fn(on_publish) {
      use started <- result.try(start_catalog(on_publish))
      process.send(catalog_started, started.pid)
      Ok(started)
    })
    let catalog = receive(catalog_started, 1000)
    let _ = system.get_state(attempt.supervisor)

    kill_process(catalog)
    let assert Ok(_) = process.selector_receive(supervisor_exit, 1000)
    Nil
  }

  let pending = receive(fixture.retries, 1000)
  assert pending.worker == worker
  assert market_feed.current_publisher(fixture.feed) == None
  process.send(pending.resume, fn() { Nil })

  let scheduled = receive(fixture.scheduled_retries, 1000)
  assert scheduled.delay == 1000
  process.send(scheduled.resume, Nil)

  let replacement = receive(fixture.attempts, 1000)
  assert attempt_worker(replacement) == worker
  process.send(replacement.reply, start_catalog)
  let _ = await_ready_publisher(fixture.feed)
  Nil
}

pub fn shutdown_during_failed_startup_does_not_retry_test() {
  use fixture <- with_feed
  let attempt = receive(fixture.attempts, 1000)
  let worker = attempt_worker(attempt)
  let worker_exit = observe_exit(worker)

  stop_supervisor_async(fixture.supervisor)
  // Wait until the parent supervisor has queued its shutdown exit on worker.
  let assert Ok(Nil) =
    retry.attempt(
      fn() {
        case mailbox_size(worker) > 0 {
          True -> Ok(Nil)
          False -> Error(Nil)
        }
      },
      100,
      10,
    )
  process.send(attempt.reply, fn(_) {
    Error(market_catalog.InvalidRefreshInterval)
  })

  assert process.receive(fixture.retries, 250) == Error(Nil)
  let assert Ok(_) = process.selector_receive(worker_exit, 1000)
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

  let scheduled = receive(fixture.scheduled_retries, 1000)
  process.send(scheduled.resume, Nil)

  let attempt = receive(fixture.attempts, 1000)
  process.send(attempt.reply, start_catalog)
  let current = await_ready_publisher(fixture.feed)

  stop_linked_helper(helper)
  assert process.receive(fixture.retries, 250) == Error(Nil)
  assert process.is_alive(attempt.supervisor)
  assert market_feed.current_publisher(fixture.feed) == Some(current)
}

pub fn unrelated_linked_exit_keeps_the_worker_waiting_for_shutdown_test() {
  use fixture <- with_feed
  let #(_, pending) = fail_first_catalog_attempt(fixture)
  let helper = resume_with_linked_helper(pending)
  use <- exception.defer(fn() { process.kill(helper) })

  let scheduled = receive(fixture.scheduled_retries, 1000)
  process.send(scheduled.resume, Nil)

  let attempt = receive(fixture.attempts, 1000)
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

  let worker_exit = observe_exit(pending.worker)
  let supervisor_exit = observe_exit(attempt.supervisor)
  stop_supervisor_async(fixture.supervisor)
  let resume_cleanup = receive(cleanup, 1000)
  use <- exception.defer(fn() { process.send(resume_cleanup, Nil) })

  stop_linked_helper(helper)
  assert process.selector_receive(worker_exit, 250) == Error(Nil)
  assert process.is_alive(attempt.supervisor)

  process.send(resume_cleanup, Nil)
  let assert Ok(_) = process.selector_receive(supervisor_exit, 1000)
  let assert Ok(_) = process.selector_receive(worker_exit, 1000)
}

pub fn worker_death_before_registration_prevents_that_pair_from_starting_test() {
  use fixture <- with_feed
  let #(_, pending) = fail_first_catalog_attempt(fixture)
  let assert [registry] = monitoring_processes(pending.worker)

  let supervisor_exit = {
    // Hold the registry so the next pair cannot get its registration reply.
    assert suspend_process(registry)
    use <- exception.defer(fn() {
      let _ = resume_process(registry)
      Nil
    })
    process.send(pending.resume, fn() { Nil })
    let scheduled = receive(fixture.scheduled_retries, 1000)
    process.send(scheduled.resume, Nil)

    let assert Ok(supervisor) =
      retry.attempt(
        fn() {
          case
            list.filter(linked_processes(pending.worker), fn(pid) {
              // FeedWorker is also linked to its OTP parent supervisor.
              !list.contains(monitoring_processes(pending.worker), pid)
              && pid != feed_worker_parent(pending.worker)
            })
          {
            [supervisor] -> Ok(supervisor)
            _ -> Error(Nil)
          }
        },
        200,
        10,
      )
    assert linked_processes(supervisor) == [pending.worker]
    let supervisor_exit = observe_exit(supervisor)
    kill_process(pending.worker)
    supervisor_exit
  }

  let assert Ok(_) = process.selector_receive(supervisor_exit, 1500)
  let replacement = receive(fixture.attempts, 1000)
  assert attempt_worker(replacement) != pending.worker
  process.send(replacement.reply, start_catalog)
  let _ = await_ready_publisher(fixture.feed)
  Nil
}

pub fn worker_death_during_registered_pair_startup_waits_for_teardown_test() {
  use fixture <- with_feed
  let attempt = receive(fixture.attempts, 1000)
  let worker = attempt_worker(attempt)
  let assert [first_publisher] =
    list.filter(attempt.links, fn(pid) { pid != worker })
  let catalog_started = process.new_subject()
  kill_process(worker)

  // The catalog start callback is still paused. Replacement worker must wait
  // for the old pair supervisor to exit before starting a replacement pair.
  assert process.is_alive(first_publisher)
  assert process.receive(fixture.attempts, 100) == Error(Nil)
  process.send(attempt.reply, fn(on_publish) {
    use started <- result.try(start_catalog(on_publish))
    process.send(catalog_started, started.pid)
    Ok(started)
  })

  let catalog = receive(catalog_started, 1000)
  let replacement = receive(fixture.attempts, 1000)
  assert !process.is_alive(attempt.supervisor)
  assert !process.is_alive(catalog)
  assert !process.is_alive(first_publisher)
  assert market_feed.current_publisher(fixture.feed) == None
  assert attempt_worker(replacement) != worker

  process.send(replacement.reply, start_catalog)
  let _ = await_ready_publisher(fixture.feed)
  Nil
}

pub fn pair_failures_back_off_exponentially_to_the_cap_test() {
  use fixture <- with_feed

  [1000, 2000, 4000, 8000, 16_000, 30_000, 30_000]
  |> list.each(fn(delay) {
    let attempt = receive(fixture.attempts, 1000)
    process.send(attempt.reply, fn(_) {
      Error(market_catalog.InvalidRefreshInterval)
    })
    let pending = receive(fixture.retries, 1000)
    process.send(pending.resume, fn() { Nil })
    let scheduled = receive(fixture.scheduled_retries, 1000)
    assert scheduled.delay == delay
    assert process.receive(fixture.attempts, 0) == Error(Nil)
    process.send(scheduled.resume, Nil)
  })

  let replacement = receive(fixture.attempts, 1000)
  process.send(replacement.reply, start_catalog)
  let _ = await_ready_publisher(fixture.feed)
  assert process.receive(fixture.scheduled_retries, 0) == Error(Nil)
}

pub fn exhausting_worker_restart_budget_logs_and_keeps_registry_alive_test() {
  use fixture <- with_feed

  // Default intensity is 3 restarts within 60s, so 4 crashes exhaust it.
  [1, 2, 3, 4]
  |> list.each(fn(_) {
    let attempt = receive(fixture.attempts, 1000)
    let worker = attempt_worker(attempt)
    kill_process(worker)
    process.send(attempt.reply, fn(_) {
      Error(market_catalog.InvalidRefreshInterval)
    })
  })

  assert await_error_log(
    fixture.logs,
    "Market feed supervisor stopped; market feed unavailable until restart",
  )
  assert process.is_alive(fixture.supervisor)
  assert market_feed.current_publisher(fixture.feed) == None
  assert process.receive(fixture.attempts, 150) == Error(Nil)
}

pub fn registry_crash_during_retry_reclaims_replacement_registry_test() {
  use fixture <- with_feed
  let #(_, pending) = fail_first_catalog_attempt(fixture)
  let assert [first_registry] = monitoring_processes(pending.worker)
  process.send(pending.resume, fn() { Nil })

  let scheduled = receive(fixture.scheduled_retries, 1000)
  kill_process(first_registry)
  process.send(scheduled.resume, Nil)

  let next_attempt = receive(fixture.attempts, 1000)
  assert attempt_worker(next_attempt) == pending.worker
  let assert [second_registry] = monitoring_processes(pending.worker)
  assert second_registry != first_registry
  process.send(next_attempt.reply, start_catalog)

  let _ = await_ready_publisher(fixture.feed)
  Nil
}

fn await_error_log(logs: Subject(LogEntry), expected: String) -> Bool {
  case process.receive(logs, 1000) {
    Ok(entry) if entry.level == glight.Error && entry.message == expected -> True
    Ok(_) -> await_error_log(logs, expected)
    Error(Nil) -> False
  }
}

fn kill_process(pid: Pid) -> Nil {
  let exit = observe_exit(pid)
  process.kill(pid)
  assert process.selector_receive(exit, 1000) == Ok(process.Killed)
}

fn attempt_worker(attempt: CatalogAttempt) -> Pid {
  // PairSupervisor links to its FeedWorker parent and the started Publisher.
  // The FeedWorker is monitored by FeedRegistry.
  let assert [worker] =
    list.filter(attempt.links, fn(pid) { monitoring_processes(pid) != [] })
  worker
}

fn feed_worker_parent(worker: Pid) -> Pid {
  let assert [parent] =
    list.filter(linked_processes(worker), fn(pid) {
      // MarketFeedSupervisor is linked to FeedWorker and FeedFactory, whereas
      // a PairSupervisor only links to FeedWorker before Publisher starts.
      list.length(linked_processes(pid)) >= 2
    })
  parent
}

fn fail_first_catalog_attempt(fixture: Fixture) -> #(Pid, PendingRetry) {
  let first_attempt = receive(fixture.attempts, 1000)
  assert market_feed.current_publisher(fixture.feed) == None
  process.send(first_attempt.reply, fn(_) {
    Error(market_catalog.InvalidRefreshInterval)
  })

  let pending = receive(fixture.retries, 1000)
  // The supervisor links to its worker and the publisher it has started.
  let assert [first_publisher] =
    list.filter(first_attempt.links, fn(pid) { pid != pending.worker })
  assert !process.is_alive(first_publisher)
  assert market_feed.current_publisher(fixture.feed) == None
  #(first_publisher, pending)
}

fn resume_with_linked_helper(pending: PendingRetry) -> Pid {
  let started = process.new_subject()
  // The retry callback runs in the feed worker, so this process links to it.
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

fn stop_supervisor(pid: Pid) -> Nil {
  process.unlink(pid)
  let monitor = process.monitor(pid)
  process.send_abnormal_exit(pid, atom.create("shutdown"))
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(2000)
  Nil
}

fn stop_supervisor_async(pid: Pid) -> Nil {
  process.unlink(pid)
  process.send_abnormal_exit(pid, atom.create("shutdown"))
}

fn with_feed(run: fn(Fixture) -> a) -> a {
  let attempts = process.new_subject()
  let retries = process.new_subject()
  let scheduled_retries = process.new_subject()
  let retry_cancelled = process.new_subject()
  let logs = process.new_subject()
  let feed_logger =
    logger.factory_with_sink(glight.Error, fn(entry) {
      process.send(logs, entry)
      case entry.message {
        "Market feed supervisor failed. Retrying" -> {
          let resume = process.new_subject()
          process.send(retries, PendingRetry(process.self(), resume))
          // Hold the feed worker just before it schedules a pair retry.
          case process.receive(resume, 3000) {
            Ok(resume) -> resume()
            Error(Nil) -> Nil
          }
        }
        _ -> Nil
      }
    })
    |> logger.with_source("market_feed")
  let schedule_retry = fn(delay, resume) {
    process.send(
      scheduled_retries,
      ScheduledRetry(process.self(), delay, resume),
    )
    fn() { process.send(retry_cancelled, Nil) }
  }

  let config =
    market_feed.Config(
      start_catalog: fn(on_publish) {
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
      },
      logger: feed_logger,
      schedule_retry:,
      worker_restart_intensity: 3,
      worker_restart_period_s: 60,
      on_start_worker: None,
    )

  let assert Ok(started) =
    market_feed.start_supervised_with_config(market_feed.new_names(), config)
  use <- exception.defer(fn() { stop_supervisor(started.pid) })

  run(Fixture(
    feed: started.data,
    supervisor: started.pid,
    attempts:,
    retries:,
    scheduled_retries:,
    retry_cancelled:,
    logs:,
  ))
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
    logger.noop(),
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

@external(erlang, "process_test_ffi", "mailbox_size")
fn mailbox_size(pid: Pid) -> Int

@external(erlang, "erlang", "suspend_process")
fn suspend_process(pid: Pid) -> Bool

@external(erlang, "erlang", "resume_process")
fn resume_process(pid: Pid) -> Bool
