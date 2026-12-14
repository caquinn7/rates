import exception
import gleam/dict
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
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
import server/utils/time

type CatalogStarter =
  fn(process.Name(Nil), fn(List(market_catalog.Entry)) -> Nil) ->
    Result(actor.Started(Nil), market_catalog.StartError)

type CatalogAttempt {
  CatalogAttempt(
    supervisor: Pid,
    worker: Pid,
    publisher: Pid,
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
  let worker = attempt.worker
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
    process.send(attempt.reply, fn(name, on_publish) {
      use started <- result.try(
        start_catalog_with(name, on_publish, blocked_fetch, fn(_) {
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
  let worker = attempt.worker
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

    process.send(attempt.reply, fn(name, on_publish) {
      use started <- result.try(start_catalog(name, on_publish))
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
  assert replacement.worker == worker
  process.send(replacement.reply, start_catalog)
  let _ = await_ready_publisher(fixture.feed)
  Nil
}

pub fn shutdown_during_failed_startup_does_not_retry_test() {
  use fixture <- with_feed
  let attempt = receive(fixture.attempts, 1000)
  let worker = attempt.worker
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
  process.send(attempt.reply, fn(_, _) {
    Error(market_catalog.InvalidRefreshInterval)
  })

  let assert Ok(_) = process.selector_receive(worker_exit, 1000)
  assert process.receive(fixture.retries, 0) == Error(Nil)
  assert process.receive(fixture.attempts, 0) == Error(Nil)
}

pub fn catalog_exit_makes_the_live_publisher_unavailable_test() {
  use fixture <- with_feed
  let attempt = receive(fixture.attempts, 1000)
  let catalog_started = process.new_subject()
  process.send(attempt.reply, fn(name, on_publish) {
    use started <- result.try(start_catalog(name, on_publish))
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
  let _ = system.get_state(attempt.worker)
  assert process.receive(fixture.retries, 0) == Error(Nil)
  assert process.is_alive(attempt.supervisor)
  assert market_feed.current_publisher(fixture.feed) == Some(current)
}

pub fn shutdown_withdraws_publisher_before_draining_catalog_cleanup_test() {
  use fixture <- with_feed
  let attempt = receive(fixture.attempts, 1000)
  let fetches = process.new_subject()
  let cleanup = process.new_subject()
  process.send(attempt.reply, fn(name, on_publish) {
    start_catalog_with(
      name,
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

  let root_exit = observe_exit(fixture.supervisor)
  let worker_exit = observe_exit(attempt.worker)
  let pair_exit = observe_exit(attempt.supervisor)
  stop_supervisor_async(fixture.supervisor)

  // FeedWorker exits and deletes the publisher store before PairFactory
  // drains MarketCatalog cleanup.
  let assert Ok(_) = process.selector_receive(worker_exit, 1000)
  let resume_cleanup = receive(cleanup, 1000)
  use <- exception.defer(fn() { process.send(resume_cleanup, Nil) })
  assert market_feed.current_publisher(fixture.feed) == None
  assert process.is_alive(attempt.supervisor)
  assert process.selector_receive(root_exit, 25) == Error(Nil)

  process.send(resume_cleanup, Nil)
  let assert Ok(_) = process.selector_receive(pair_exit, 1000)
  let assert Ok(_) = process.selector_receive(root_exit, 1000)
}

pub fn worker_death_before_pair_startup_skips_orphaned_pair_and_recovers_test() {
  use fixture <- with_feed
  let first_attempt = receive(fixture.attempts, 1000)
  let assert [pair_factory] =
    list.filter(linked_processes(first_attempt.supervisor), fn(pid) {
      pid != first_attempt.publisher
    })
  process.send(first_attempt.reply, fn(_, _) {
    Error(market_catalog.InvalidRefreshInterval)
  })
  let pending = receive(fixture.retries, 1000)
  process.send(pending.resume, fn() { Nil })
  let scheduled = receive(fixture.scheduled_retries, 1000)

  {
    // Hold PairFactory so FeedWorker queues its start_child call before dying.
    assert suspend_process(pair_factory)
    use <- exception.defer(fn() {
      let _ = resume_process(pair_factory)
      Nil
    })
    process.send(scheduled.resume, Nil)
    let assert Ok(Nil) =
      retry.attempt(
        fn() {
          case mailbox_size(pair_factory) > 0 {
            True -> Ok(Nil)
            False -> Error(Nil)
          }
        },
        100,
        10,
      )
    kill_process(pending.worker)
  }

  // The queued attempt from the dead worker must not reach start_catalog; the
  // next attempt comes from the replacement worker started by OneForAll.
  let replacement = receive(fixture.attempts, 1000)
  assert replacement.worker != pending.worker
  process.send(replacement.reply, start_catalog)
  let _ = await_ready_publisher(fixture.feed)
  Nil
}

pub fn worker_death_during_pair_startup_waits_for_teardown_test() {
  use fixture <- with_feed
  let attempt = receive(fixture.attempts, 1000)
  let worker = attempt.worker
  let first_publisher = attempt.publisher
  let catalog_started = process.new_subject()
  kill_process(worker)

  // The catalog start callback is still paused. Replacement worker must wait
  // for the old pair supervisor to exit before starting a replacement pair.
  assert process.is_alive(first_publisher)
  assert process.receive(fixture.attempts, 35) == Error(Nil)
  process.send(attempt.reply, fn(name, on_publish) {
    use started <- result.try(start_catalog(name, on_publish))
    process.send(catalog_started, started.pid)
    Ok(started)
  })

  let catalog = receive(catalog_started, 1000)
  let replacement = receive(fixture.attempts, 1000)
  assert !process.is_alive(attempt.supervisor)
  assert !process.is_alive(catalog)
  assert !process.is_alive(first_publisher)
  assert market_feed.current_publisher(fixture.feed) == None
  assert replacement.worker != worker

  process.send(replacement.reply, start_catalog)
  let _ = await_ready_publisher(fixture.feed)
  Nil
}

pub fn pair_failures_back_off_exponentially_to_the_cap_test() {
  use fixture <- with_feed

  [1000, 2000, 4000, 8000, 16_000, 30_000, 30_000]
  |> list.each(fn(delay) {
    let attempt = receive(fixture.attempts, 1000)
    process.send(attempt.reply, fn(_, _) {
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

pub fn exhausting_worker_restart_budget_logs_and_keeps_supervisor_alive_test() {
  use fixture <- with_feed

  // Default intensity is 3 restarts within 60s, so 4 crashes exhaust it.
  [1, 2, 3, 4]
  |> list.each(fn(_) {
    let attempt = receive(fixture.attempts, 1000)
    kill_process(attempt.worker)
    process.send(attempt.reply, fn(_, _) {
      Error(market_catalog.InvalidRefreshInterval)
    })
  })

  assert await_error_log(
    fixture.logs,
    "Market feed supervisor stopped; market feed unavailable until restart",
  )
  assert process.is_alive(fixture.supervisor)
  assert market_feed.current_publisher(fixture.feed) == None
  assert market_feed.worker_pid(fixture.feed) == None
  assert process.receive(fixture.attempts, 35) == Error(Nil)
}

pub fn launcher_crash_restarts_feed_and_recovers_test() {
  use fixture <- with_feed
  let first_attempt = receive(fixture.attempts, 1000)
  process.send(first_attempt.reply, start_catalog)
  let first_publisher = await_ready_publisher(fixture.feed)

  let assert [feed_supervisor] = linked_processes(first_attempt.worker)
  let launcher = await_single_monitor(feed_supervisor)
  kill_process(launcher)

  let replacement = receive(fixture.attempts, 1000)
  assert !process.is_alive(first_attempt.worker)
  assert !process.is_alive(publisher.process_id(first_publisher))
  assert replacement.worker != first_attempt.worker

  process.send(replacement.reply, start_catalog)
  let replacement_publisher = await_ready_publisher(fixture.feed)
  assert publisher.process_id(replacement_publisher)
    != publisher.process_id(first_publisher)
  assert process.receive(fixture.logs, 25) == Error(Nil)
}

pub fn feed_factory_crash_during_catalog_cleanup_recovers_after_drain_test() {
  use fixture <- with_feed
  let first_attempt = receive(fixture.attempts, 1000)
  let interests = process.new_subject()
  process.send(first_attempt.reply, start_pausable_catalog(interests))
  process.send(receive(interests, 1000), Nil)
  let first_publisher = await_ready_publisher(fixture.feed)

  let #(optional_supervisor, feed_factory, pair_factory) =
    feed_factories(first_attempt)
  let pair_factory_exit = observe_exit(pair_factory)
  let pair_exit = observe_exit(first_attempt.supervisor)
  kill_process(feed_factory)

  let resume_cleanup = receive(interests, 1000)
  use <- exception.defer(fn() { process.send(resume_cleanup, Nil) })

  // Wait until OptionalFeedSupervisor has replaced FeedFactory and FeedLauncher
  // while the old PairFactory still holds its registered name during drain.
  let assert Ok(Nil) =
    retry.attempt(
      fn() {
        let links = linked_processes(optional_supervisor)
        case list.length(links) == 3 && !list.contains(links, feed_factory) {
          True -> Ok(Nil)
          False -> Error(Nil)
        }
      },
      100,
      10,
    )

  assert process.is_alive(pair_factory)
  assert process.is_alive(first_attempt.supervisor)
  assert process.is_alive(publisher.process_id(first_publisher))
  assert market_feed.current_publisher(fixture.feed) == None
  assert process.receive(fixture.attempts, 35) == Error(Nil)
  assert process.receive(fixture.logs, 0) == Error(Nil)

  process.send(resume_cleanup, Nil)
  let assert Ok(_) = process.selector_receive(pair_exit, 1000)
  let assert Ok(_) = process.selector_receive(pair_factory_exit, 1000)

  let replacement = receive(fixture.attempts, 1000)
  assert replacement.worker != first_attempt.worker
  process.send(replacement.reply, start_catalog)
  let replacement_publisher = await_ready_publisher(fixture.feed)
  assert publisher.process_id(replacement_publisher)
    != publisher.process_id(first_publisher)
  assert process.receive(fixture.logs, 25) == Error(Nil)
}

pub fn pair_supervisor_crashes_back_off_without_exhausting_worker_budget_test() {
  use fixture <- with_feed
  let first_attempt = receive(fixture.attempts, 1000)
  let worker = first_attempt.worker
  process.send(first_attempt.reply, start_catalog)
  let _ = await_ready_publisher(fixture.feed)

  // Four abnormal PairSupervisor crashes exceed worker_restart_intensity (3)
  // and must be handled by the same FeedWorker with exponential backoff.
  let final_attempt =
    [1000, 2000, 4000]
    |> list.fold(first_attempt, fn(current_attempt, expected_delay) {
      kill_process(current_attempt.supervisor)

      let pending = receive(fixture.retries, 1000)
      assert pending.worker == worker
      assert market_feed.current_publisher(fixture.feed) == None
      process.send(pending.resume, fn() { Nil })

      let scheduled = receive(fixture.scheduled_retries, 1000)
      assert scheduled.worker == worker
      assert scheduled.delay == expected_delay
      process.send(scheduled.resume, Nil)

      let next_attempt = receive(fixture.attempts, 1000)
      assert next_attempt.worker == worker
      process.send(next_attempt.reply, start_catalog)
      let _ = await_ready_publisher(fixture.feed)
      next_attempt
    })

  // On the 4th crash, also verify FeedWorker waits if the old catalog is still
  // draining cleanup when the retry fires.
  let interests = process.new_subject()
  let catalog_started = process.new_subject()
  kill_process(final_attempt.supervisor)
  let pending = receive(fixture.retries, 1000)
  assert pending.worker == worker
  process.send(pending.resume, fn() { Nil })
  let scheduled = receive(fixture.scheduled_retries, 1000)
  assert scheduled.worker == worker
  assert scheduled.delay == 8000
  process.send(scheduled.resume, Nil)

  let fourth_attempt = receive(fixture.attempts, 1000)
  assert fourth_attempt.worker == worker
  process.send(fourth_attempt.reply, fn(name, on_publish) {
    use started <- result.try(start_pausable_catalog(interests)(
      name,
      on_publish,
    ))
    process.send(catalog_started, started.pid)
    Ok(started)
  })
  let fourth_catalog = receive(catalog_started, 1000)
  process.send(receive(interests, 1000), Nil)
  let _ = await_ready_publisher(fixture.feed)

  let fourth_catalog_exit = observe_exit(fourth_catalog)
  kill_process(fourth_attempt.supervisor)
  let resume_cleanup = receive(interests, 1000)
  use <- exception.defer(fn() { process.send(resume_cleanup, Nil) })

  let fifth_pending = receive(fixture.retries, 1000)
  assert fifth_pending.worker == worker
  process.send(fifth_pending.resume, fn() { Nil })
  let fifth_scheduled = receive(fixture.scheduled_retries, 1000)
  assert fifth_scheduled.worker == worker
  assert fifth_scheduled.delay == 16_000
  process.send(fifth_scheduled.resume, Nil)

  assert process.is_alive(fourth_catalog)
  assert process.receive(fixture.attempts, 35) == Error(Nil)

  process.send(resume_cleanup, Nil)
  let assert Ok(_) = process.selector_receive(fourth_catalog_exit, 1000)

  let recovered = receive(fixture.attempts, 1000)
  assert recovered.worker == worker
  process.send(recovered.reply, start_catalog)
  let _ = await_ready_publisher(fixture.feed)
  assert process.is_alive(worker)
}

pub fn pair_factory_crash_waits_for_old_pair_to_drain_before_starting_replacement_test() {
  use fixture <- with_feed
  let first_attempt = receive(fixture.attempts, 1000)
  let interests = process.new_subject()
  process.send(first_attempt.reply, start_pausable_catalog(interests))
  process.send(receive(interests, 1000), Nil)
  let first_publisher = await_ready_publisher(fixture.feed)

  let #(_, _, pair_factory) = feed_factories(first_attempt)
  let pair_exit = observe_exit(first_attempt.supervisor)
  let publisher_exit = observe_exit(publisher.process_id(first_publisher))
  kill_process(pair_factory)

  let resume_cleanup = receive(interests, 1000)
  use <- exception.defer(fn() { process.send(resume_cleanup, Nil) })

  // Wait until OneForAll has started the replacement FeedWorker while the old
  // PairSupervisor, MarketCatalog, and Publisher are still draining.
  let assert Ok(new_worker) =
    retry.attempt(
      fn() {
        case market_feed.worker_pid(fixture.feed) {
          Some(worker) if worker != first_attempt.worker -> Ok(worker)
          _ -> Error(Nil)
        }
      },
      100,
      10,
    )

  assert process.is_alive(first_attempt.supervisor)
  assert process.is_alive(publisher.process_id(first_publisher))
  assert market_feed.current_publisher(fixture.feed) == None
  assert process.receive(fixture.attempts, 35) == Error(Nil)

  process.send(resume_cleanup, Nil)
  let assert Ok(_) = process.selector_receive(publisher_exit, 1000)
  let assert Ok(_) = process.selector_receive(pair_exit, 1000)

  let replacement = receive(fixture.attempts, 1000)
  assert !process.is_alive(first_attempt.supervisor)
  assert !process.is_alive(publisher.process_id(first_publisher))
  assert replacement.worker == new_worker

  process.send(replacement.reply, start_catalog)
  let replacement_publisher = await_ready_publisher(fixture.feed)
  assert publisher.process_id(replacement_publisher)
    != publisher.process_id(first_publisher)
  assert process.receive(fixture.logs, 25) == Error(Nil)
}

pub fn pair_supervisor_crash_during_catalog_startup_waits_for_catalog_drain_test() {
  use fixture <- with_feed
  let first_attempt = receive(fixture.attempts, 1000)
  let interests = process.new_subject()
  let catalog_started = process.new_subject()
  let hold_return = process.new_subject()

  process.send(first_attempt.reply, fn(name, on_publish) {
    use started <- result.try(
      start_catalog_with(name, on_publish, blocked_fetch, fn(_) {
        let resume = process.new_subject()
        process.send(interests, resume)
        let _ = process.receive(resume, 3000)
        Nil
      }),
    )
    process.send(catalog_started, started.pid)
    // Hold PairSupervisor before start_catalog returns so a crash happens
    // before any post-start supervisor work runs.
    let _ = process.receive(hold_return, 3000)
    Ok(started)
  })

  let first_catalog = receive(catalog_started, 1000)
  let first_catalog_exit = observe_exit(first_catalog)
  kill_process(first_attempt.supervisor)

  let resume_cleanup = receive(interests, 1000)
  use <- exception.defer(fn() { process.send(resume_cleanup, Nil) })

  let pending = receive(fixture.retries, 1000)
  assert pending.worker == first_attempt.worker
  process.send(pending.resume, fn() { Nil })
  let scheduled = receive(fixture.scheduled_retries, 1000)
  assert scheduled.worker == first_attempt.worker
  assert scheduled.delay == 1000
  process.send(scheduled.resume, Nil)

  assert process.is_alive(first_catalog)
  assert market_feed.current_publisher(fixture.feed) == None
  assert process.receive(fixture.attempts, 35) == Error(Nil)

  process.send(resume_cleanup, Nil)
  let assert Ok(_) = process.selector_receive(first_catalog_exit, 1000)

  let replacement = receive(fixture.attempts, 1000)
  assert replacement.worker == first_attempt.worker
  process.send(replacement.reply, start_catalog)
  let replacement_publisher = await_ready_publisher(fixture.feed)
  assert publisher.process_id(replacement_publisher) != first_attempt.publisher
  assert await_error_log(
    fixture.logs,
    "Market feed supervisor failed. Retrying",
  )
  assert process.receive(fixture.logs, 25) == Error(Nil)
}

fn feed_factories(attempt: CatalogAttempt) -> #(Pid, Pid, Pid) {
  let assert [feed_supervisor] = linked_processes(attempt.worker)
  let pair_links = linked_processes(attempt.supervisor)
  let assert [pair_factory] =
    list.filter(linked_processes(feed_supervisor), fn(pid) {
      list.contains(pair_links, pid)
    })
  let assert [feed_factory] =
    list.filter(linked_processes(feed_supervisor), fn(pid) {
      pid != attempt.worker && pid != pair_factory
    })
  let assert [optional_supervisor] =
    list.filter(linked_processes(feed_factory), fn(pid) {
      pid != feed_supervisor
    })
  #(optional_supervisor, feed_factory, pair_factory)
}

fn start_pausable_catalog(interests: Subject(Subject(Nil))) -> CatalogStarter {
  fn(name, on_publish) {
    start_catalog_with(
      name,
      on_publish,
      fn() {
        Ok(CmcApiSuccess(CmcStatus(0, None), cmc_listings.complete_listings([])))
      },
      fn(_) {
        let resume = process.new_subject()
        process.send(interests, resume)
        let _ = process.receive(resume, 3000)
        Nil
      },
    )
  }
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

fn fail_first_catalog_attempt(fixture: Fixture) -> #(Pid, PendingRetry) {
  let first_attempt = receive(fixture.attempts, 1000)
  assert market_feed.current_publisher(fixture.feed) == None
  process.send(first_attempt.reply, fn(_, _) {
    Error(market_catalog.InvalidRefreshInterval)
  })

  let pending = receive(fixture.retries, 1000)
  assert !process.is_alive(first_attempt.publisher)
  assert market_feed.current_publisher(fixture.feed) == None
  #(first_attempt.publisher, pending)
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

type TeardownEvent {
  SupervisorStopped
  RetryBlocked(PendingRetry)
  AttemptBlocked(CatalogAttempt)
}

fn stop_feed_supervisor(
  pid: Pid,
  retries: Subject(PendingRetry),
  attempts: Subject(CatalogAttempt),
) -> Nil {
  process.unlink(pid)
  let monitor = process.monitor(pid)
  process.send_abnormal_exit(pid, atom.create("shutdown"))
  let selector =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { SupervisorStopped })
    |> process.select_map(retries, RetryBlocked)
    |> process.select_map(attempts, AttemptBlocked)
  await_feed_supervisor_stop(selector, time.monotonic_time_ms() + 2000)
}

fn await_feed_supervisor_stop(
  selector: process.Selector(TeardownEvent),
  deadline_ms: Int,
) -> Nil {
  let remaining_ms = int.max(0, deadline_ms - time.monotonic_time_ms())
  case process.selector_receive(selector, remaining_ms) {
    Ok(SupervisorStopped) | Error(Nil) -> Nil
    Ok(RetryBlocked(pending)) -> {
      process.send(pending.resume, fn() { Nil })
      await_feed_supervisor_stop(selector, deadline_ms)
    }
    Ok(AttemptBlocked(attempt)) -> {
      process.send(attempt.reply, fn(_, _) {
        Error(market_catalog.InvalidRefreshInterval)
      })
      await_feed_supervisor_stop(selector, deadline_ms)
    }
  }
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

  let names = market_feed.new_names()
  let feed = market_feed.lookup_feed(names)

  let config =
    market_feed.Config(
      start_catalog: fn(name, on_publish) {
        let supervisor = process.self()
        let assert Some(worker) = market_feed.worker_pid(feed)
        let assert [publisher] =
          list.filter(linked_processes(supervisor), fn(pid) {
            linked_processes(pid) == [supervisor]
          })
        let reply = process.new_subject()
        process.send(
          attempts,
          CatalogAttempt(supervisor:, worker:, publisher:, reply:),
        )
        case process.receive(reply, 3000) {
          Ok(start) -> start(name, on_publish)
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
    market_feed.start_supervised_with_config(names, config)
  use <- exception.defer(fn() {
    stop_feed_supervisor(started.pid, retries, attempts)
  })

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

fn start_catalog(name, on_publish) {
  start_catalog_with(
    name,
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

fn start_catalog_with(
  name,
  on_publish,
  fetch_listings,
  replace_ticker_interests,
) {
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
    Some(name),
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

fn await_single_monitor(pid: Pid) -> Pid {
  let assert Ok(monitor_pid) =
    retry.attempt(
      fn() {
        case monitoring_processes(pid) {
          [monitor_pid] -> Ok(monitor_pid)
          _ -> Error(Nil)
        }
      },
      100,
      5,
    )
  monitor_pid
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
