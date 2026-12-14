import exception
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/function
import gleam/http/request
import gleam/httpc
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/system
import gleam/result
import gleam/string
import server/currencies/currency_repository.{CurrencyRepository}
import server/currencies/currency_symbol_cache
import server/integrations/coin_market_cap/client.{
  type CmcRequestError, type CmcResponse, CmcApiSuccess, CmcStatus,
}
import server/integrations/coin_market_cap/cmc_crypto_currency_listing.{
  type CmcCryptoCurrencyListing, CmcCryptoCurrencyListing,
}
import server/integrations/kraken/internal/session as kraken_session
import server/integrations/kraken/pair_store
import server/integrations/kraken/price_store
import server/market_catalog
import server/market_feed.{type MarketFeed}
import server/market_feed/publisher.{type Publisher}
import server/services.{type Services, Services}
import server/support/cmc_listings
import server/support/converter_websocket_fixture.{bitcoin_id, ethereum_id}
import server/support/kraken_fixture
import server/support/market_feed_fixture
import server/support/market_socket_fixture
import server/support/websocket_fixture
import server/utils/logger
import server/utils/retry
import server/utils/time
import server/web/router
import server/web/routes/market_websocket
import shared/numbers/positive_float
import shared/subscriptions/subscription_id
import shared/websocket_response.{SubscriptionUpdate}

pub fn market_sockets_receive_shared_frames_without_additional_provider_work_test() {
  // Provider load must stay fixed as clients connect and disconnect. Exercise
  // the real route with provider fixtures because correct frames alone would
  // still pass if each connection made extra requests or ticker subscriptions.
  use kraken, requests <- kraken_fixture.with_kraken
  use feed <- with_market_fixture(kraken.data)
  use url, _ <- with_market_application(kraken.data, Some(feed.service))

  let initial_reply = unwrap(process.receive(feed.fetches, 1000))
  assert market_upgrade_status(url) == 503
  complete_market_fetch(initial_reply, sample_market_listings())
  let next_fetch = unwrap(process.receive(feed.listings_refreshes, 1000))
  await_condition(fn() { publisher.is_ready(feed.publisher) })
  assert_initial_market_tickers(requests)

  use first, first_frames <- websocket_fixture.with_browser(url <> "/ws/market")
  use second, second_frames <- websocket_fixture.with_browser(
    url <> "/ws/market",
  )
  let initial = unwrap(process.receive(first_frames, 1000))
  assert initial == unwrap(process.receive(second_frames, 1000))
  assert market_frame(initial) == #("snapshot", 1, 1)

  await_condition(fn() {
    list.length(monitored_processes(publisher.process_id(feed.publisher))) == 2
  })
  assert_no_additional_provider_work(feed, requests)

  // A second CoinMarketCap publication can race a new connection and does
  // not require a scheduled Kraken refresh.
  next_fetch()
  let reply = unwrap(process.receive(feed.fetches, 1000))
  let assert [bitcoin, ..rest] = sample_market_listings()
  complete_market_fetch(reply, [
    CmcCryptoCurrencyListing(..bitcoin, name: "Bitcoin updated"),
    ..rest
  ])
  use joining, joining_frames <- websocket_fixture.with_browser(
    url <> "/ws/market",
  )
  let assert #("snapshot", 1, revision) =
    market_frame(unwrap(process.receive(joining_frames, 1000)))
  case revision {
    1 -> {
      assert market_frame(unwrap(process.receive(joining_frames, 1000)))
        == #("delta", 1, 2)
    }
    _ -> {
      assert revision == 2
    }
  }
  let delta = unwrap(process.receive(first_frames, 1000))
  assert delta == unwrap(process.receive(second_frames, 1000))
  assert market_frame(delta) == #("delta", 1, 2)
  let _ = unwrap(process.receive(feed.listings_refreshes, 1000))

  // Abrupt TCP closure removes the socket from the publisher's monitor set.
  websocket_fixture.stop_process(websocket_fixture.pid(first))
  await_condition(fn() {
    list.length(monitored_processes(publisher.process_id(feed.publisher))) == 2
  })
  use reconnected, reconnect_frames <- websocket_fixture.with_browser(
    url <> "/ws/market",
  )
  assert market_frame(unwrap(process.receive(reconnect_frames, 1000)))
    == #("snapshot", 1, 2)

  websocket_fixture.close(second)
  websocket_fixture.await_dead(websocket_fixture.pid(second))
  websocket_fixture.send(joining, "subscribe")
  websocket_fixture.await_dead(websocket_fixture.pid(joining))
  assert process.is_alive(websocket_fixture.pid(reconnected))
  assert_no_additional_provider_work(feed, requests)
}

pub fn market_socket_replies_to_ping_test() {
  use kraken, requests <- kraken_fixture.with_kraken
  use feed <- with_market_fixture(kraken.data)
  use _, port <- with_market_application(kraken.data, Some(feed.service))

  complete_market_fetch(
    unwrap(process.receive(feed.fetches, 1000)),
    sample_market_listings(),
  )
  await_condition(fn() { publisher.is_ready(feed.publisher) })
  assert_initial_market_tickers(requests)

  let #(headers, first_opcode, reply_opcode, payload) =
    market_socket_fixture.ping_reply(port)
  assert string.starts_with(headers, "HTTP/1.1 101 ")
  assert first_opcode == 1
  assert reply_opcode == 10
  assert payload == <<"x">>

  // The raw TCP fixture has closed its connection by the time it returns.
  await_condition(fn() {
    monitored_processes(publisher.process_id(feed.publisher)) == []
  })
  assert_no_additional_provider_work(feed, requests)
}

pub fn market_route_returns_503_when_disabled_test() {
  use kraken, _ <- kraken_fixture.with_kraken
  use url, _ <- with_market_application(kraken.data, None)
  assert market_upgrade_status(url) == 503
}

pub fn market_route_returns_503_while_catalog_cleanup_is_pending_test() {
  use kraken, _ <- kraken_fixture.with_kraken
  let cleanup = process.new_subject()
  let hold_cleanup = fn() {
    let resume = process.new_subject()
    process.send(cleanup, resume)
    let _ = process.receive(resume, 3000)
    Nil
  }
  use feed <- with_market_fixture_on_shutdown(kraken.data, hold_cleanup)
  use _, port <- with_market_application(kraken.data, Some(feed.service))

  complete_market_fetch(
    unwrap(process.receive(feed.fetches, 1000)),
    sample_market_listings(),
  )
  await_condition(fn() { publisher.is_ready(feed.publisher) })

  stop_supervisor_async(feed.supervisor)
  let resume_cleanup = unwrap(process.receive(cleanup, 1000))
  use <- exception.defer(fn() { process.send(resume_cleanup, Nil) })

  let headers = market_socket_fixture.upgrade_headers(port)
  let assert [_, status, ..] = string.split(headers, " ")
  assert status == "503"
  assert process.is_alive(feed.catalog)

  process.send(resume_cleanup, Nil)
  websocket_fixture.await_dead(feed.catalog)
  websocket_fixture.await_dead(publisher.process_id(feed.publisher))
}

pub fn catalog_exit_restarts_the_feed_and_preserves_the_converter_test() {
  assert_market_failure_preserves_converter(fn(feed) { feed.catalog })
}

pub fn publisher_exit_restarts_the_feed_and_preserves_the_converter_test() {
  assert_market_failure_preserves_converter(fn(feed) {
    publisher.process_id(feed.publisher)
  })
}

pub fn owner_exit_drains_the_feed_and_keeps_the_converter_connected_test() {
  use kraken_server, kraken_url <- kraken_fixture.with_server([])
  use kraken, opened, _ <- kraken_fixture.with_client(
    kraken_server,
    kraken_url,
    kraken_fixture.config(),
  )
  let cleanup = process.new_subject()
  let hold_cleanup = fn() {
    let resume = process.new_subject()
    process.send(cleanup, resume)
    let _ = process.receive(resume, 4000)
    Nil
  }
  use feed <- with_market_fixture_on_shutdown(kraken.data, hold_cleanup)
  let converter_refreshes = process.new_subject()
  use url, port <- with_market_application_with_scheduler(
    kraken.data,
    Some(feed.service),
    Some(fn(_, refresh) { process.send(converter_refreshes, refresh) }),
  )
  use converter, converter_frames <- websocket_fixture.with_browser(
    url <> "/ws",
  )
  converter_websocket_fixture.subscribe(converter, [#("bitcoin", bitcoin_id)])
  let assert SubscriptionUpdate(_, _) =
    converter_websocket_fixture.decode_response(
      unwrap(process.receive(converter_frames, 1000)),
    )
  let refresh_converter = unwrap(process.receive(converter_refreshes, 1000))

  complete_market_fetch(
    unwrap(process.receive(feed.fetches, 1000)),
    sample_market_listings(),
  )
  await_condition(fn() { publisher.is_ready(feed.publisher) })
  use market, market_frames <- websocket_fixture.with_browser(
    url <> "/ws/market",
  )
  assert market_frame(unwrap(process.receive(market_frames, 1000)))
    == #("snapshot", 1, 1)

  let old_publisher = publisher.process_id(feed.publisher)
  let assert Some(owner) = market_feed.worker_pid(feed.service)
  websocket_fixture.stop_process(owner)

  let resume_cleanup = unwrap(process.receive(cleanup, 1000))
  use <- exception.defer(fn() { process.send(resume_cleanup, Nil) })
  let assert [_, "503", ..] =
    string.split(market_socket_fixture.upgrade_headers(port), " ")
  assert process.is_alive(old_publisher)
  assert process.is_alive(feed.catalog)

  let expected_price = positive_float.from_float_unsafe(125.0)
  let expected_rate = Some(expected_price)
  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_json_with_timestamp(
      "BTC/USD",
      125,
      "2026-11-08T13:56:01.550875Z",
    )),
  )
  // The initial retry delay must not let a replacement start during cleanup.
  assert process.receive(feed.catalog_starts, scaled_retry_delay(1000) + 30)
    == Error(Nil)
  await_condition(fn() {
    case price_store.get_price(kraken.data.price_store, "BTC/USD") {
      Ok(entry) -> entry.price == expected_price
      Error(Nil) -> False
    }
  })
  refresh_converter()
  let assert SubscriptionUpdate(_, quote) =
    converter_websocket_fixture.decode_response(
      unwrap(process.receive(converter_frames, 1000)),
    )
  assert quote.rate == expected_rate
  assert process.is_alive(old_publisher)

  process.send(resume_cleanup, Nil)
  websocket_fixture.await_dead(feed.catalog)
  websocket_fixture.await_dead(old_publisher)
  websocket_fixture.await_dead(websocket_fixture.pid(market))
  let #(new_catalog, _) = unwrap(process.receive(feed.catalog_starts, 2000))
  assert new_catalog != feed.catalog
  let new_publisher = await_publisher(feed.service)
  assert publisher.process_id(new_publisher) != old_publisher
  assert market_upgrade_status(url) == 503

  complete_market_fetch(
    unwrap(process.receive(feed.fetches, 1000)),
    sample_market_listings(),
  )
  await_condition(fn() { publisher.is_ready(new_publisher) })
  use _, reconnected <- websocket_fixture.with_browser(url <> "/ws/market")
  assert market_frame(unwrap(process.receive(reconnected, 1000)))
    == #("snapshot", 1, 1)
  assert process.is_alive(websocket_fixture.pid(converter))
}

pub fn publisher_exit_waits_for_the_blocked_listings_worker_test() {
  use kraken, _ <- kraken_fixture.with_kraken
  use feed <- with_market_fixture(kraken.data)

  let fetch = unwrap(process.receive(feed.fetches, 1000))
  let worker = unwrap(process.subject_owner(fetch))
  use <- exception.defer(fn() { process.kill(worker) })

  // Delay the watcher so the test observes cleanup by the catalog itself.
  let watcher =
    fn() {
      case
        list.filter(monitoring_processes(worker), fn(pid) {
          pid != feed.catalog
        })
      {
        [watcher] -> Ok(watcher)
        _ -> Error(Nil)
      }
    }
    |> retry.attempt(100, 10)
    |> unwrap
  assert suspend_process(watcher)
  use <- exception.defer(fn() { process.kill(watcher) })

  process.kill(publisher.process_id(feed.publisher))
  websocket_fixture.await_dead(feed.catalog)
  assert !process.is_alive(worker)

  let replacement_fetch = unwrap(process.receive(feed.fetches, 2000))
  assert unwrap(process.subject_owner(replacement_fetch)) != worker
}

pub fn feed_backs_off_after_each_worker_exit_test() {
  use kraken, _ <- kraken_fixture.with_kraken
  use feed <- with_market_fixture(kraken.data)

  let first_failure_at = time.monotonic_time_ms()
  process.kill(feed.catalog)
  assert unwrap(process.receive(feed.retry_delays, 1000)) == 1000
  let #(first_catalog, first_started_at) =
    unwrap(process.receive(feed.catalog_starts, 1000))
  assert first_started_at - first_failure_at >= scaled_retry_delay(1000) - 1
  assert first_catalog != feed.catalog
  let first_publisher = await_publisher(feed.service)

  let second_failure_at = time.monotonic_time_ms()
  process.kill(publisher.process_id(first_publisher))
  assert unwrap(process.receive(feed.retry_delays, 1000)) == 2000
  let #(restarted_catalog, second_started_at) =
    unwrap(process.receive(feed.catalog_starts, 1000))
  assert second_started_at - second_failure_at >= scaled_retry_delay(2000) - 1
  assert restarted_catalog != first_catalog
  let restarted_publisher = await_publisher(feed.service)
  assert publisher.process_id(restarted_publisher)
    != publisher.process_id(first_publisher)
  assert process.is_alive(feed.supervisor)

  stop_supervisor(feed.supervisor)
  websocket_fixture.await_dead(restarted_catalog)
  websocket_fixture.await_dead(publisher.process_id(restarted_publisher))
  assert market_feed.current_publisher(feed.service) == None
}

pub fn overflowing_queue_disconnects_a_socket_that_cannot_handle_messages_test() {
  use kraken, requests <- kraken_fixture.with_kraken
  use feed <- with_market_fixture(kraken.data)
  use url, _ <- with_market_application(kraken.data, Some(feed.service))

  complete_market_fetch(
    unwrap(process.receive(feed.fetches, 1000)),
    sample_market_listings(),
  )
  await_condition(fn() { publisher.is_ready(feed.publisher) })
  assert_initial_market_tickers(requests)

  use stalled, frames <- websocket_fixture.with_browser(url <> "/ws/market")
  // A forced server-side disconnect can make Stratus exit abnormally.
  process.unlink(websocket_fixture.pid(stalled))
  assert market_frame(unwrap(process.receive(frames, 1000)))
    == #("snapshot", 1, 1)
  let assert [socket] =
    monitored_processes(publisher.process_id(feed.publisher))
  // Park the server process to model a writer that cannot receive a Close.
  system.suspend(socket)
  use <- exception.defer(fn() { process.kill(socket) })

  let assert [market_catalog.Entry(quote: Some(quote), ..) as bitcoin, ..rest] =
    market_feed_fixture.snapshot_entries()
  [2, 3, 4]
  |> list.each(fn(revision) {
    let quote =
      market_catalog.Quote(..quote, timestamp: quote.timestamp + revision)
    let entries = [market_catalog.Entry(..bitcoin, quote: Some(quote)), ..rest]
    publisher.publish(feed.publisher, entries)
  })

  websocket_fixture.await_dead(socket)
  websocket_fixture.await_dead(websocket_fixture.pid(stalled))
  use _, fresh_frames <- websocket_fixture.with_browser(url <> "/ws/market")
  assert market_frame(unwrap(process.receive(fresh_frames, 1000)))
    == #("snapshot", 1, 4)
  assert_no_additional_provider_work(feed, requests)
}

pub fn market_upgrade_against_exited_publisher_closes_with_websocket_frame_test() {
  // Exercises the race where the route checks is_ready, the publisher exits,
  // and Mist runs on_init after sending 101 Switching Protocols.
  let assert Ok(started) = publisher.start()
  websocket_fixture.stop_process(started.pid)

  use _, port <- websocket_fixture.with_http_application(fn(request) {
    market_websocket.upgrade(request, started.data, fn(_) { Nil })
  })

  repeat(20, fn() {
    let #(headers, body) =
      market_socket_fixture.upgrade_and_read_until_eof(port)
    assert string.starts_with(headers, "HTTP/1.1 101 ")
    assert body == <<0x88, 0x02, 0x03, 0xE8>>
  })
}

pub fn market_upgrade_across_publisher_disappearance_closes_cleanly_and_reconnect_gets_snapshot_test() {
  use kraken, requests <- kraken_fixture.with_kraken
  use feed <- with_market_fixture(kraken.data)
  let old_publisher = publisher.process_id(feed.publisher)
  let initialising = process.new_subject()
  let pause_after_monitor_installation = fn(current) {
    case publisher.process_id(current) == old_publisher {
      True -> {
        let resume = process.new_subject()
        process.send(initialising, #(process.self(), resume))
        process.receive_forever(resume)
      }
      False -> Nil
    }
  }

  use services <- with_market_services(kraken.data, Some(feed.service))
  use url, port <- websocket_fixture.with_http_application(fn(req) {
    case request.path_segments(req) {
      ["ws", "market"] ->
        market_websocket.handle_with_init_hook(
          req,
          services.market_feed,
          pause_after_monitor_installation,
        )
      _ -> router.route_request(req, "market-test-secret", services)
    }
  })
  use converter, converter_frames <- websocket_fixture.with_browser(
    url <> "/ws",
  )

  converter_websocket_fixture.subscribe(converter, [#("before", bitcoin_id)])
  let assert SubscriptionUpdate(_, _) =
    converter_websocket_fixture.decode_response(
      unwrap(process.receive(converter_frames, 1000)),
    )
  let assert kraken_fixture.TickerSubscribe(["BTC/USD"], _) =
    kraken_fixture.await_ticker_request(requests)

  complete_market_fetch(
    unwrap(process.receive(feed.fetches, 1000)),
    sample_market_listings(),
  )
  await_condition(fn() { publisher.is_ready(feed.publisher) })
  let assert kraken_fixture.TickerSubscribe(["ETH/USD"], _) =
    kraken_fixture.await_ticker_request(requests)

  let upgrade_result = process.new_subject()
  let client =
    process.spawn_unlinked(fn() {
      process.send(
        upgrade_result,
        market_socket_fixture.upgrade_and_read_until_eof(port),
      )
    })
  use <- exception.defer(fn() { websocket_fixture.stop_process(client) })

  // Keep initialisation blocked until the publisher's DOWN is queued, so
  // Mist has yet to hand off the socket when the publisher exits.
  let #(socket, resume) = unwrap(process.receive(initialising, 1000))
  process.kill(old_publisher)
  await_condition(fn() { has_process_down(socket, old_publisher) })
  process.send(resume, Nil)

  let #(headers, body) = unwrap(process.receive(upgrade_result, 2000))
  assert string.starts_with(headers, "HTTP/1.1 101 ")
  assert body == <<0x88, 0x02, 0x03, 0xE8>>

  websocket_fixture.await_dead(feed.catalog)
  websocket_fixture.await_dead(old_publisher)
  let assert kraken_fixture.TickerUnsubscribe(["ETH/USD"], _) =
    kraken_fixture.await_ticker_request(requests)

  let #(restarted_catalog, _) =
    unwrap(process.receive(feed.catalog_starts, 2000))
  assert restarted_catalog != feed.catalog
  let restarted_publisher = await_publisher(feed.service)
  assert publisher.process_id(restarted_publisher) != old_publisher
  complete_market_fetch(
    unwrap(process.receive(feed.fetches, 1000)),
    sample_market_listings(),
  )
  await_condition(fn() { publisher.is_ready(restarted_publisher) })
  let assert kraken_fixture.TickerSubscribe(["ETH/USD"], _) =
    kraken_fixture.await_ticker_request(requests)

  use _, reconnected_frames <- websocket_fixture.with_browser(
    url <> "/ws/market",
  )
  assert market_frame(unwrap(process.receive(reconnected_frames, 1000)))
    == #("snapshot", 1, 1)
  assert process.is_alive(websocket_fixture.pid(converter))
}

fn repeat(times: Int, run: fn() -> Nil) -> Nil {
  case times {
    0 -> Nil
    n -> {
      run()
      repeat(n - 1, run)
    }
  }
}

fn assert_market_failure_preserves_converter(
  failing_process: fn(MarketFixture) -> Pid,
) -> Nil {
  use kraken, requests <- kraken_fixture.with_kraken
  use feed <- with_market_fixture(kraken.data)
  use url, _ <- with_market_application(kraken.data, Some(feed.service))
  use browser, converter_frames <- websocket_fixture.with_browser(url <> "/ws")

  converter_websocket_fixture.subscribe(browser, [#("before", bitcoin_id)])
  let assert SubscriptionUpdate(_, _) =
    converter_websocket_fixture.decode_response(
      unwrap(process.receive(converter_frames, 1000)),
    )
  let assert kraken_fixture.TickerSubscribe(["BTC/USD"], _) =
    kraken_fixture.await_ticker_request(requests)

  complete_market_fetch(
    unwrap(process.receive(feed.fetches, 1000)),
    sample_market_listings(),
  )
  await_condition(fn() { publisher.is_ready(feed.publisher) })
  let assert kraken_fixture.TickerSubscribe(["ETH/USD"], _) =
    kraken_fixture.await_ticker_request(requests)
  use market, market_frames <- websocket_fixture.with_browser(
    url <> "/ws/market",
  )
  assert market_frame(unwrap(process.receive(market_frames, 1000)))
    == #("snapshot", 1, 1)

  // Reach a higher revision so reconnection also checks the new baseline.
  publisher.publish(feed.publisher, market_feed_fixture.snapshot_entries())
  assert market_frame(unwrap(process.receive(market_frames, 1000)))
    == #("delta", 1, 2)

  process.kill(failing_process(feed))
  websocket_fixture.await_dead(websocket_fixture.pid(market))
  assert market_upgrade_status(url) == 503
  websocket_fixture.await_dead(feed.catalog)
  websocket_fixture.await_dead(publisher.process_id(feed.publisher))
  let assert kraken_fixture.TickerUnsubscribe(["ETH/USD"], _) =
    kraken_fixture.await_ticker_request(requests)

  converter_websocket_fixture.subscribe(browser, [#("after", bitcoin_id)])
  let expected_id = subscription_id.from_string_unsafe("after")
  let assert Ok(_) =
    retry.attempt(
      fn() {
        case process.receive(converter_frames, 100) {
          Ok(text) ->
            case converter_websocket_fixture.decode_response(text) {
              SubscriptionUpdate(id, _) if id == expected_id -> Ok(Nil)
              _ -> Error(Nil)
            }
          Error(Nil) -> Error(Nil)
        }
      },
      10,
      0,
    )
  assert process.is_alive(websocket_fixture.pid(browser))

  let #(restarted_catalog, _) =
    unwrap(process.receive(feed.catalog_starts, 2000))
  assert restarted_catalog != feed.catalog
  let restarted_publisher = await_publisher(feed.service)
  assert publisher.process_id(restarted_publisher)
    != publisher.process_id(feed.publisher)
  assert market_upgrade_status(url) == 503
  complete_market_fetch(
    unwrap(process.receive(feed.fetches, 1000)),
    sample_market_listings(),
  )
  await_condition(fn() { publisher.is_ready(restarted_publisher) })
  let assert kraken_fixture.TickerSubscribe(["ETH/USD"], _) =
    kraken_fixture.await_ticker_request(requests)
  use _, reconnected_frames <- websocket_fixture.with_browser(
    url <> "/ws/market",
  )
  assert market_frame(unwrap(process.receive(reconnected_frames, 1000)))
    == #("snapshot", 1, 1)
}

type MarketFixture {
  MarketFixture(
    supervisor: Pid,
    service: MarketFeed,
    publisher: Publisher,
    catalog: Pid,
    catalog_starts: Subject(#(Pid, Int)),
    retry_delays: Subject(Int),
    fetches: Subject(
      Subject(
        Result(CmcResponse(List(CmcCryptoCurrencyListing)), CmcRequestError),
      ),
    ),
    listings_refreshes: Subject(fn() -> Nil),
  )
}

const retry_delay_divisor = 50

fn scaled_retry_delay(delay_ms: Int) -> Int {
  int.max(1, delay_ms / retry_delay_divisor)
}

fn with_market_fixture(
  kraken: kraken_session.SessionHandle,
  run: fn(MarketFixture) -> a,
) -> a {
  with_market_fixture_on_shutdown(kraken, fn() { Nil }, run)
}

fn with_market_fixture_on_shutdown(
  kraken: kraken_session.SessionHandle,
  cancel_kraken_refresh: fn() -> Nil,
  run: fn(MarketFixture) -> a,
) -> a {
  let started = process.new_subject()
  let retry_delays = process.new_subject()
  let fetches = process.new_subject()
  let listings_refreshes = process.new_subject()
  // Only apply the shutdown hook to the initial catalog so replacement
  // catalogs started during recovery do not stall test teardown.
  let assert Ok(cleanup_gate) =
    actor.new(True)
    |> actor.on_message(fn(active, reply) {
      process.send(reply, active)
      actor.continue(False)
    })
    |> actor.start
  use <- exception.defer(fn() {
    websocket_fixture.stop_process(cleanup_gate.pid)
  })
  let config =
    market_feed.Config(
      start_catalog: fn(name, on_publish) {
        let started_at = time.monotonic_time_ms()
        let on_cancel_refresh = case
          process.call(cleanup_gate.data, 1000, function.identity)
        {
          True -> cancel_kraken_refresh
          False -> fn() { Nil }
        }
        let dependencies =
          market_catalog.Dependencies(
            fetch_listings: fn() {
              let reply = process.new_subject()
              process.send(fetches, reply)
              process.new_selector()
              |> process.select(reply)
              |> process.selector_receive_forever
            },
            supports_symbol: pair_store.exists(kraken.pair_store, _),
            get_price: price_store.get_price(kraken.price_store, _),
            replace_ticker_interests: fn(symbols) {
              process.send(
                kraken.subject,
                kraken_session.ReplaceTickerInterests(process.self(), symbols),
              )
            },
            now_ms: time.system_time_ms,
            on_publish:,
          )
        let scheduler = fn(delay, callback) {
          case delay == 300_000 {
            True -> {
              process.send(listings_refreshes, callback)
              fn() { Nil }
            }
            False -> on_cancel_refresh
          }
        }
        market_catalog.start_with_dependencies(
          dependencies,
          logger.noop(),
          None,
          Some(name),
          Some(scheduler),
        )
        |> result.map(fn(catalog) {
          process.send(started, #(catalog.pid, started_at))
          catalog
        })
      },
      logger: logger.noop(),
      schedule_retry: fn(delay, retry) {
        process.send(retry_delays, delay)
        let timer = process.send_after(retry, scaled_retry_delay(delay), Nil)
        fn() {
          let _ = process.cancel_timer(timer)
          Nil
        }
      },
      worker_restart_intensity: 3,
      worker_restart_period_s: 60,
      on_start_worker: None,
    )

  let started_feed =
    market_feed.start_supervised_with_config(market_feed.new_names(), config)
    |> unwrap
  use <- exception.defer(fn() { stop_supervisor(started_feed.pid) })
  let service = started_feed.data
  let #(catalog, _) = unwrap(process.receive(started, 1000))
  let publisher = await_publisher(service)
  run(MarketFixture(
    started_feed.pid,
    service,
    publisher,
    catalog,
    started,
    retry_delays,
    fetches,
    listings_refreshes,
  ))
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

fn await_publisher(service: MarketFeed) -> Publisher {
  retry.attempt(
    fn() { option.to_result(market_feed.current_publisher(service), Nil) },
    100,
    10,
  )
  |> unwrap
}

fn with_market_application(
  kraken: kraken_session.SessionHandle,
  feed: Option(MarketFeed),
  run: fn(String, Int) -> a,
) -> a {
  with_market_application_with_scheduler(kraken, feed, None, run)
}

fn with_market_application_with_scheduler(
  kraken: kraken_session.SessionHandle,
  feed: Option(MarketFeed),
  subscriber_scheduler: Option(fn(Int, fn() -> Nil) -> Nil),
  run: fn(String, Int) -> a,
) -> a {
  use services <- with_market_services_with_scheduler(
    kraken,
    feed,
    subscriber_scheduler,
  )
  websocket_fixture.with_http_application(
    router.route_request(_, "market-test-secret", services),
    run,
  )
}

fn with_market_services(
  kraken: kraken_session.SessionHandle,
  feed: Option(MarketFeed),
  run: fn(Services) -> a,
) -> a {
  with_market_services_with_scheduler(kraken, feed, None, run)
}

fn with_market_services_with_scheduler(
  kraken: kraken_session.SessionHandle,
  feed: Option(MarketFeed),
  subscriber_scheduler: Option(fn(Int, fn() -> Nil) -> Nil),
  run: fn(Services) -> a,
) -> a {
  let cache_ready = process.new_subject()
  let cache_owner =
    process.spawn(fn() {
      let started =
        unwrap(
          currency_symbol_cache.start(
            currency_symbol_cache.new_name(),
            fn(_) { [] },
            fn(_) { Error(Nil) },
          ),
        )
      process.send(cache_ready, started.data)
      process.sleep_forever()
    })
  use <- exception.defer(fn() { websocket_fixture.stop_process(cache_owner) })
  let cache = unwrap(process.receive(cache_ready, 1000))
  let create_rate_subscriber = case subscriber_scheduler {
    Some(scheduler) ->
      converter_websocket_fixture.kraken_subscriber_factory_with_scheduler(
        kraken,
        process.new_subject(),
        scheduler,
      )
    None ->
      converter_websocket_fixture.kraken_subscriber_factory(
        kraken,
        process.new_subject(),
      )
  }
  let services =
    Services(
      currency_repository: CurrencyRepository(
        insert: fn(_) { panic },
        get_by_id: fn(_) { panic },
        get_by_symbol: fn(_) { panic },
        get_all: fn() { panic },
      ),
      currency_symbol_cache: cache,
      create_rate_subscriber:,
      market_feed: feed,
      logger_factory: logger.factory(),
    )
  run(services)
}

fn complete_market_fetch(
  reply: Subject(Result(CmcResponse(a), b)),
  listings: a,
) -> Nil {
  process.send(reply, Ok(CmcApiSuccess(CmcStatus(0, None), listings)))
}

fn sample_market_listings() -> List(CmcCryptoCurrencyListing) {
  cmc_listings.complete_listings([
    cmc_listings.listing(bitcoin_id, 1, []),
    cmc_listings.listing(ethereum_id, 2, []),
  ])
}

fn market_upgrade_status(url: String) -> Int {
  let req =
    request.to(url <> "/ws/market")
    |> unwrap
    |> request.set_header("connection", "Upgrade")
    |> request.set_header("upgrade", "websocket")
    |> request.set_header("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ==")
    |> request.set_header("sec-websocket-version", "13")
  let response =
    httpc.configure()
    |> httpc.timeout(1000)
    |> httpc.dispatch(req)
    |> unwrap
  response.status
}

fn market_frame(text: String) -> #(String, Int, Int) {
  let decoder = {
    use kind <- decode.field("type", decode.string)
    use version <- decode.field("version", decode.int)
    use revision <- decode.field("revision", decode.int)
    decode.success(#(kind, version, revision))
  }
  unwrap(json.parse(text, decoder))
}

fn assert_initial_market_tickers(
  requests: Subject(#(a, kraken_fixture.Request)),
) -> Nil {
  let assert kraken_fixture.TickerSubscribe(["BTC/USD", "ETH/USD"], _) =
    kraken_fixture.await_ticker_request(requests)
  Nil
}

fn assert_no_additional_provider_work(
  feed: MarketFixture,
  requests: Subject(#(a, kraken_fixture.Request)),
) -> Nil {
  kraken_fixture.assert_no_ticker_request(requests, 30)
  assert process.receive(feed.fetches, 0) == Error(Nil)
}

fn await_condition(condition: fn() -> Bool) -> Nil {
  fn() {
    case condition() {
      True -> Ok(Nil)
      False -> Error(Nil)
    }
  }
  |> retry.attempt(100, 10)
  |> unwrap
}

@external(erlang, "process_test_ffi", "monitored_processes")
fn monitored_processes(pid: Pid) -> List(Pid)

@external(erlang, "process_test_ffi", "monitoring_processes")
fn monitoring_processes(pid: Pid) -> List(Pid)

@external(erlang, "process_test_ffi", "has_process_down")
fn has_process_down(pid: Pid, target: Pid) -> Bool

fn unwrap(value: Result(a, b)) -> a {
  let assert Ok(value) = value
  value
}

@external(erlang, "erlang", "suspend_process")
fn suspend_process(pid: Pid) -> Bool
