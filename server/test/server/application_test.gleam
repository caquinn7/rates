import exception
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/http/request
import gleam/httpc
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import glight
import server/application
import server/application/lifecycle
import server/converter/rate_subscriber
import server/converter/rate_subscriber/config as rate_subscriber_config
import server/converter/rate_subscriber/factory.{RateSubscriberFactory}
import server/converter/rate_subscriber/kraken_interface
import server/currencies/currency_service
import server/currencies/currency_symbol_cache
import server/integrations/coin_market_cap/client.{
  type CmcRequestError, type CmcResponse, CmcApiSuccess, CmcStatus,
}
import server/integrations/coin_market_cap/cmc_crypto_currency_listing.{
  type CmcCryptoCurrencyListing,
}
import server/integrations/kraken/client as kraken_client
import server/integrations/kraken/price_store
import server/market_feed
import server/market_feed/catalog
import server/market_feed/entry.{type Entry}
import server/market_feed/publisher
import server/support/cmc_listings
import server/support/converter_websocket_fixture.{
  bitcoin_id, ethereum_id, usd_id,
}
import server/support/kraken_fixture
import server/support/market_socket_fixture
import server/support/rate_fixture
import server/support/websocket_fixture
import server/utils/logger.{type LogEntry}
import server/utils/retry
import server/utils/time
import server/web/router
import shared/client_log_level.{Debug}
import shared/currency.{Crypto, Fiat}
import shared/numbers/positive_float
import shared/subscriptions/websocket_response.{SubscriptionUpdate}

type CatalogAction {
  StartCatalog(hold_cleanup: Bool)
  FailCatalogStart
}

type CatalogAttempt {
  CatalogAttempt(
    pair_supervisor: Pid,
    worker: Pid,
    publisher: Pid,
    reply: Subject(CatalogAction),
  )
}

type AppHarness {
  AppHarness(
    app: lifecycle.Application,
    mist_starts: Subject(#(Pid, Int)),
    logs: Subject(LogEntry),
    store_starts: Subject(Pid),
    cache_starts: Subject(Pid),
    kraken_starts: Subject(#(Pid, kraken_client.KrakenClient)),
    feed_names: Subject(market_feed.Names),
    feed_attempts: Subject(CatalogAttempt),
    feed_catalogs: Subject(Pid),
    feed_fetches: Subject(
      Subject(
        Result(CmcResponse(List(CmcCryptoCurrencyListing)), CmcRequestError),
      ),
    ),
    feed_cleanups: Subject(Subject(Nil)),
    feed_retries: Subject(#(Int, Subject(Nil))),
    feed_retry_cancelled: Subject(Nil),
    subscriber_refreshes: Subject(fn() -> Nil),
  )
}

type HarnessConfig {
  HarnessConfig(
    market_feed_enabled: Bool,
    fail_feed_startup: Bool,
    manual_feed_retries: Bool,
    worker_restart_intensity: Int,
  )
}

fn default_harness_config() -> HarnessConfig {
  HarnessConfig(
    market_feed_enabled: True,
    fail_feed_startup: False,
    manual_feed_retries: False,
    worker_restart_intensity: 3,
  )
}

pub fn feed_disabled_serves_converter_and_returns_503_for_market_test() {
  use kraken_server, kraken_url <- kraken_fixture.with_server([])
  use harness <- with_app(
    kraken_url,
    HarnessConfig(..default_harness_config(), market_feed_enabled: False),
  )

  let #(_, port) = receive(harness.mist_starts, 2000)
  let _ = kraken_fixture.await_open(kraken_server, 0)
  let #(_, kraken) = receive(harness.kraken_starts, 2000)
  await_kraken_pairs(kraken)
  let url = base_url(port)

  assert market_upgrade_status(url) == 503
  let assert Ok(req) = request.to(url <> "/")
  let assert Ok(home_response) =
    httpc.configure()
    |> httpc.timeout(2000)
    |> httpc.dispatch(req)
  assert home_response.status == 200
  assert string.contains(home_response.body, "\"client_log_level\":\"debug\"")
  assert http_status(url <> "/api/currencies?symbol=BTC") == 200
  assert http_status(url <> "/ws") == 404

  use browser, frames <- websocket_fixture.with_browser(url <> "/ws/converter")
  converter_websocket_fixture.subscribe(browser, [#("btc", bitcoin_id)])
  let assert SubscriptionUpdate(_, _) =
    converter_websocket_fixture.decode_response(receive(frames, 2000))
}

pub fn feed_startup_failure_preserves_converter_and_logs_error_test() {
  use kraken_server, kraken_url <- kraken_fixture.with_server([])
  use harness <- with_app(
    kraken_url,
    HarnessConfig(..default_harness_config(), fail_feed_startup: True),
  )

  let #(_, port) = receive(harness.mist_starts, 2000)
  let _ = kraken_fixture.await_open(kraken_server, 0)
  let #(_, kraken) = receive(harness.kraken_starts, 2000)
  await_kraken_pairs(kraken)
  let url = base_url(port)

  assert await_error_log(harness.logs, "Could not start market feed")
  assert market_upgrade_status(url) == 503

  use browser, frames <- websocket_fixture.with_browser(url <> "/ws/converter")
  converter_websocket_fixture.subscribe(browser, [#("btc", bitcoin_id)])
  let assert SubscriptionUpdate(_, _) =
    converter_websocket_fixture.decode_response(receive(frames, 2000))
}

pub fn worker_crash_recovers_feed_while_same_converter_receives_quotes_test() {
  use kraken_server, kraken_url <- kraken_fixture.with_server([])
  use harness <- with_app(kraken_url, default_harness_config())

  let #(_, port) = receive(harness.mist_starts, 2000)
  let opened = kraken_fixture.await_open(kraken_server, 0)
  let #(_, kraken) = receive(harness.kraken_starts, 2000)
  await_kraken_pairs(kraken)
  let url = base_url(port)

  let feed = market_feed.lookup_feed(receive(harness.feed_names, 2000))
  let first_attempt = receive(harness.feed_attempts, 2000)
  let first_catalog =
    start_and_ready_feed_holding_cleanup(harness, first_attempt, port)

  use converter, converter_frames <- websocket_fixture.with_browser(
    url <> "/ws/converter",
  )
  converter_websocket_fixture.subscribe(converter, [#("btc", bitcoin_id)])
  let assert SubscriptionUpdate(_, _) =
    converter_websocket_fixture.decode_response(receive(converter_frames, 2000))
  let refresh_converter = receive(harness.subscriber_refreshes, 1000)

  use market, market_frames <- websocket_fixture.with_browser(
    url <> "/ws/market",
  )
  assert market_frame(receive(market_frames, 2000)) == #("snapshot", 1, 1)

  // Crash FeedWorker while catalog cleanup is held. Old pair must finish
  // draining before the replacement worker starts a new pair.
  process.kill(first_attempt.worker)
  let resume_cleanup = receive(harness.feed_cleanups, 2000)
  use <- exception.defer(fn() { process.send(resume_cleanup, Nil) })

  assert market_upgrade_status(url) == 503
  assert process.is_alive(first_catalog)
  assert process.is_alive(first_attempt.publisher)
  assert process.receive(harness.feed_attempts, 40) == Error(Nil)

  // The same converter connection keeps receiving fresh Kraken quotes during recovery.
  let expected_price = rate_fixture.rate(123.0)
  let expected_rate = Some(expected_price)
  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_json_with_timestamp(
      "BTC/USD",
      123,
      "2026-11-08T13:56:01.550875Z",
    )),
  )
  // Wait for Kraken to store the new price before triggering a converter update.
  await_kraken_price_value(kraken, "BTC/USD", expected_price)
  refresh_converter()
  let assert SubscriptionUpdate(_, quote) =
    converter_websocket_fixture.decode_response(receive(converter_frames, 2000))
  assert quote.rate == expected_rate
  assert process.is_alive(first_attempt.publisher)

  // Release cleanup; replacement worker starts a fresh pair and serves snapshots.
  process.send(resume_cleanup, Nil)
  websocket_fixture.await_dead(first_catalog)
  websocket_fixture.await_dead(first_attempt.publisher)
  websocket_fixture.await_dead(websocket_fixture.pid(market))

  let replacement = receive(harness.feed_attempts, 2000)
  assert replacement.worker != first_attempt.worker
  assert replacement.publisher != first_attempt.publisher
  process.send(replacement.reply, StartCatalog(hold_cleanup: False))
  let replacement_catalog = receive(harness.feed_catalogs, 2000)
  assert replacement_catalog != first_catalog
  // The start and fetch signals can arrive before the feed registers its
  // publisher. Hold the fetch until registration to check the unready route.
  let fetch_reply = receive(harness.feed_fetches, 2000)
  let assert Ok(replacement_publisher) =
    retry.attempt(
      fn() {
        case market_feed.current_publisher(feed) {
          Some(current) ->
            case publisher.process_id(current) == replacement.publisher {
              True -> Ok(current)
              False -> Error(Nil)
            }
          None -> Error(Nil)
        }
      },
      100,
      10,
    )
  assert !publisher.is_ready(replacement_publisher)
  assert market_upgrade_status(url) == 503
  process.send(
    fetch_reply,
    Ok(CmcApiSuccess(CmcStatus(0, None), sample_market_listings())),
  )
  let assert Ok(Nil) =
    retry.attempt(
      fn() {
        case publisher.is_ready(replacement_publisher) {
          True -> Ok(Nil)
          False -> Error(Nil)
        }
      },
      100,
      10,
    )

  use _, fresh_frames <- websocket_fixture.with_browser(url <> "/ws/market")
  assert market_frame(receive(fresh_frames, 2000)) == #("snapshot", 1, 1)
  assert process.is_alive(websocket_fixture.pid(converter))
}

pub fn feed_launcher_crash_recovers_market_without_restarting_mist_test() {
  use kraken_server, kraken_url <- kraken_fixture.with_server([])
  use harness <- with_app(kraken_url, default_harness_config())

  let #(mist_sup, port) = receive(harness.mist_starts, 2000)
  let _ = kraken_fixture.await_open(kraken_server, 0)
  let #(kraken_pid, kraken) = receive(harness.kraken_starts, 2000)
  await_kraken_pairs(kraken)
  let url = base_url(port)

  let first_attempt = receive(harness.feed_attempts, 2000)
  let first_catalog =
    start_and_ready_feed_holding_cleanup(harness, first_attempt, port)

  use converter, converter_frames <- websocket_fixture.with_browser(
    url <> "/ws/converter",
  )
  converter_websocket_fixture.subscribe(converter, [#("btc", bitcoin_id)])
  let assert SubscriptionUpdate(_, _) =
    converter_websocket_fixture.decode_response(receive(converter_frames, 2000))

  use market, market_frames <- websocket_fixture.with_browser(
    url <> "/ws/market",
  )
  assert market_frame(receive(market_frames, 2000)) == #("snapshot", 1, 1)

  // Kill FeedLauncher while Mist and the live market feed pair are running.
  // OptionalFeedSupervisor (OneForAll) stops FeedWorker immediately (503) and
  // drains the old pair before restarting the market feed, leaving Mist and
  // Kraken untouched.
  let assert [first_feed_sup] = linked_processes(first_attempt.worker)
  let first_launcher = await_single_monitor(first_feed_sup)
  process.kill(first_launcher)
  websocket_fixture.await_dead(first_launcher)

  let resume_cleanup = receive(harness.feed_cleanups, 2000)
  use <- exception.defer(fn() { process.send(resume_cleanup, Nil) })

  assert market_upgrade_status(url) == 503
  assert process.is_alive(first_catalog)
  assert process.is_alive(mist_sup)
  assert process.is_alive(kraken_pid)
  assert process.is_alive(websocket_fixture.pid(converter))
  assert process.receive(harness.mist_starts, 25) == Error(Nil)
  assert process.receive(harness.feed_attempts, 40) == Error(Nil)

  process.send(resume_cleanup, Nil)
  websocket_fixture.await_dead(first_catalog)
  websocket_fixture.await_dead(first_attempt.publisher)
  websocket_fixture.await_dead(websocket_fixture.pid(market))

  let replacement = receive(harness.feed_attempts, 2000)
  assert replacement.worker != first_attempt.worker
  assert replacement.publisher != first_attempt.publisher
  let assert [second_feed_sup] = linked_processes(replacement.worker)
  let second_launcher = await_single_monitor(second_feed_sup)
  assert second_launcher != first_launcher

  let _ = start_and_ready_feed(harness, replacement, port)

  use _, recovered_frames <- websocket_fixture.with_browser(url <> "/ws/market")
  assert market_frame(receive(recovered_frames, 2000)) == #("snapshot", 1, 1)
  assert process.is_alive(mist_sup)
  assert process.is_alive(kraken_pid)
  assert process.is_alive(websocket_fixture.pid(converter))
  assert process.receive(harness.mist_starts, 25) == Error(Nil)
}

pub fn repeated_worker_crashes_exhaust_budget_and_keep_converter_live_test() {
  use kraken_server, kraken_url <- kraken_fixture.with_server([])
  use harness <- with_app(
    kraken_url,
    HarnessConfig(..default_harness_config(), worker_restart_intensity: 2),
  )

  let #(_, port) = receive(harness.mist_starts, 2000)
  let _ = kraken_fixture.await_open(kraken_server, 0)
  let #(_, kraken) = receive(harness.kraken_starts, 2000)
  await_kraken_pairs(kraken)
  let url = base_url(port)

  // Intensity 2 allows 2 restarts; the 3rd crash exhausts the budget.
  [1, 2, 3]
  |> list.each(fn(_) {
    let attempt = receive(harness.feed_attempts, 2000)
    process.kill(attempt.worker)
    process.send(attempt.reply, FailCatalogStart)
  })

  assert await_error_log(
    harness.logs,
    "Market feed supervisor stopped; market feed unavailable until restart",
  )
  assert process.is_alive(lifecycle.pid(harness.app))
  assert market_upgrade_status(url) == 503
  assert process.receive(harness.feed_attempts, 40) == Error(Nil)

  use converter, frames <- websocket_fixture.with_browser(
    url <> "/ws/converter",
  )
  converter_websocket_fixture.subscribe(converter, [#("btc", bitcoin_id)])
  let assert SubscriptionUpdate(_, _) =
    converter_websocket_fixture.decode_response(receive(frames, 2000))
}

pub fn mist_restart_preserves_feed_and_releases_converter_kraken_interest_test() {
  use kraken_server, kraken_url <- kraken_fixture.with_server([])
  use harness <- with_app(kraken_url, default_harness_config())

  let #(mist_sup, first_port) = receive(harness.mist_starts, 2000)
  let _ = kraken_fixture.await_open(kraken_server, 0)
  let #(kraken_pid, kraken) = receive(harness.kraken_starts, 2000)
  await_kraken_pairs(kraken)

  let attempt = receive(harness.feed_attempts, 2000)
  let catalog_pid = start_and_ready_feed(harness, attempt, first_port)
  let assert kraken_fixture.TickerSubscribe(["BTC/USD", "ETH/USD"], _) =
    kraken_fixture.await_ticker_request(kraken_server.requests)

  // Connect converter on BTC/USD (already subscribed by feed) and open market socket.
  use converter, converter_frames <- websocket_fixture.with_browser(
    base_url(first_port) <> "/ws/converter",
  )
  // Mist restart closes sockets abruptly, which causes Stratus to exit abnormally.
  process.unlink(websocket_fixture.pid(converter))
  converter_websocket_fixture.subscribe(converter, [#("btc", bitcoin_id)])
  let assert SubscriptionUpdate(_, _) =
    converter_websocket_fixture.decode_response(receive(converter_frames, 2000))

  use market, market_frames <- websocket_fixture.with_browser(
    base_url(first_port) <> "/ws/market",
  )
  process.unlink(websocket_fixture.pid(market))
  assert market_frame(receive(market_frames, 2000)) == #("snapshot", 1, 1)

  // Kill the Mist supervisor directly using the PID reported by on_mist_started.
  process.kill(mist_sup)

  // Mist restarts on a new ephemeral port; Kraken and the market feed stay untouched.
  let #(second_mist_sup, second_port) = receive(harness.mist_starts, 2000)
  assert second_mist_sup != mist_sup
  assert process.is_alive(kraken_pid)
  assert process.is_alive(attempt.worker)
  assert process.is_alive(attempt.publisher)
  assert process.is_alive(catalog_pid)
  assert process.receive(harness.feed_attempts, 30) == Error(Nil)
  assert process.receive(harness.kraken_starts, 0) == Error(Nil)
  websocket_fixture.await_dead(websocket_fixture.pid(market))

  // Reconnecting to /ws/market serves from the same live publisher.
  use _, reconnected_frames <- websocket_fixture.with_browser(
    base_url(second_port) <> "/ws/market",
  )
  assert market_frame(receive(reconnected_frames, 2000)) == #("snapshot", 1, 1)

  // Prove the old converter's BTC/USD Kraken interest did not leak on Mist restart:
  // stopping the market catalog must unsubscribe both BTC/USD and ETH/USD.
  process.kill(catalog_pid)
  let assert kraken_fixture.TickerUnsubscribe(unsubscribed, _) =
    kraken_fixture.await_ticker_request(kraken_server.requests)
  assert unsubscribed == ["BTC/USD", "ETH/USD"]
}

pub fn isolated_cache_restart_does_not_restart_kraken_or_mist_test() {
  use kraken_server, kraken_url <- kraken_fixture.with_server([])
  use harness <- with_app(
    kraken_url,
    HarnessConfig(..default_harness_config(), market_feed_enabled: False),
  )

  let #(_, port) = receive(harness.mist_starts, 2000)
  let _ = kraken_fixture.await_open(kraken_server, 0)
  let store_pid = receive(harness.store_starts, 2000)
  let first_cache = receive(harness.cache_starts, 2000)
  let #(kraken_pid, _) = receive(harness.kraken_starts, 2000)

  process.kill(first_cache)
  let second_cache = receive(harness.cache_starts, 2000)
  assert second_cache != first_cache
  assert process.is_alive(store_pid)
  assert process.is_alive(kraken_pid)
  assert process.receive(harness.store_starts, 30) == Error(Nil)
  assert process.receive(harness.kraken_starts, 0) == Error(Nil)
  assert process.receive(harness.mist_starts, 0) == Error(Nil)

  // Existing Mist router resolves the replacement named cache.
  assert http_status(base_url(port) <> "/api/currencies?symbol=SOL") == 200
}

pub fn shared_service_restarts_rebuild_runtime_with_fresh_handles_test() {
  use kraken_server, kraken_url <- kraken_fixture.with_server([])
  use harness <- with_app(kraken_url, default_harness_config())

  let #(_, first_port) = receive(harness.mist_starts, 2000)
  let first_feed_names = receive(harness.feed_names, 2000)
  let _ = kraken_fixture.await_open(kraken_server, 0)
  let first_store = receive(harness.store_starts, 2000)
  let #(first_kraken, first_kraken_client) =
    receive(harness.kraken_starts, 2000)
  await_kraken_pairs(first_kraken_client)
  let first_attempt = receive(harness.feed_attempts, 2000)
  let _ = start_and_ready_feed(harness, first_attempt, first_port)

  // 1. Kill KrakenSession -> RestForOne rebuilds Kraken and RuntimeSupervisor
  //    without reloading CurrencyStoreOwner, reusing pre-allocated feed names.
  process.kill(first_kraken)
  let #(second_kraken, second_kraken_client) =
    receive(harness.kraken_starts, 5000)
  let second_opened = kraken_fixture.await_open(kraken_server, 1)
  await_kraken_pairs(second_kraken_client)
  let second_feed_names = receive(harness.feed_names, 5000)
  let #(_, second_port) = receive(harness.mist_starts, 5000)
  assert second_feed_names == first_feed_names
  assert second_kraken != first_kraken
  assert process.is_alive(first_store)
  assert process.receive(harness.store_starts, 25) == Error(Nil)

  let second_attempt = receive(harness.feed_attempts, 5000)
  let _ = start_and_ready_feed(harness, second_attempt, second_port)
  assert option.is_some(
    market_feed.current_publisher(market_feed.lookup_feed(first_feed_names)),
  )
  let assert kraken_fixture.TickerSubscribe(["BTC/USD", "ETH/USD"], _) =
    await_ticker_subscribe_on(kraken_server.requests, 1)
  process.send(
    second_opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_json("BTC/USD", 101)),
  )
  await_kraken_price(second_kraken_client, "BTC/USD")
  assert_all_endpoints_healthy(second_port)

  // 2. Kill CurrencyStoreOwner -> CurrencySupervisor shuts down (AnySignificant)
  //    -> RestForOne rebuilds Currency, Kraken, and RuntimeSupervisor with fresh
  //    handles while still reusing the same pre-allocated feed names.
  process.kill(first_store)
  let second_store = receive(harness.store_starts, 5000)
  let #(third_kraken, third_kraken_client) =
    receive(harness.kraken_starts, 5000)
  let third_opened = kraken_fixture.await_open(kraken_server, 2)
  await_kraken_pairs(third_kraken_client)
  let third_feed_names = receive(harness.feed_names, 5000)
  let #(_, third_port) = receive(harness.mist_starts, 5000)
  assert third_feed_names == first_feed_names
  assert second_store != first_store
  assert third_kraken != second_kraken
  assert first_port != third_port

  let third_attempt = receive(harness.feed_attempts, 5000)
  let _ = start_and_ready_feed(harness, third_attempt, third_port)
  assert option.is_some(
    market_feed.current_publisher(market_feed.lookup_feed(first_feed_names)),
  )
  let assert kraken_fixture.TickerSubscribe(["BTC/USD", "ETH/USD"], _) =
    await_ticker_subscribe_on(kraken_server.requests, 2)
  process.send(
    third_opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_json("BTC/USD", 102)),
  )
  await_kraken_price(third_kraken_client, "BTC/USD")
  assert_all_endpoints_healthy(third_port)
}

pub fn root_shutdown_drains_feed_cleanup_and_cancels_pending_retries_test() {
  // Case A: Shutdown while catalog cleanup is pending.
  {
    use kraken_server, kraken_url <- kraken_fixture.with_server([])
    use harness <- with_app(kraken_url, default_harness_config())

    let #(_, port) = receive(harness.mist_starts, 2000)
    let _ = kraken_fixture.await_open(kraken_server, 0)
    let #(kraken_pid, _) = receive(harness.kraken_starts, 2000)
    let attempt = receive(harness.feed_attempts, 2000)
    let catalog_pid =
      start_and_ready_feed_holding_cleanup(harness, attempt, port)

    // In application_test, hold_cleanup pauses catalog shutdown for up to 5s.
    // Request root shutdown from a separate process without unlinking and
    // verify Mist stops first while catalog cleanup holds OptionalFeedSupervisor
    // open and Kraken remains alive.
    let stopped = process.new_subject()
    let _ =
      process.spawn_unlinked(fn() {
        lifecycle.stop(harness.app)
        process.send(stopped, Nil)
      })

    // While catalog cleanup is blocked, Kraken must still be alive so the
    // catalog can release its ticker interests before Kraken stops.
    let resume_cleanup = receive(harness.feed_cleanups, 5000)
    assert process.is_alive(catalog_pid)
    assert process.is_alive(kraken_pid)

    process.send(resume_cleanup, Nil)
    let _ = receive(stopped, 5000)
    assert !process.is_alive(lifecycle.pid(harness.app))
    assert !process.is_alive(catalog_pid)
    assert !process.is_alive(attempt.publisher)
    assert !process.is_alive(kraken_pid)
  }

  // Case B: Shutdown while a pair retry timer is pending cancels the retry.
  {
    use kraken_server, kraken_url <- kraken_fixture.with_server([])
    use harness <- with_app(
      kraken_url,
      HarnessConfig(..default_harness_config(), manual_feed_retries: True),
    )

    let _ = receive(harness.mist_starts, 2000)
    let _ = kraken_fixture.await_open(kraken_server, 0)
    let attempt = receive(harness.feed_attempts, 2000)
    process.send(attempt.reply, FailCatalogStart)
    let #(_, resume_retry) = receive(harness.feed_retries, 2000)

    lifecycle.stop(harness.app)
    let _ = receive(harness.feed_retry_cancelled, 5000)
    process.send(resume_retry, Nil)
    assert !process.is_alive(lifecycle.pid(harness.app))
    assert process.receive(harness.feed_attempts, 30) == Error(Nil)
  }
}

pub fn stop_is_idempotent_test() {
  use kraken_server, kraken_url <- kraken_fixture.with_server([])
  use harness <- with_app(
    kraken_url,
    HarnessConfig(..default_harness_config(), market_feed_enabled: False),
  )

  let _ = receive(harness.mist_starts, 2000)
  let _ = kraken_fixture.await_open(kraken_server, 0)

  // Stopping from another process, then repeatedly from the owning process,
  // must succeed cleanly without crashing linked callers.
  let remote_done = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      lifecycle.stop(harness.app)
      process.send(remote_done, Nil)
    })
  let _ = receive(remote_done, 5000)
  assert !process.is_alive(lifecycle.pid(harness.app))

  lifecycle.stop(harness.app)
  lifecycle.stop(harness.app)
  assert !process.is_alive(lifecycle.pid(harness.app))
}

fn assert_all_endpoints_healthy(port: Int) -> Nil {
  let url = base_url(port)
  assert http_status(url <> "/") == 200
  assert http_status(url <> "/api/currencies?symbol=BTC") == 200

  use converter, converter_frames <- websocket_fixture.with_browser(
    url <> "/ws/converter",
  )
  process.unlink(websocket_fixture.pid(converter))
  converter_websocket_fixture.subscribe(converter, [#("btc", bitcoin_id)])
  let assert SubscriptionUpdate(_, _) =
    converter_websocket_fixture.decode_response(receive(converter_frames, 2000))

  use market, market_frames <- websocket_fixture.with_browser(
    url <> "/ws/market",
  )
  process.unlink(websocket_fixture.pid(market))
  assert market_frame(receive(market_frames, 2000)) == #("snapshot", 1, 1)
}

fn with_app(
  kraken_url: String,
  config: HarnessConfig,
  run: fn(AppHarness) -> a,
) -> a {
  let mist_starts = process.new_subject()
  let logs = process.new_subject()
  let store_starts = process.new_subject()
  let cache_starts = process.new_subject()
  let kraken_starts = process.new_subject()
  let feed_names = process.new_subject()
  let feed_attempts = process.new_subject()
  let feed_catalogs = process.new_subject()
  let feed_fetches = process.new_subject()
  let feed_cleanups = process.new_subject()
  let feed_retries = process.new_subject()
  let feed_retry_cancelled = process.new_subject()
  let subscriber_refreshes = process.new_subject()

  let test_logger_factory =
    logger.factory_with_sink(glight.Error, fn(entry) {
      process.send(logs, entry)
    })

  let currencies = [
    Crypto(bitcoin_id, "Bitcoin", "BTC", Some(1)),
    Crypto(ethereum_id, "Ethereum", "ETH", Some(2)),
    Fiat(usd_id, "United States Dollar", "USD", "$"),
  ]
  let solana = Crypto(5426, "Solana", "SOL", Some(5))

  let options =
    application.Options(
      bind: "127.0.0.1",
      port: 0,
      router_config: router.Config(
        secret_key_base: "test-secret-key-base",
        client_log_level: Debug,
      ),
      cmc_api_key: "test-cmc-key",
      logger_factory: test_logger_factory,
      market_feed_enabled: config.market_feed_enabled,
      on_mist_started: Some(fn(pid, port) {
        process.send(mist_starts, #(pid, port))
      }),
      currency_child: fn(hooks) {
        currency_service.supervised_with_dependencies(
          fn() {
            process.send(store_starts, process.self())
            Ok(currencies)
          },
          fn(name, repo) {
            currency_symbol_cache.start(name, repo.get_by_symbol, fn(symbol) {
              case symbol {
                "SOL" -> {
                  repo.insert([solana])
                  Ok([solana])
                }
                _ -> Error(Nil)
              }
            })
            |> result.map(fn(started) {
              process.send(cache_starts, started.pid)
              started
            })
          },
          logger.with_source(test_logger_factory, "currency_service"),
          hooks,
        )
      },
      start_kraken: fn() {
        kraken_client.start_with_config(
          logger.with_source(test_logger_factory, "kraken"),
          price_store.new,
          kraken_url,
          kraken_fixture.config(),
        )
        |> result.map(fn(started) {
          process.send(kraken_starts, #(started.pid, started.data))
          started
        })
      },
      create_rate_subscriber_factory: fn(repo, kraken) {
        let interface = kraken_interface.new(kraken)
        use sub_config <- result.map(rate_subscriber_config.new(
          repo.get_by_id,
          interface,
          fn(_) { panic as "Kraken fixture must supply the price" },
          1000,
          logger.with_source(test_logger_factory, "subscriber"),
        ))
        RateSubscriberFactory(start: fn(id, reply_to) {
          rate_subscriber.start_with_scheduler(
            id,
            reply_to,
            sub_config,
            fn(_, refresh) { process.send(subscriber_refreshes, refresh) },
          )
        })
      },
      optional_feed_child: fn(names, kraken) {
        process.send(feed_names, names)
        let schedule_retry = case config.manual_feed_retries {
          True -> fn(delay, retry_subject) {
            process.send(feed_retries, #(delay, retry_subject))
            fn() { process.send(feed_retry_cancelled, Nil) }
          }
          False -> fn(delay, retry_subject) {
            let timer = process.send_after(retry_subject, delay, Nil)
            fn() {
              let _ = process.cancel_timer(timer)
              Nil
            }
          }
        }

        let feed = market_feed.lookup_feed(names)
        let feed_config =
          market_feed.Config(
            start_catalog: fn(name, on_publish) {
              let pair_supervisor = process.self()
              let assert Some(worker) = market_feed.worker_pid(feed)
              let assert [publisher] =
                list.filter(linked_processes(pair_supervisor), fn(pid) {
                  linked_processes(pid) == [pair_supervisor]
                })
              let reply = process.new_subject()
              process.send(
                feed_attempts,
                CatalogAttempt(pair_supervisor:, worker:, publisher:, reply:),
              )
              case process.receive(reply, 5000) {
                Ok(StartCatalog(hold_cleanup:)) ->
                  start_catalog_for_kraken(
                    kraken,
                    name,
                    on_publish,
                    feed_fetches,
                    feed_cleanups,
                    hold_cleanup,
                  )
                  |> result.map(fn(started) {
                    process.send(feed_catalogs, started.pid)
                    started
                  })
                Ok(FailCatalogStart) | Error(Nil) ->
                  Error(catalog.InvalidRefreshInterval)
              }
            },
            logger: logger.with_source(test_logger_factory, "market_feed"),
            schedule_retry:,
            worker_restart_intensity: config.worker_restart_intensity,
            worker_restart_period_s: 60,
            on_start_worker: case config.fail_feed_startup {
              True ->
                Some(fn() { Error(actor.InitFailed("injected feed failure")) })
              False -> None
            },
          )
        market_feed.supervised_optional_with_config(feed_config, names)
      },
    )

  let assert Ok(app) = application.start_with_options(options)
  use <- exception.defer(fn() { lifecycle.stop(app) })

  run(AppHarness(
    app:,
    mist_starts:,
    logs:,
    store_starts:,
    cache_starts:,
    kraken_starts:,
    feed_names:,
    feed_attempts:,
    feed_catalogs:,
    feed_fetches:,
    feed_cleanups:,
    feed_retries:,
    feed_retry_cancelled:,
    subscriber_refreshes:,
  ))
}

fn start_and_ready_feed(
  harness: AppHarness,
  attempt: CatalogAttempt,
  port: Int,
) -> Pid {
  start_and_ready_feed_with_cleanup(harness, attempt, port, False)
}

fn start_and_ready_feed_holding_cleanup(
  harness: AppHarness,
  attempt: CatalogAttempt,
  port: Int,
) -> Pid {
  start_and_ready_feed_with_cleanup(harness, attempt, port, True)
}

fn start_and_ready_feed_with_cleanup(
  harness: AppHarness,
  attempt: CatalogAttempt,
  port: Int,
  hold_cleanup: Bool,
) -> Pid {
  process.send(attempt.reply, StartCatalog(hold_cleanup:))
  let catalog_pid = receive(harness.feed_catalogs, 2000)
  let fetch_reply = receive(harness.feed_fetches, 2000)
  process.send(
    fetch_reply,
    Ok(CmcApiSuccess(CmcStatus(0, None), sample_market_listings())),
  )
  let assert Ok(Nil) =
    retry.attempt(
      fn() {
        case
          string.starts_with(
            market_socket_fixture.upgrade_headers(port),
            "HTTP/1.1 101 ",
          )
        {
          True -> Ok(Nil)
          False -> Error(Nil)
        }
      },
      100,
      10,
    )
  catalog_pid
}

fn start_catalog_for_kraken(
  kraken: kraken_client.KrakenClient,
  name: process.Name(Nil),
  on_publish: fn(List(Entry)) -> Nil,
  fetches: Subject(
    Subject(
      Result(CmcResponse(List(CmcCryptoCurrencyListing)), CmcRequestError),
    ),
  ),
  cleanups: Subject(Subject(Nil)),
  hold_cleanup: Bool,
) -> Result(actor.Started(Nil), catalog.StartError) {
  let dependencies =
    catalog.Dependencies(
      fetch_listings: fn() {
        let reply = process.new_subject()
        process.send(fetches, reply)
        process.receive_forever(reply)
      },
      supports_symbol: kraken_client.supports_symbol(kraken, _),
      get_price: kraken_client.get_price(kraken, _),
      replace_ticker_interests: kraken_client.replace_ticker_interests(
        kraken,
        _,
      ),
      now_ms: time.system_time_ms,
      on_publish:,
    )
  let scheduler = fn(delay, _callback) {
    case delay == 10_000 && hold_cleanup {
      True -> fn() {
        let resume = process.new_subject()
        process.send(cleanups, resume)
        let _ = process.receive(resume, 5000)
        Nil
      }
      False -> fn() { Nil }
    }
  }
  catalog.start_with_dependencies(
    dependencies,
    logger.noop(),
    None,
    Some(name),
    Some(scheduler),
  )
}

fn await_kraken_pairs(kraken: kraken_client.KrakenClient) -> Nil {
  let assert Ok(Nil) =
    retry.attempt(
      fn() {
        case
          kraken_client.supports_symbol(kraken, "BTC/USD")
          && kraken_client.supports_symbol(kraken, "ETH/USD")
        {
          True -> Ok(Nil)
          False -> Error(Nil)
        }
      },
      100,
      10,
    )
  Nil
}

fn await_ticker_subscribe_on(
  requests: Subject(#(Int, kraken_fixture.Request)),
  attempt: Int,
) -> kraken_fixture.Request {
  case receive(requests, 2000) {
    #(req_attempt, kraken_fixture.TickerSubscribe(_, _) as req)
      if req_attempt == attempt
    -> req
    _ -> await_ticker_subscribe_on(requests, attempt)
  }
}

fn await_kraken_price(
  kraken: kraken_client.KrakenClient,
  symbol: String,
) -> Nil {
  let assert Ok(Nil) =
    retry.attempt(
      fn() {
        case kraken_client.get_price(kraken, symbol) {
          Ok(_) -> Ok(Nil)
          Error(Nil) -> Error(Nil)
        }
      },
      100,
      10,
    )
  Nil
}

fn await_kraken_price_value(
  kraken: kraken_client.KrakenClient,
  symbol: String,
  expected_price: positive_float.PositiveFloat,
) -> Nil {
  let assert Ok(Nil) =
    retry.attempt(
      fn() {
        case kraken_client.get_price(kraken, symbol) {
          Ok(entry) if entry.price == expected_price -> Ok(Nil)
          _ -> Error(Nil)
        }
      },
      100,
      10,
    )
  Nil
}

fn await_error_log(logs: Subject(LogEntry), expected: String) -> Bool {
  case process.receive(logs, 2000) {
    Ok(entry) if entry.level == glight.Error && entry.message == expected -> True
    Ok(_) -> await_error_log(logs, expected)
    Error(Nil) -> False
  }
}

fn base_url(port: Int) -> String {
  "http://127.0.0.1:" <> int.to_string(port)
}

fn http_status(url: String) -> Int {
  let assert Ok(req) = request.to(url)
  let assert Ok(resp) =
    httpc.configure()
    |> httpc.timeout(2000)
    |> httpc.dispatch(req)
  resp.status
}

fn market_upgrade_status(url: String) -> Int {
  let assert Ok(req) = request.to(url <> "/ws/market")
  let req =
    req
    |> request.set_header("connection", "Upgrade")
    |> request.set_header("upgrade", "websocket")
    |> request.set_header("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ==")
    |> request.set_header("sec-websocket-version", "13")
  let assert Ok(resp) =
    httpc.configure()
    |> httpc.timeout(2000)
    |> httpc.dispatch(req)
  resp.status
}

fn market_frame(text: String) -> #(String, Int, Int) {
  let decoder = {
    use kind <- decode.field("type", decode.string)
    use version <- decode.field("version", decode.int)
    use revision <- decode.field("revision", decode.int)
    decode.success(#(kind, version, revision))
  }
  let assert Ok(frame) = json.parse(text, decoder)
  frame
}

fn sample_market_listings() -> List(CmcCryptoCurrencyListing) {
  cmc_listings.complete_listings([
    cmc_listings.listing(bitcoin_id, 1, []),
    cmc_listings.listing(ethereum_id, 2, []),
  ])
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

fn receive(subject: Subject(a), timeout: Int) -> a {
  let assert Ok(value) = process.receive(subject, timeout)
  value
}

@external(erlang, "process_test_ffi", "linked_processes")
fn linked_processes(pid: Pid) -> List(Pid)

@external(erlang, "process_test_ffi", "monitoring_processes")
fn monitoring_processes(pid: Pid) -> List(Pid)
