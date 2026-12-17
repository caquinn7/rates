import exception
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/set
import gleam/string
import glight
import server/converter/internal/kraken_interface
import server/integrations/kraken/client as kraken_client
import server/integrations/kraken/internal/connection
import server/integrations/kraken/internal/request as kraken_request
import server/integrations/kraken/internal/response.{
  TickerAcknowledged, TickerResponse,
}
import server/integrations/kraken/internal/session.{
  ConnectionEvent, DiscoveryDeadlineReached, GenerationEvent,
  ReconnectDelayElapsed, ReplaceTickerInterests, StabilityIntervalElapsed,
  TickerAcknowledgmentDeadline, TickerSendReady,
}
import server/integrations/kraken/pair_store
import server/integrations/kraken/price_store
import server/integrations/kraken/symbol as kraken_symbol
import server/support/kraken_fixture
import server/utils/logger.{type LogEntry, LogEntry}
import server/utils/retry
import server/utils/time
import shared/numbers/positive_float

fn inactivity_test_config() {
  session.Config(..kraken_fixture.config(), inactivity_timeout_ms: 120)
}

const heartbeat = "{\"channel\":\"heartbeat\"}"

pub fn catalog_ticker_changes_use_one_request_per_operation_test() {
  let symbols =
    int.range(1, 101, [], fn(symbols, index) {
      ["ASSET" <> int.to_string(index) <> "/USD", ..symbols]
    })
  let retained = "ASSET1/USD"
  let additions = ["NEW1/USD", "NEW2/USD"]
  let removals = ["ASSET2/USD", "ASSET3/USD"]
  let instruments =
    kraken_fixture.instrument_json(
      "snapshot",
      list.map(list.append(symbols, additions), fn(symbol) {
        #(symbol, "online")
      }),
    )
  use fixture, url <- kraken_fixture.with_server([
    kraken_fixture.Accept(False),
    kraken_fixture.Accept(False),
  ])
  use client <- kraken_fixture.start_client(url, kraken_fixture.config())
  let first = kraken_fixture.await_open(fixture, 0)
  assert next_request(fixture, 0) == kraken_fixture.InstrumentSubscribe
  let subject = client.data.subject
  use retained_owner <- with_owner
  process.send(
    subject,
    ReplaceTickerInterests(process.self(), set.from_list(symbols)),
  )
  set_interests(subject, retained_owner, [retained])
  send_fixture_text(first, instruments)

  let assert kraken_fixture.TickerSubscribe(subscribed, first_id) =
    next_request(fixture, 0)
  assert subscribed == list.sort(symbols, string.compare)
  let _ = await_symbol_price(client.data.price_store, "ASSET99/USD", 100.0, 100)

  let refreshed =
    set.from_list(symbols)
    |> set.difference(set.from_list(removals))
    |> set.union(set.from_list(additions))
  process.send(subject, ReplaceTickerInterests(process.self(), refreshed))
  let assert kraken_fixture.TickerSubscribe(added, _) = next_request(fixture, 0)
  let assert kraken_fixture.TickerUnsubscribe(removed, _) =
    next_request(fixture, 0)
  assert added == additions
  assert removed == removals

  process.send(first.control, kraken_fixture.Close)
  let second = kraken_fixture.await_open(fixture, 1)
  assert next_request(fixture, 1) == kraken_fixture.InstrumentSubscribe
  send_fixture_text(second, instruments)
  let assert kraken_fixture.TickerSubscribe(replayed, replay_id) =
    next_request(fixture, 1)
  assert replay_id > first_id
  assert replayed == list.sort(set.to_list(refreshed), string.compare)

  // The fixture sends this quote after all replay acknowledgments.
  send_fixture_text(second, kraken_fixture.ticker_json(retained, 101))
  let _ = await_symbol_price(client.data.price_store, retained, 101.0, 100)

  process.send(subject, ReplaceTickerInterests(process.self(), set.new()))
  let assert kraken_fixture.TickerUnsubscribe(removed, _) =
    next_request(fixture, 1)
  assert removed == list.filter(replayed, fn(symbol) { symbol != retained })
  set_interests(subject, retained_owner, [])
  let assert kraken_fixture.TickerUnsubscribe([actual], _) =
    next_request(fixture, 1)
  assert actual == retained
}

pub fn ignores_ticker_interests_from_an_exited_owner_test() {
  use client, requests <- kraken_fixture.with_kraken
  let dead_owner = process.spawn_unlinked(process.sleep_forever)
  kraken_fixture.stop_process(dead_owner)

  let subject = client.data.subject
  let live_owner = process.self()
  let live_symbols = set.from_list(["BTC/USD"])
  process.send(
    subject,
    ReplaceTickerInterests(dead_owner, set.insert(live_symbols, "ETH/USD")),
  )
  process.send(subject, ReplaceTickerInterests(live_owner, live_symbols))
  let assert kraken_fixture.TickerSubscribe(["BTC/USD"], _) =
    kraken_fixture.await_ticker_request(requests)

  process.send(subject, ReplaceTickerInterests(dead_owner, set.new()))
  kraken_fixture.assert_no_ticker_request(requests, 30)

  process.send(subject, ReplaceTickerInterests(live_owner, set.new()))
  let assert kraken_fixture.TickerUnsubscribe(["BTC/USD"], _) =
    kraken_fixture.await_ticker_request(requests)
}

pub fn subscribe_cooldown_retries_current_interests_after_mixed_replies_test() {
  let logs = process.new_subject()
  let client_logger =
    logger.factory_with_sink(glight.Info, process.send(logs, _))
    |> logger.with_source("kraken")
  let base_cfg = kraken_fixture.config()
  let #(schedule, timers, _) =
    manual_schedule(base_cfg.schedule, fn(delay_ms, message) {
      case message {
        GenerationEvent(_, TickerSendReady) -> delay_ms >= 1000
        _ -> False
      }
    })
  let cfg = session.Config(..base_cfg, schedule:)
  use fixture, url <- kraken_fixture.with_server([kraken_fixture.ManualTickers])
  use client <- kraken_fixture.start_client_with_logger(url, cfg, client_logger)
  let opened = kraken_fixture.await_open(fixture, 0)
  let pid = string.inspect(client.pid)
  let _ = kraken_fixture.await_ready(logs, client.pid, 0)
  assert next_request(fixture, 0) == kraken_fixture.InstrumentSubscribe
  send_fixture_text(
    opened,
    kraken_fixture.instrument_json("update", [
      #("DOGE/USD", "online"),
      #("SOL/USD", "online"),
      #("XRP/USD", "online"),
    ]),
  )
  await_pair(client.data.pair_store, "XRP/USD", True, 100)
  let subject = client.data.subject
  let owner = process.self()
  let catalog = set.from_list(["BTC/USD", "DOGE/USD", "ETH/USD", "XRP/USD"])
  process.send(subject, ReplaceTickerInterests(owner, catalog))
  let assert kraken_fixture.TickerSubscribe(
    ["BTC/USD", "DOGE/USD", "ETH/USD", "XRP/USD"],
    original_id,
  ) = next_request(fixture, 0)
  send_fixture_text(
    opened,
    kraken_fixture.ticker_confirmation_json("BTC/USD", original_id),
  )
  send_fixture_text(
    opened,
    kraken_fixture.ticker_rejection_json(
      "subscribe",
      original_id,
      Some("ETH/USD"),
      "Currency pair not supported ETH/USD",
    ),
  )
  send_fixture_text(
    opened,
    kraken_fixture.ticker_rejection_json(
      "subscribe",
      original_id,
      Some("DOGE/USD"),
      "Exceeded msg rate",
    ),
  )
  send_fixture_text(
    opened,
    kraken_fixture.ticker_rejection_json(
      "subscribe",
      original_id,
      None,
      "Exceeded msg rate",
    ),
  )
  let rejected =
    kraken_fixture.await_session_log(
      logs,
      pid,
      glight.Warning,
      "Kraken rejected ticker request",
      0,
    )
  assert dict.get(rejected, "affected_symbols") == Ok("1")
  let fields =
    kraken_fixture.await_session_log(
      logs,
      pid,
      glight.Warning,
      "Kraken ticker message rate exceeded",
      0,
    )
  assert dict.get(fields, "retry_delay_ms") == Ok("1000")
  assert dict.get(fields, "affected_symbols") == Ok("2")
  let initial_cooldown = unwrap(process.receive(timers, 1000))
  assert initial_cooldown.delay_ms == 1000

  let updated_catalog =
    catalog
    |> set.delete("XRP/USD")
    |> set.insert("SOL/USD")
  process.send(subject, ReplaceTickerInterests(owner, updated_catalog))
  send_fixture_text(opened, kraken_fixture.ticker_json("BTC/USD", 101))
  let _ = await_price(client.data.price_store, 101.0, 100)
  // The BTC price confirms that the socket's earlier rejection replies settled.
  process.send(
    subject,
    GenerationEvent(0, TickerAcknowledgmentDeadline(original_id)),
  )
  kraken_fixture.assert_no_ticker_request(fixture.requests, 20)

  // Retries use the current socket, doubling up to the 30_000 ms cap.
  let #(last_id, last_cooldown) =
    list.fold(
      [2000, 4000, 8000, 16_000, 30_000, 30_000],
      #(original_id, initial_cooldown),
      fn(state, expected_delay) {
        let #(previous_id, cooldown) = state
        cooldown.fire()
        let assert kraken_fixture.TickerSubscribe(
          ["DOGE/USD", "SOL/USD"],
          retry_id,
        ) = next_request(fixture, 0)
        assert retry_id > previous_id
        send_fixture_text(
          opened,
          kraken_fixture.ticker_rejection_json(
            "subscribe",
            retry_id,
            None,
            "Exceeded msg rate",
          ),
        )
        let fields =
          kraken_fixture.await_session_log(
            logs,
            pid,
            glight.Warning,
            "Kraken ticker message rate exceeded",
            0,
          )
        assert dict.get(fields, "retry_delay_ms")
          == Ok(int.to_string(expected_delay))
        assert dict.get(fields, "affected_symbols") == Ok("2")
        let next_cooldown = unwrap(process.receive(timers, 1000))
        assert next_cooldown.delay_ms == expected_delay
        #(retry_id, next_cooldown)
      },
    )
  last_cooldown.fire()
  let assert kraken_fixture.TickerSubscribe(
    ["DOGE/USD", "SOL/USD"],
    recovered_id,
  ) = next_request(fixture, 0)
  assert recovered_id > last_id
  send_fixture_text(
    opened,
    kraken_fixture.ticker_confirmation_json("DOGE/USD", last_id),
  )
  send_fixture_text(opened, kraken_fixture.ticker_json("DOGE/USD", 999))
  send_fixture_text(
    opened,
    kraken_fixture.ticker_confirmation_json("SOL/USD", recovered_id),
  )
  send_fixture_text(opened, kraken_fixture.ticker_json("SOL/USD", 100))
  let _ = await_symbol_price(client.data.price_store, "SOL/USD", 100.0, 100)
  assert price_store.get_price(client.data.price_store, "DOGE/USD")
    == Error(Nil)
  send_fixture_text(
    opened,
    kraken_fixture.ticker_confirmation_json("DOGE/USD", recovered_id),
  )
  send_fixture_text(opened, kraken_fixture.ticker_json("DOGE/USD", 102))
  let _ = await_symbol_price(client.data.price_store, "DOGE/USD", 102.0, 100)

  // A successful retry resets the delay for a later, unrelated rejection.
  process.send(
    subject,
    ReplaceTickerInterests(owner, set.insert(updated_catalog, "XRP/USD")),
  )
  let assert kraken_fixture.TickerSubscribe(["XRP/USD"], fresh_id) =
    next_request(fixture, 0)
  send_fixture_text(
    opened,
    kraken_fixture.ticker_rejection_json(
      "subscribe",
      fresh_id,
      None,
      "Exceeded msg rate",
    ),
  )
  let fields =
    kraken_fixture.await_session_log(
      logs,
      pid,
      glight.Warning,
      "Kraken ticker message rate exceeded",
      0,
    )
  assert dict.get(fields, "retry_delay_ms") == Ok("1000")
  let reset_cooldown = unwrap(process.receive(timers, 1000))
  assert reset_cooldown.delay_ms == 1000
  assert process.is_alive(opened.pid)
}

pub fn unsubscribe_cooldown_retries_only_symbols_without_new_interest_test() {
  let logs = process.new_subject()
  let client_logger =
    logger.factory_with_sink(glight.Info, process.send(logs, _))
    |> logger.with_source("kraken")
  let base_cfg = kraken_fixture.config()
  let #(schedule, timers, _) =
    manual_schedule(base_cfg.schedule, fn(delay_ms, message) {
      case message {
        GenerationEvent(_, TickerSendReady) -> delay_ms >= 1000
        _ -> False
      }
    })
  let cfg = session.Config(..base_cfg, schedule:)
  use fixture, url <- kraken_fixture.with_server([kraken_fixture.ManualTickers])
  use client <- kraken_fixture.start_client_with_logger(url, cfg, client_logger)
  let opened = kraken_fixture.await_open(fixture, 0)
  let _ = kraken_fixture.await_ready(logs, client.pid, 0)
  assert next_request(fixture, 0) == kraken_fixture.InstrumentSubscribe
  let subject = client.data.subject
  let owner = process.self()
  let symbols = ["BTC/USD", "ETH/USD"]
  process.send(subject, ReplaceTickerInterests(owner, set.from_list(symbols)))
  let assert kraken_fixture.TickerSubscribe(
    ["BTC/USD", "ETH/USD"],
    subscribe_id,
  ) = next_request(fixture, 0)
  list.each(symbols, fn(symbol) {
    send_fixture_text(
      opened,
      kraken_fixture.ticker_confirmation_json(symbol, subscribe_id),
    )
  })
  send_fixture_text(opened, kraken_fixture.ticker_json("ETH/USD", 100))
  let _ = await_symbol_price(client.data.price_store, "ETH/USD", 100.0, 100)

  process.send(subject, ReplaceTickerInterests(owner, set.new()))
  let assert kraken_fixture.TickerUnsubscribe(
    ["BTC/USD", "ETH/USD"],
    unsubscribe_id,
  ) = next_request(fixture, 0)
  send_fixture_text(
    opened,
    kraken_fixture.ticker_rejection_json(
      "unsubscribe",
      unsubscribe_id,
      None,
      "Exceeded msg rate",
    ),
  )
  let _ =
    kraken_fixture.await_session_log(
      logs,
      string.inspect(client.pid),
      glight.Warning,
      "Kraken ticker message rate exceeded",
      0,
    )
  let cooldown = unwrap(process.receive(timers, 1000))
  assert cooldown.delay_ms == 1000
  set_interests(subject, owner, ["BTC/USD"])
  kraken_fixture.assert_no_ticker_request(fixture.requests, 20)
  cooldown.fire()
  let assert kraken_fixture.TickerUnsubscribe(["ETH/USD"], retry_id) =
    next_request(fixture, 0)
  send_fixture_text(
    opened,
    kraken_fixture.ticker_rejection_json(
      "unsubscribe",
      retry_id,
      Some("ETH/USD"),
      "Subscription Not Found",
    ),
  )
  send_fixture_text(opened, kraken_fixture.ticker_json("BTC/USD", 101))
  let _ = await_price(client.data.price_store, 101.0, 100)
  set_interests(subject, owner, [])
  let assert kraken_fixture.TickerUnsubscribe(["BTC/USD"], _) =
    next_request(fixture, 0)
}

pub fn missing_batch_acknowledgment_reconnects_despite_inbound_activity_test() {
  let base_cfg = kraken_fixture.config()
  let #(schedule, timers, cancelled) =
    manual_schedule(base_cfg.schedule, fn(_, message) {
      case message {
        GenerationEvent(_, TickerAcknowledgmentDeadline(_)) -> True
        _ -> False
      }
    })
  let cfg = session.Config(..base_cfg, schedule:)
  use fixture, url <- kraken_fixture.with_server([kraken_fixture.ManualTickers])
  use client, first, ready <- kraken_fixture.with_client(fixture, url, cfg)
  assert next_request(fixture, 0) == kraken_fixture.InstrumentSubscribe
  let owner = process.self()
  let subject = client.data.subject
  process.send(
    subject,
    ReplaceTickerInterests(owner, set.from_list(["BTC/USD", "ETH/USD"])),
  )
  let assert kraken_fixture.TickerSubscribe(["BTC/USD", "ETH/USD"], original_id) =
    next_request(fixture, 0)
  let ack_timer = unwrap(process.receive(timers, 1000))
  assert ack_timer.delay_ms == 5000
  send_fixture_text(
    first,
    kraken_fixture.ticker_confirmation_json("BTC/USD", original_id),
  )
  send_fixture_text(first, kraken_fixture.ticker_json("BTC/USD", 100))
  let cached = await_price(client.data.price_store, 100.0, 100)
  process.send(
    subject,
    ReplaceTickerInterests(owner, set.from_list(["BTC/USD"])),
  )
  send_fixture_text(first, heartbeat)
  send_fixture_text(first, heartbeat)
  assert process.receive(cancelled, 20) == Error(Nil)
  assert process.receive(timers, 0) == Error(Nil)
  assert process.receive(fixture.opened, 0) == Error(Nil)
  ack_timer.fire()

  let second = kraken_fixture.await_open(fixture, 1)
  let fields = kraken_fixture.await_ready(ready, client.pid, 1)
  assert dict.get(fields, "restored_symbols") == Ok("1")
  assert next_request(fixture, 1) == kraken_fixture.InstrumentSubscribe
  let assert kraken_fixture.TickerSubscribe(["BTC/USD"], replay_id) =
    next_request(fixture, 1)
  assert replay_id > original_id
  assert price_store.get_price(client.data.price_store, "BTC/USD") == Ok(cached)
  process.send(
    subject,
    GenerationEvent(0, TickerAcknowledgmentDeadline(replay_id)),
  )
  send_fixture_text(second, kraken_fixture.ticker_json("BTC/USD", 101))
  let _ = await_price(client.data.price_store, 101.0, 100)
  assert process.receive(fixture.opened, 0) == Error(Nil)
}

pub fn interest_changes_while_batch_in_flight_coalesce_after_settlement_test() {
  use fixture, url <- kraken_fixture.with_server([kraken_fixture.ManualTickers])
  use client, opened, _ <- kraken_fixture.with_client(
    fixture,
    url,
    kraken_fixture.config(),
  )
  assert next_request(fixture, 0) == kraken_fixture.InstrumentSubscribe
  send_fixture_text(
    opened,
    kraken_fixture.instrument_json("update", [
      #("DOGE/USD", "online"),
      #("SOL/USD", "online"),
    ]),
  )
  await_pair(client.data.pair_store, "SOL/USD", True, 100)

  let subject = client.data.subject
  let owner = process.self()
  set_interests(subject, owner, ["BTC/USD"])
  let assert kraken_fixture.TickerSubscribe(["BTC/USD"], first_id) =
    next_request(fixture, 0)

  set_interests(subject, owner, ["BTC/USD", "ETH/USD"])
  set_interests(subject, owner, ["BTC/USD", "ETH/USD", "DOGE/USD"])
  set_interests(subject, owner, ["BTC/USD", "ETH/USD", "SOL/USD"])
  kraken_fixture.assert_no_ticker_request(fixture.requests, 30)

  send_fixture_text(
    opened,
    kraken_fixture.ticker_confirmation_json("BTC/USD", first_id),
  )
  let assert kraken_fixture.TickerSubscribe(["ETH/USD", "SOL/USD"], second_id) =
    next_request(fixture, 0)
  assert second_id > first_id
}

pub fn partial_rate_limit_stays_in_flight_until_ack_deadline_reconnects_test() {
  let base_cfg = kraken_fixture.config()
  let #(schedule, timers, cancelled) =
    manual_schedule(base_cfg.schedule, fn(_, message) {
      case message {
        GenerationEvent(_, TickerAcknowledgmentDeadline(_))
        | GenerationEvent(_, TickerSendReady) -> True
        _ -> False
      }
    })
  let cfg = session.Config(..base_cfg, schedule:)
  use fixture, url <- kraken_fixture.with_server([kraken_fixture.ManualTickers])
  use client, first, ready <- kraken_fixture.with_client(fixture, url, cfg)
  assert next_request(fixture, 0) == kraken_fixture.InstrumentSubscribe

  let subject = client.data.subject
  let owner = process.self()
  set_interests(subject, owner, ["BTC/USD", "ETH/USD"])
  let assert kraken_fixture.TickerSubscribe(["BTC/USD", "ETH/USD"], original_id) =
    next_request(fixture, 0)
  let ack_timer = unwrap(process.receive(timers, 1000))
  assert ack_timer.delay_ms == 5000

  send_fixture_text(
    first,
    kraken_fixture.ticker_rejection_json(
      "subscribe",
      original_id,
      Some("BTC/USD"),
      "Exceeded msg rate",
    ),
  )
  send_fixture_text(first, heartbeat)
  assert process.receive(cancelled, 20) == Error(Nil)
  assert process.receive(timers, 20) == Error(Nil)
  kraken_fixture.assert_no_ticker_request(fixture.requests, 20)
  assert process.receive(fixture.opened, 0) == Error(Nil)

  ack_timer.fire()
  let _ = kraken_fixture.await_open(fixture, 1)
  let fields = kraken_fixture.await_ready(ready, client.pid, 1)
  assert dict.get(fields, "restored_symbols") == Ok("2")
  assert next_request(fixture, 1) == kraken_fixture.InstrumentSubscribe
  let assert kraken_fixture.TickerSubscribe(["BTC/USD", "ETH/USD"], replay_id) =
    next_request(fixture, 1)
  assert replay_id > original_id
}

pub fn concurrent_sessions_keep_their_prices_and_pairs_independent_test() {
  let symbol = "BTC/USD"
  use first_fixture, first_url <- kraken_fixture.with_server([])
  use first, first_socket, first_ready <- kraken_fixture.with_client(
    first_fixture,
    first_url,
    kraken_fixture.config(),
  )
  set_interests(first.data.subject, process.self(), [symbol])
  let first_prices = first.data.price_store
  let first_pairs = first.data.pair_store
  let first_quote = await_price(first_prices, 100.0, 100)
  assert pair_store.exists(first_pairs, symbol)

  // Hold the second snapshot so readiness can be checked while the first
  // session already has pairs and prices.
  use second_fixture, second_url <- kraken_fixture.with_server([
    kraken_fixture.Accept(False),
  ])
  let second_logs = process.new_subject()
  let second_logger =
    logger.factory_with_sink(glight.Info, process.send(second_logs, _))
    |> logger.with_source("kraken")
  let started_second =
    unwrap(kraken_client.start_with_url(
      second_logger,
      price_store.new,
      second_url,
    ))
  let second = started_second.data
  let second_pid = started_second.pid
  use <- exception.defer(fn() { kraken_fixture.stop_process(second_pid) })

  let second_socket = kraken_fixture.await_open(second_fixture, 0)
  assert next_request(second_fixture, 0) == kraken_fixture.InstrumentSubscribe
  assert !kraken_client.supports_symbol(second, symbol)
  assert !kraken_client.supports_symbol(second, "ETH/USD")
  assert kraken_client.get_price(second, symbol) == Error(Nil)

  process.send(
    second_socket.control,
    kraken_fixture.Send(kraken_fixture.instrument_json("snapshot", [])),
  )
  let _ = kraken_fixture.await_ready(second_logs, second_pid, 0)
  assert !kraken_client.supports_symbol(second, symbol)
  assert !kraken_client.supports_symbol(second, "ETH/USD")

  kraken_client.replace_ticker_interests(second, set.from_list([symbol]))
  process.send(
    second_socket.control,
    kraken_fixture.Send(
      kraken_fixture.instrument_json("update", [
        #(symbol, "online"),
        #("XRP/USD", "online"),
      ]),
    ),
  )
  let _ = await_request(second_fixture, 0, is_ticker_subscribe(symbol, _))
  assert kraken_client.supports_symbol(second, symbol)
  assert kraken_client.supports_symbol(second, "XRP/USD")
  assert !pair_store.exists(first_pairs, "XRP/USD")

  process.send(
    second_socket.control,
    kraken_fixture.Send(kraken_fixture.ticker_json(symbol, 200)),
  )
  let second_price = positive_float.from_float_unsafe(200.0)
  let assert Ok(second_quote) =
    retry.attempt(
      fn() {
        case kraken_client.get_price(second, symbol) {
          Ok(entry) if entry.price == second_price -> Ok(entry)
          _ -> Error(Nil)
        }
      },
      100,
      5,
    )
  assert price_store.get_price(first_prices, symbol) == Ok(first_quote)

  // Evict the shared symbol from the first session only, then restore its
  // subscription on a new socket using the same pair and price handles.
  process.send(
    first_socket.control,
    kraken_fixture.Send(
      kraken_fixture.instrument_json("update", [#(symbol, "delisted")]),
    ),
  )
  await_pair(first_pairs, symbol, False, 100)
  assert price_store.get_price(first_prices, symbol) == Error(Nil)
  assert kraken_client.supports_symbol(second, symbol)
  assert kraken_client.get_price(second, symbol) == Ok(second_quote)

  process.send(first_socket.control, kraken_fixture.Close)
  let reopened = kraken_fixture.await_open(first_fixture, 1)
  let _ = kraken_fixture.await_ready(first_ready, first.pid, 1)
  let _ = await_request(first_fixture, 1, is_ticker_subscribe(symbol, _))
  assert pair_store.exists(first_pairs, symbol)
  process.send(
    reopened.control,
    kraken_fixture.Send(kraken_fixture.ticker_json(symbol, 101)),
  )
  let _ = await_price(first_prices, 101.0, 100)
  assert kraken_client.get_price(second, symbol) == Ok(second_quote)

  kraken_fixture.stop_process(first.pid)
  assert kraken_client.supports_symbol(second, symbol)
  assert kraken_client.supports_symbol(second, "XRP/USD")
  assert kraken_client.get_price(second, symbol) == Ok(second_quote)
}

pub fn ticker_updates_keep_the_socket_open_until_inbound_traffic_stops_test() {
  let logs = process.new_subject()
  let client_logger =
    logger.factory_with_sink(glight.Info, process.send(logs, _))
    |> logger.with_source("kraken")
  let cfg = inactivity_test_config()
  use fixture, url <- kraken_fixture.with_server([])
  use client <- kraken_fixture.start_client_with_logger(url, cfg, client_logger)

  let first = kraken_fixture.await_open(fixture, 0)
  let _ = kraken_fixture.await_ready(logs, client.pid, 0)
  assert next_request(fixture, 0) == kraken_fixture.InstrumentSubscribe

  set_interests(client.data.subject, process.self(), ["BTC/USD"])
  let assert kraken_fixture.TickerSubscribe(["BTC/USD"], _) =
    next_request(fixture, 0)
  let store = client.data.price_store
  let _ = await_price(store, 100.0, 100)

  assert_periodic_text_keeps_socket_open(
    fixture,
    first,
    kraken_fixture.ticker_json("BTC/USD", 101),
  )
  let _ = await_price(store, 101.0, 100)

  let reason = await_retry_logs(logs, string.inspect(client.pid), 0, 5000)
  assert string.contains(reason, "Kraken inbound inactivity timeout")
  let _ = kraken_fixture.await_open(fixture, 1)
  let _ = kraken_fixture.await_ready(logs, client.pid, 1)
}

pub fn malformed_text_counts_as_activity_and_logs_a_warning_test() {
  let logs = process.new_subject()
  let client_logger =
    logger.factory_with_sink(glight.Info, process.send(logs, _))
    |> logger.with_source("kraken")
  use fixture, url <- kraken_fixture.with_server([])
  use client <- kraken_fixture.start_client_with_logger(
    url,
    inactivity_test_config(),
    client_logger,
  )

  let opened = kraken_fixture.await_open(fixture, 0)
  let _ = kraken_fixture.await_ready(logs, client.pid, 0)
  assert next_request(fixture, 0) == kraken_fixture.InstrumentSubscribe

  let malformed = "{not-json"
  assert_periodic_text_keeps_socket_open(fixture, opened, malformed)

  let LogEntry(level, message, fields) = unwrap(process.receive(logs, 0))
  assert level == glight.Warning
  assert message == "Unable to decode Kraken response"
  assert dict.get(fields, "response") == Ok(malformed)
}

pub fn stale_deadline_cannot_end_new_instrument_discovery_test() {
  use fixture, url <- kraken_fixture.with_server([
    kraken_fixture.Accept(True),
    kraken_fixture.Accept(False),
  ])
  use client, first, ready <- kraken_fixture.with_client(
    fixture,
    url,
    kraken_fixture.config(),
  )

  process.send(first.control, kraken_fixture.Close)
  let recovered = kraken_fixture.await_open(fixture, 1)
  let _ =
    await_request(fixture, 1, fn(req) {
      req == kraken_fixture.InstrumentSubscribe
    })

  process.send(
    client.data.subject,
    GenerationEvent(0, DiscoveryDeadlineReached),
  )
  let snapshot =
    unwrap(json.parse(kraken_fixture.instrument_snapshot(), response.decoder()))

  // Send both events from this process so the stale deadline is handled first.
  process.send(
    client.data.subject,
    GenerationEvent(1, ConnectionEvent(connection.Received(snapshot))),
  )

  let _ = kraken_fixture.await_ready(ready, client.pid, 1)
  assert process.is_alive(client.pid)
  assert process.is_alive(recovered.pid)
  assert process.receive(fixture.opened, 0) == Error(Nil)
}

pub fn repeated_reconnects_leave_only_the_current_worker_and_socket_test() {
  use fixture, url <- kraken_fixture.with_server([])
  use client, first, ready <- kraken_fixture.with_client(
    fixture,
    url,
    kraken_fixture.config(),
  )

  let _ =
    list.fold([1, 2, 3], first, fn(previous, attempt) {
      let assert [worker] = monitored_processes(client.pid)
      let assert [socket] = linked_processes(worker)

      process.send(previous.control, kraken_fixture.Close)
      let opened = kraken_fixture.await_open(fixture, attempt)
      let _ = kraken_fixture.await_ready(ready, client.pid, attempt)

      await_dead(worker, 100)
      await_dead(socket, 100)
      let assert [_] = monitored_processes(client.pid)

      opened
    })

  assert process.is_alive(client.pid)
}

pub fn unexpected_worker_exit_reconnects_and_preserves_subscription_state_test() {
  use fixture, url <- kraken_fixture.with_server([])
  use client, _, _ <- kraken_fixture.with_client(
    fixture,
    url,
    kraken_fixture.config(),
  )

  let owner = process.self()
  set_interests(client.data.subject, owner, ["BTC/USD"])
  let _ = await_request(fixture, 0, is_ticker_subscribe("BTC/USD", _))

  let store = client.data.price_store
  let cached = await_price(store, 100.0, 100)
  assert cached.timestamp == 1_794_146_160_550
  assert price_store.get_price(store, "BTC/USD") == Ok(cached)

  let worker = connection_worker(client.pid, [owner])
  let assert [socket] = linked_processes(worker)

  // An unexpected worker exit provides no connection.Failed notification.
  process.kill(worker)
  let recovered = kraken_fixture.await_open(fixture, 1)
  let _ = await_request(fixture, 1, is_ticker_subscribe("BTC/USD", _))

  await_dead(worker, 100)
  await_dead(socket, 100)
  assert process.is_alive(client.pid)
  assert price_store.get_price(store, "BTC/USD") == Ok(cached)

  process.send(
    recovered.control,
    kraken_fixture.Send(kraken_fixture.ticker_json_with_timestamp(
      "BTC/USD",
      101,
      "2026-11-08T13:57:00.999999Z",
    )),
  )
  let fresh = await_price(store, 101.0, 100)
  assert fresh.timestamp == 1_794_146_220_999

  set_interests(client.data.subject, owner, [])
  let _ =
    await_request(fixture, 1, fn(req) {
      kraken_fixture.is_unsubscribe(req, ["BTC/USD"])
    })
}

pub fn invalid_ticker_timestamps_preserve_cached_prices_test() {
  use fixture, url <- kraken_fixture.with_server([])
  use client, opened, _ <- kraken_fixture.with_client(
    fixture,
    url,
    kraken_fixture.config(),
  )

  let owner = process.self()
  set_interests(client.data.subject, owner, ["BTC/USD"])
  let _ = await_request(fixture, 0, is_ticker_subscribe("BTC/USD", _))
  set_interests(client.data.subject, owner, ["BTC/USD", "ETH/USD"])
  let _ = await_request(fixture, 0, is_ticker_subscribe("ETH/USD", _))

  let store = client.data.price_store
  let cached = await_price(store, 100.0, 100)
  let _ = await_symbol_price(store, "ETH/USD", 100.0, 100)

  [
    "{\"channel\":\"ticker\",\"type\":\"update\",\"data\":[{\"symbol\":\"BTC/USD\",\"last\":999}]}",
    "{\"channel\":\"ticker\",\"type\":\"update\",\"data\":[{\"symbol\":\"BTC/USD\",\"last\":999,\"timestamp\":null}]}",
    kraken_fixture.ticker_json_with_timestamp("BTC/USD", 999, "invalid"),
    kraken_fixture.ticker_json_with_timestamp(
      "BTC/USD",
      999,
      "2026-02-30T00:00:00Z",
    ),
  ]
  |> list.each(fn(payload) {
    process.send(opened.control, kraken_fixture.Send(payload))
  })

  // A valid update on the same socket proves the preceding frames were handled.
  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_json("ETH/USD", 101)),
  )
  let _ = await_symbol_price(store, "ETH/USD", 101.0, 100)
  assert price_store.get_price(store, "BTC/USD") == Ok(cached)
  assert process.is_alive(client.pid)
}

pub fn instrument_updates_keep_existing_pairs_and_add_new_listings_test() {
  use fixture, url <- kraken_fixture.with_server([])
  use client, opened, _ <- kraken_fixture.with_client(
    fixture,
    url,
    kraken_fixture.config(),
  )

  let owner = process.self()
  set_interests(client.data.subject, owner, ["BTC/USD"])
  let _ =
    await_request(fixture, 0, fn(request) {
      assert request != kraken_fixture.InstrumentUnsubscribe
      is_ticker_subscribe("BTC/USD", request)
    })
  let store = client.data.price_store
  let cached = await_price(store, 100.0, 100)
  assert !pair_store.exists(client.data.pair_store, "XRP/USD")

  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.instrument_json("update", [])),
  )
  process.send(
    opened.control,
    kraken_fixture.Send(
      kraken_fixture.instrument_json("update", [
        #("BTC/USD", "maintenance"),
        #("XRP/USD", "online"),
      ]),
    ),
  )
  await_pair(client.data.pair_store, "XRP/USD", True, 100)

  assert pair_store.exists(client.data.pair_store, "BTC/USD")
  assert pair_store.exists(client.data.pair_store, "ETH/USD")
  assert price_store.get_price(store, "BTC/USD") == Ok(cached)

  set_interests(client.data.subject, owner, ["BTC/USD", "XRP/USD"])
  let _ =
    await_request(fixture, 0, fn(request) {
      assert request != kraken_fixture.InstrumentUnsubscribe
      assert !kraken_fixture.is_unsubscribe(request, ["BTC/USD"])
      is_ticker_subscribe("XRP/USD", request)
    })
  let _ = await_symbol_price(store, "XRP/USD", 100.0, 100)
  assert process.receive(fixture.opened, 0) == Error(Nil)
}

pub fn first_interest_in_an_unsupported_pair_waits_for_listing_test() {
  use fixture, url <- kraken_fixture.with_server([])
  use client, opened, _ <- kraken_fixture.with_client(
    fixture,
    url,
    kraken_fixture.config(),
  )
  assert next_request(fixture, 0) == kraken_fixture.InstrumentSubscribe
  assert !pair_store.exists(client.data.pair_store, "XRP/USD")

  let owner = process.self()
  set_interests(client.data.subject, owner, ["XRP/USD", "ETH/USD"])
  let assert kraken_fixture.TickerSubscribe(["ETH/USD"], _) =
    next_request(fixture, 0)

  process.send(
    opened.control,
    kraken_fixture.Send(
      kraken_fixture.instrument_json("update", [#("XRP/USD", "online")]),
    ),
  )
  let assert kraken_fixture.TickerSubscribe(["XRP/USD"], _) =
    next_request(fixture, 0)

  let store = client.data.price_store
  let _ = await_symbol_price(store, "XRP/USD", 100.0, 100)
  assert pair_store.exists(client.data.pair_store, "XRP/USD")

  set_interests(client.data.subject, owner, ["ETH/USD"])
  let assert kraken_fixture.TickerUnsubscribe(["XRP/USD"], _) =
    next_request(fixture, 0)
}

pub fn releasing_pending_ticker_requires_fresh_confirmation_on_resubscribe_test() {
  use fixture, url <- kraken_fixture.with_server([kraken_fixture.ManualTickers])
  use client, opened, _ <- kraken_fixture.with_client(
    fixture,
    url,
    kraken_fixture.config(),
  )
  assert next_request(fixture, 0) == kraken_fixture.InstrumentSubscribe

  let subject = client.data.subject
  let owner = process.self()
  use eth_owner <- with_owner
  set_interests(subject, eth_owner, ["ETH/USD"])
  let assert kraken_fixture.TickerSubscribe(["ETH/USD"], eth_id) =
    next_request(fixture, 0)
  send_fixture_text(
    opened,
    kraken_fixture.ticker_confirmation_json("ETH/USD", eth_id),
  )

  set_interests(subject, owner, ["BTC/USD"])
  let assert kraken_fixture.TickerSubscribe(["BTC/USD"], old_id) =
    next_request(fixture, 0)

  set_interests(subject, owner, [])
  kraken_fixture.assert_no_ticker_request(fixture.requests, 30)
  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_confirmation_json(
      "BTC/USD",
      old_id,
    )),
  )
  let assert kraken_fixture.TickerUnsubscribe(["BTC/USD"], unsubscribe_id) =
    next_request(fixture, 0)

  set_interests(subject, owner, [])
  set_interests(subject, owner, ["BTC/USD"])
  kraken_fixture.assert_no_ticker_request(fixture.requests, 30)
  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_unsubscribe_confirmation_json(
      "BTC/USD",
      unsubscribe_id,
    )),
  )
  let assert kraken_fixture.TickerSubscribe(["BTC/USD"], new_id) =
    next_request(fixture, 0)
  assert new_id > old_id

  // The ETH quote proves the session has processed the preceding BTC frames.
  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_confirmation_json(
      "BTC/USD",
      old_id,
    )),
  )
  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_json("BTC/USD", 999)),
  )
  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_json("ETH/USD", 100)),
  )

  let store = client.data.price_store
  let _ = await_symbol_price(store, "ETH/USD", 100.0, 100)
  assert price_store.get_price(store, "BTC/USD") == Error(Nil)

  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_confirmation_json(
      "BTC/USD",
      new_id,
    )),
  )
  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_json("BTC/USD", 101)),
  )
  let _ = await_price(store, 101.0, 100)
}

pub fn relisting_retries_a_subscription_declined_while_delisted_test() {
  assert_subscribe_retried_on_relisting(rejection_before_relisting: True)
}

pub fn subscription_rejected_after_relisting_is_retried_test() {
  assert_subscribe_retried_on_relisting(rejection_before_relisting: False)
}

fn assert_subscribe_retried_on_relisting(
  rejection_before_relisting reject_first: Bool,
) -> Nil {
  use fixture, url <- kraken_fixture.with_server([kraken_fixture.ManualTickers])
  use client, opened, _ <- kraken_fixture.with_client(
    fixture,
    url,
    kraken_fixture.config(),
  )
  assert next_request(fixture, 0) == kraken_fixture.InstrumentSubscribe

  set_interests(client.data.subject, process.self(), ["BTC/USD"])
  let assert kraken_fixture.TickerSubscribe(["BTC/USD"], original_id) =
    next_request(fixture, 0)

  send_fixture_text(
    opened,
    kraken_fixture.instrument_json("update", [
      #("BTC/USD", "delisted"),
    ]),
  )
  let rejection =
    kraken_fixture.ticker_rejection_json(
      "subscribe",
      original_id,
      Some("BTC/USD"),
      "Currency pair not supported BTC/USD",
    )
  let relisting =
    kraken_fixture.instrument_json("update", [
      #("BTC/USD", "online"),
    ])
  let frames = case reject_first {
    True -> [rejection, relisting]
    False -> [relisting, rejection]
  }
  list.each(frames, send_fixture_text(opened, _))

  let assert kraken_fixture.TickerSubscribe(["BTC/USD"], retry_id) =
    next_request(fixture, 0)
  assert retry_id > original_id
  send_fixture_text(
    opened,
    kraken_fixture.ticker_confirmation_json("BTC/USD", retry_id),
  )
  send_fixture_text(opened, kraken_fixture.ticker_json("BTC/USD", 100))
  let _ = await_price(client.data.price_store, 100.0, 100)
  Nil
}

pub fn relisting_restores_shared_interest_and_requires_fresh_confirmation_test() {
  use fixture, url <- kraken_fixture.with_server([kraken_fixture.ManualTickers])
  use client, opened, _ <- kraken_fixture.with_client(
    fixture,
    url,
    kraken_fixture.config(),
  )
  let first_owner = process.self()
  use second_owner <- with_owner
  use third_owner <- with_owner

  set_interests(client.data.subject, first_owner, ["BTC/USD"])
  set_interests(client.data.subject, second_owner, ["BTC/USD"])
  let assert kraken_fixture.TickerSubscribe(_, old_id) =
    await_request(fixture, 0, is_ticker_subscribe("BTC/USD", _))
  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_confirmation_json(
      "BTC/USD",
      old_id,
    )),
  )
  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_json("BTC/USD", 100)),
  )

  let store = client.data.price_store
  let _ = await_price(store, 100.0, 100)
  process.send(
    opened.control,
    kraken_fixture.Send(
      kraken_fixture.instrument_json("update", [#("BTC/USD", "delisted")]),
    ),
  )
  let assert kraken_fixture.TickerUnsubscribe(_, unsubscribe_id) =
    await_request(fixture, 0, fn(req) {
      kraken_fixture.is_unsubscribe(req, ["BTC/USD"])
    })
  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_unsubscribe_confirmation_json(
      "BTC/USD",
      unsubscribe_id,
    )),
  )
  await_pair(client.data.pair_store, "BTC/USD", False, 100)
  assert price_store.get_price(store, "BTC/USD") == Error(Nil)

  // A client can look up a pair just before it is removed and release it later.
  set_interests(client.data.subject, third_owner, ["BTC/USD"])
  set_interests(client.data.subject, third_owner, [])
  set_interests(client.data.subject, third_owner, ["ETH/USD"])
  let assert kraken_fixture.TickerSubscribe(_, eth_id) =
    await_request(fixture, 0, fn(request) {
      assert !is_ticker_subscribe("BTC/USD", request)
      assert !kraken_fixture.is_unsubscribe(request, ["BTC/USD"])
      is_ticker_subscribe("ETH/USD", request)
    })
  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_confirmation_json(
      "ETH/USD",
      eth_id,
    )),
  )

  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_json("BTC/USD", 999)),
  )
  process.send(
    opened.control,
    kraken_fixture.Send(
      kraken_fixture.instrument_json("update", [#("BTC/USD", "online")]),
    ),
  )
  let assert kraken_fixture.TickerSubscribe(_, new_id) =
    await_request(fixture, 0, is_ticker_subscribe("BTC/USD", _))
  assert new_id != old_id
  assert pair_store.exists(client.data.pair_store, "BTC/USD")
  assert price_store.get_price(store, "BTC/USD") == Error(Nil)

  // Use the ETH quote as a barrier after messages with the wrong ID or symbol.
  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_confirmation_json(
      "BTC/USD",
      old_id,
    )),
  )
  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_confirmation_json(
      "ETH/USD",
      new_id,
    )),
  )
  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_json("BTC/USD", 999)),
  )
  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_json("ETH/USD", 101)),
  )
  let _ = await_symbol_price(store, "ETH/USD", 101.0, 100)
  assert price_store.get_price(store, "BTC/USD") == Error(Nil)

  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_confirmation_json(
      "BTC/USD",
      new_id,
    )),
  )
  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_json("BTC/USD", 102)),
  )
  let _ = await_price(store, 102.0, 100)

  // The first BTC release keeps its shared ticker alive, so ETH is next.
  set_interests(client.data.subject, first_owner, [])
  set_interests(client.data.subject, third_owner, [])
  let assert kraken_fixture.TickerUnsubscribe(["ETH/USD"], eth_unsubscribe_id) =
    next_request(fixture, 0)
  send_fixture_text(
    opened,
    kraken_fixture.ticker_unsubscribe_confirmation_json(
      "ETH/USD",
      eth_unsubscribe_id,
    ),
  )

  set_interests(client.data.subject, second_owner, [])
  let assert kraken_fixture.TickerUnsubscribe(["BTC/USD"], _) =
    next_request(fixture, 0)
  assert process.is_alive(client.pid)
}

pub fn second_snapshot_evicts_removed_pairs_on_the_same_connection_test() {
  use fixture, url <- kraken_fixture.with_server([])
  use client, opened, _ <- kraken_fixture.with_client(
    fixture,
    url,
    kraken_fixture.config(),
  )
  assert next_request(fixture, 0) == kraken_fixture.InstrumentSubscribe

  let owner = process.self()
  set_interests(client.data.subject, owner, ["BTC/USD"])
  set_interests(client.data.subject, owner, ["BTC/USD", "ETH/USD"])
  let assert kraken_fixture.TickerSubscribe(["BTC/USD"], _) =
    next_request(fixture, 0)
  let assert kraken_fixture.TickerSubscribe(["ETH/USD"], _) =
    next_request(fixture, 0)

  let store = client.data.price_store
  let _ = await_price(store, 100.0, 100)
  let eth = await_symbol_price(store, "ETH/USD", 100.0, 100)

  process.send(
    opened.control,
    kraken_fixture.Send(
      kraken_fixture.instrument_json("snapshot", [#("ETH/USD", "online")]),
    ),
  )
  let assert kraken_fixture.TickerUnsubscribe(["BTC/USD"], _) =
    next_request(fixture, 0)
  await_pair(client.data.pair_store, "BTC/USD", False, 100)
  assert price_store.get_price(store, "BTC/USD") == Error(Nil)
  assert pair_store.exists(client.data.pair_store, "ETH/USD")
  assert price_store.get_price(store, "ETH/USD") == Ok(eth)

  process.send(
    opened.control,
    kraken_fixture.Send(kraken_fixture.ticker_json("ETH/USD", 101)),
  )
  let _ = await_symbol_price(store, "ETH/USD", 101.0, 100)

  // The next request confirms the snapshot produced one ticker unsubscribe.
  set_interests(client.data.subject, owner, [])
  let assert kraken_fixture.TickerUnsubscribe(["ETH/USD"], _) =
    next_request(fixture, 0)
  assert process.receive(fixture.opened, 0) == Error(Nil)
}

pub fn reconnect_snapshot_evicts_removed_pairs_and_restores_listed_tickers_test() {
  use fixture, url <- kraken_fixture.with_server([
    kraken_fixture.Accept(True),
    kraken_fixture.Accept(False),
  ])
  use client, first, ready <- kraken_fixture.with_client(
    fixture,
    url,
    kraken_fixture.config(),
  )

  set_interests(client.data.subject, process.self(), ["BTC/USD", "ETH/USD"])
  let store = client.data.price_store
  let _ = await_price(store, 100.0, 100)
  let eth = await_symbol_price(store, "ETH/USD", 100.0, 100)

  process.send(first.control, kraken_fixture.Close)
  let second = kraken_fixture.await_open(fixture, 1)
  let _ =
    await_request(fixture, 1, fn(req) {
      req == kraken_fixture.InstrumentSubscribe
    })
  process.send(
    second.control,
    kraken_fixture.Send(
      kraken_fixture.instrument_json("snapshot", [#("ETH/USD", "online")]),
    ),
  )

  let fields = kraken_fixture.await_ready(ready, client.pid, 1)
  assert dict.get(fields, "restored_symbols") == Ok("1")
  let _ =
    await_request(fixture, 1, fn(request) {
      assert !is_ticker_subscribe("BTC/USD", request)
      is_ticker_subscribe("ETH/USD", request)
    })

  assert !pair_store.exists(client.data.pair_store, "BTC/USD")
  assert pair_store.exists(client.data.pair_store, "ETH/USD")
  assert price_store.get_price(store, "BTC/USD") == Error(Nil)
  assert price_store.get_price(store, "ETH/USD") == Ok(eth)
  process.send(
    second.control,
    kraken_fixture.Send(kraken_fixture.ticker_json("ETH/USD", 101)),
  )
  let _ = await_symbol_price(store, "ETH/USD", 101.0, 100)
}

pub fn shutdown_during_reconnect_handshake_cleans_up_the_attempt_test() {
  use fixture, url <- kraken_fixture.with_server([
    kraken_fixture.Accept(True),
    kraken_fixture.DelayedAccept(60),
  ])
  use client, first, _ <- kraken_fixture.with_client(
    fixture,
    url,
    kraken_fixture.config(),
  )

  process.send(first.control, kraken_fixture.Close)
  let _ = await_attempt(fixture, 1)

  let assert [worker] = monitored_processes(client.pid)
  let assert [socket] = linked_processes(worker)

  kraken_fixture.stop_process(client.pid)

  await_dead(worker, 150)
  await_dead(socket, 150)
}

pub fn supervisor_shutdown_stops_active_worker_and_exits_with_shutdown_test() {
  use fixture, url <- kraken_fixture.with_server([
    kraken_fixture.Accept(True),
    kraken_fixture.DelayedAccept(60),
  ])
  use client, first, _ <- kraken_fixture.with_client(
    fixture,
    url,
    kraken_fixture.config(),
  )

  process.send(first.control, kraken_fixture.Close)
  let _ = await_attempt(fixture, 1)

  let assert [worker] = monitored_processes(client.pid)
  let assert [socket] = linked_processes(worker)

  process.unlink(client.pid)
  let monitor = process.monitor(client.pid)
  let shutdown = atom.create("shutdown")
  process.send_abnormal_exit(client.pid, shutdown)

  let down =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(1000)

  let assert Ok(process.ProcessDown(_, _, process.Abnormal(reason))) = down
  assert decode.run(reason, atom.decoder()) == Ok(shutdown)
  assert !process.is_alive(worker)
  await_dead(socket, 150)
}

pub fn supervisor_shutdown_cancels_pending_reconnect_timer_test() {
  let base_cfg = kraken_fixture.config()
  let #(schedule, reconnect_timers, cancelled) =
    manual_schedule(base_cfg.schedule, fn(_, message) {
      case message {
        GenerationEvent(_, ReconnectDelayElapsed) -> True
        _ -> False
      }
    })
  let cfg = session.Config(..base_cfg, schedule:)

  use fixture, url <- kraken_fixture.with_server([])
  use client, first, _ <- kraken_fixture.with_client(fixture, url, cfg)

  process.send(first.control, kraken_fixture.Close)
  let reconnect = unwrap(process.receive(reconnect_timers, 1000))
  assert reconnect.delay_ms == 5000

  process.unlink(client.pid)
  let monitor = process.monitor(client.pid)
  let shutdown = atom.create("shutdown")
  process.send_abnormal_exit(client.pid, shutdown)

  let down =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(1000)

  let assert Ok(process.ProcessDown(_, _, process.Abnormal(reason))) = down
  assert decode.run(reason, atom.decoder()) == Ok(shutdown)
  assert process.receive(cancelled, 1000) == Ok(Nil)
  assert process.receive(fixture.opened, 0) == Error(Nil)
}

pub fn kraken_interface_releases_ticker_interest_when_subscriber_exits_test() {
  use fixture, url <- kraken_fixture.with_server([])
  let assert Ok(started) =
    kraken_client.start_with_config(
      logger.noop(),
      price_store.new,
      url,
      kraken_fixture.config(),
    )
  use <- exception.defer(fn() { kraken_fixture.stop_process(started.pid) })

  let _ = kraken_fixture.await_open(fixture, 0)
  let assert Ok(Nil) =
    retry.attempt(
      fn() {
        case kraken_client.supports_symbol(started.data, "BTC/USD") {
          True -> Ok(Nil)
          False -> Error(Nil)
        }
      },
      100,
      10,
    )

  let interface = kraken_interface.new(started.data)
  let assert Ok(symbol) = interface.get_kraken_symbol(#(1, 2781))
  assert kraken_symbol.to_string(symbol) == "BTC/USD"

  let owner =
    process.spawn_unlinked(fn() {
      interface.subscribe(symbol)
      process.sleep_forever()
    })
  let assert kraken_fixture.TickerSubscribe(["BTC/USD"], _) =
    kraken_fixture.await_ticker_request(fixture.requests)

  kraken_fixture.stop_process(owner)
  let assert kraken_fixture.TickerUnsubscribe(["BTC/USD"], _) =
    kraken_fixture.await_ticker_request(fixture.requests)
}

pub fn normal_close_preserves_cache_counts_and_ignores_old_connection_events_test() {
  let logs = process.new_subject()
  let client_logger =
    logger.factory_with_sink(glight.Info, process.send(logs, _))
    |> logger.with_source("kraken")
  use fixture, url <- kraken_fixture.with_server([
    kraken_fixture.Accept(True),
    kraken_fixture.Accept(False),
  ])
  use client <- kraken_fixture.start_client_with_logger(
    url,
    kraken_fixture.config(),
    client_logger,
  )

  let first = kraken_fixture.await_open(fixture, 0)
  let session_pid = string.inspect(client.pid)
  let ready =
    kraken_fixture.await_session_log(
      logs,
      session_pid,
      glight.Info,
      "Kraken connection ready",
      0,
    )
  assert dict.get(ready, "restored_symbols") == Ok("0")

  let first_owner = process.self()
  use second_owner <- with_owner
  set_interests(client.data.subject, first_owner, ["BTC/USD"])
  set_interests(client.data.subject, second_owner, ["BTC/USD"])
  let _ = await_request(fixture, 0, is_ticker_subscribe("BTC/USD", _))

  let store = client.data.price_store
  let old = await_price(store, 100.0, 100)
  let first_worker = connection_worker(client.pid, [first_owner, second_owner])
  let assert [first_socket] = linked_processes(first_worker)

  process.send(first.control, kraken_fixture.Close)
  assert await_retry_logs(logs, session_pid, 0, 5000) == "Normal"
  let second = kraken_fixture.await_open(fixture, 1)

  assert process.is_alive(client.pid)
  assert !process.is_alive(first_worker)
  assert !process.is_alive(first_socket)
  assert price_store.get_price(store, "BTC/USD") == Ok(old)

  // The replacement requests a snapshot before it can become ready.
  let _ =
    await_request(fixture, 1, fn(req) {
      req == kraken_fixture.InstrumentSubscribe
    })
  assert kraken_fixture.receive_session_log(
      logs,
      session_pid,
      time.monotonic_time_ms(),
    )
    == Error(Nil)

  process.send(
    second.control,
    kraken_fixture.Send(kraken_fixture.instrument_snapshot()),
  )
  let recovered =
    kraken_fixture.await_session_log(
      logs,
      session_pid,
      glight.Info,
      "Kraken connection ready",
      1,
    )
  assert dict.get(recovered, "restored_symbols") == Ok("1")
  let assert Ok(downtime) = dict.get(recovered, "downtime_ms")
  assert unwrap(int.parse(downtime)) >= 0

  let _ = await_request(fixture, 1, is_ticker_subscribe("BTC/USD", _))
  process.send(
    second.control,
    kraken_fixture.Send(kraken_fixture.ticker_json("BTC/USD", 101)),
  )
  let _ = await_price(store, 101.0, 100)

  // These could already be in the mailbox when the old worker exits.
  list.each(
    [
      ConnectionEvent(
        connection.Received(TickerResponse(
          "BTC/USD",
          positive_float.from_float_unsafe(999.0),
          1_794_146_160_999,
        )),
      ),
      ConnectionEvent(
        connection.Received(TickerAcknowledged(
          kraken_request.Subscribe,
          "BTC/USD",
          0,
        )),
      ),
      ConnectionEvent(connection.Failed("late failure")),
      DiscoveryDeadlineReached,
      ReconnectDelayElapsed,
      StabilityIntervalElapsed,
    ],
    fn(event) { process.send(client.data.subject, GenerationEvent(0, event)) },
  )

  set_interests(client.data.subject, first_owner, ["ETH/USD"])
  let assert kraken_fixture.TickerSubscribe(["ETH/USD"], _) =
    next_request(fixture, 1)

  let assert Ok(current) = price_store.get_price(store, "BTC/USD")
  assert current.price == positive_float.from_float_unsafe(101.0)
  assert process.receive(fixture.opened, 0) == Error(Nil)

  set_interests(client.data.subject, second_owner, [])
  let _ =
    await_request(fixture, 1, fn(req) {
      kraken_fixture.is_unsubscribe(req, ["BTC/USD"])
    })

  assert kraken_fixture.receive_session_log(
      logs,
      session_pid,
      time.monotonic_time_ms(),
    )
    == Error(Nil)
  assert process.is_alive(second.pid)
}

pub fn abrupt_close_reconnects_and_client_shutdown_cleans_up_workers_test() {
  use fixture, url <- kraken_fixture.with_server([])
  use client, first, ready <- kraken_fixture.with_client(
    fixture,
    url,
    kraken_fixture.config(),
  )

  process.kill(first.pid)
  let _ = kraken_fixture.await_open(fixture, 1)
  let _ = kraken_fixture.await_ready(ready, client.pid, 1)

  let assert [worker] = monitored_processes(client.pid)
  let assert [socket] = linked_processes(worker)

  kraken_fixture.stop_process(client.pid)

  await_dead(worker, 100)
  await_dead(socket, 100)
  let assert Error(exception.Errored(_)) =
    exception.rescue(fn() {
      price_store.get_price(client.data.price_store, "BTC/USD")
    })
  let assert Error(exception.Errored(_)) =
    exception.rescue(fn() {
      pair_store.exists(client.data.pair_store, "BTC/USD")
    })
}

pub fn worker_reports_socket_failure_before_its_own_normal_exit_test() {
  use _, url <- kraken_fixture.with_server([])
  let events = process.new_subject()
  let worker =
    connection.start(
      process.self(),
      process.send(events, _),
      logger.noop(),
      url,
      500,
      kraken_fixture.config().inactivity_timeout_ms,
      connection.send_text,
    )
  use <- exception.defer(fn() { kraken_fixture.stop_process(worker) })

  let assert Ok(connection.Connected(socket)) = process.receive(events, 1000)

  connection.send(
    socket,
    kraken_request.KrakenRequest(
      kraken_request.Subscribe,
      kraken_request.Instruments,
      None,
    ),
  )
  let assert Ok(connection.Received(response.InstrumentSnapshot(_))) =
    process.receive(events, 1000)

  let assert [socket_pid] = linked_processes(worker)
  process.kill(socket_pid)

  assert process.receive(events, 1000) == Ok(connection.Failed("Killed"))
  await_dead(worker, 100)
}

pub fn malformed_and_ignored_messages_do_not_interrupt_connection_test() {
  use fixture, url <- kraken_fixture.with_server([])
  let events = process.new_subject()
  let logs = process.new_subject()
  let worker =
    connection.start(
      process.self(),
      process.send(events, _),
      logger.factory_with_sink(glight.Warning, process.send(logs, _))
        |> logger.with_source("kraken"),
      url,
      500,
      kraken_fixture.config().inactivity_timeout_ms,
      connection.send_text,
    )
  use <- exception.defer(fn() { kraken_fixture.stop_process(worker) })

  let opened = kraken_fixture.await_open(fixture, 0)
  let assert Ok(connection.Connected(_)) = process.receive(events, 1000)

  let invalid_json = "{not-json"
  let invalid_snapshot =
    "{\"channel\":\"instrument\",\"type\":\"snapshot\",\"data\":{}}"
  list.each(
    [
      "{\"channel\":\"heartbeat\"}",
      "{\"channel\":\"status\",\"type\":\"update\"}",
      "{\"method\":\"unsubscribe\",\"success\":true,\"result\":{\"channel\":\"instrument\"}}",
      "{\"method\":\"subscribe\",\"success\":true,\"result\":{\"channel\":\"instrument\"}}",
      kraken_fixture.ticker_json("BTC/USD", 0),
      invalid_json,
      invalid_snapshot,
      kraken_fixture.instrument_snapshot(),
    ],
    fn(text) { process.send(opened.control, kraken_fixture.Send(text)) },
  )

  let assert Ok(connection.Received(response.InstrumentSnapshot(_))) =
    process.receive(events, 1000)

  // The snapshot arrives after the socket handles the preceding frames.
  list.each([invalid_json, invalid_snapshot], fn(text) {
    let LogEntry(level, message, fields) = unwrap(process.receive(logs, 0))
    assert level == glight.Warning
    assert message == "Unable to decode Kraken response"
    assert dict.get(fields, "response") == Ok(text)
    let assert Ok(reason) = dict.get(fields, "reason")
    assert reason != ""
  })
  assert process.receive(logs, 0) == Error(Nil)

  assert process.receive(events, 0) == Error(Nil)
  assert process.is_alive(worker)
  assert process.is_alive(opened.pid)
}

pub fn outage_subscription_changes_determine_what_is_replayed_test() {
  use fixture, url <- kraken_fixture.with_server([
    kraken_fixture.Accept(True),
    kraken_fixture.Reject,
    kraken_fixture.Reject,
  ])
  use client, first, ready <- kraken_fixture.with_client(
    fixture,
    url,
    kraken_fixture.config(),
  )
  let first_owner = process.self()
  use second_owner <- with_owner

  set_interests(client.data.subject, first_owner, ["BTC/USD"])
  let _ = await_request(fixture, 0, is_ticker_subscribe("BTC/USD", _))

  process.send(first.control, kraken_fixture.Close)
  let _ = await_attempt(fixture, 1)

  set_interests(client.data.subject, first_owner, ["ETH/USD"])
  set_interests(client.data.subject, second_owner, ["ETH/USD"])
  set_interests(client.data.subject, second_owner, [])

  let _ = kraken_fixture.await_open(fixture, 3)

  let _ = kraken_fixture.await_ready(ready, client.pid, 3)
  let _ =
    await_request(fixture, 3, fn(req) {
      req == kraken_fixture.InstrumentSubscribe
    })
  let assert #(3, kraken_fixture.TickerSubscribe(["ETH/USD"], _)) =
    unwrap(process.receive(fixture.requests, 1000))

  set_interests(client.data.subject, first_owner, [])
  let _ =
    await_request(fixture, 3, fn(req) {
      kraken_fixture.is_unsubscribe(req, ["ETH/USD"])
    })

  assert process.is_alive(client.pid)
}

pub fn repeated_handshake_failures_back_off_and_cap_with_jitter_test() {
  let logs = process.new_subject()
  let client_logger =
    logger.factory_with_sink(glight.Info, process.send(logs, _))
    |> logger.with_source("kraken")
  let base_cfg = kraken_fixture.config()
  let #(schedule, timers, _) =
    manual_schedule(base_cfg.schedule, fn(_, message) {
      case message {
        GenerationEvent(_, ReconnectDelayElapsed) -> True
        _ -> False
      }
    })
  let cfg = session.Config(..base_cfg, jitter_ms: fn() { 5 }, schedule:)

  use fixture, url <- kraken_fixture.with_server([
    kraken_fixture.Accept(True),
    kraken_fixture.Reject,
    kraken_fixture.Reject,
    kraken_fixture.Reject,
    kraken_fixture.Reject,
    kraken_fixture.Reject,
  ])
  use client <- kraken_fixture.start_client_with_logger(url, cfg, client_logger)
  let first = kraken_fixture.await_open(fixture, 0)
  let _ = await_attempt(fixture, 0)
  let session_pid = string.inspect(client.pid)
  let _ =
    kraken_fixture.await_session_log(
      logs,
      session_pid,
      glight.Info,
      "Kraken connection ready",
      0,
    )

  process.send(first.control, kraken_fixture.Close)

  list.each(
    [
      #(0, 5005),
      #(1, 10_005),
      #(2, 20_005),
      #(3, 40_005),
      #(4, 60_005),
      #(5, 60_005),
    ],
    fn(expected) {
      let #(generation, delay_ms) = expected
      let reason = await_retry_logs(logs, session_pid, generation, delay_ms)
      case generation {
        0 -> {
          assert reason == "Normal"
        }
        _ -> {
          assert string.contains(reason, "503")
        }
      }

      let timer = unwrap(process.receive(timers, 1000))
      assert timer.delay_ms == delay_ms
      timer.fire()

      let #(attempt, _) = unwrap(process.receive(fixture.attempts, 2000))
      assert attempt == generation + 1
    },
  )

  let _ = kraken_fixture.await_open(fixture, 6)
  let _ =
    kraken_fixture.await_session_log(
      logs,
      session_pid,
      glight.Info,
      "Kraken connection ready",
      6,
    )
  Nil
}

pub fn stable_connection_resets_retry_delay_test() {
  let base_cfg = kraken_fixture.config()
  let #(schedule, stability_timers, _) =
    manual_schedule(base_cfg.schedule, fn(_, message) {
      case message {
        GenerationEvent(_, StabilityIntervalElapsed) -> True
        _ -> False
      }
    })
  let #(schedule, reconnect_timers, _) =
    manual_schedule(schedule, fn(_, message) {
      case message {
        GenerationEvent(_, ReconnectDelayElapsed) -> True
        _ -> False
      }
    })
  let cfg = session.Config(..base_cfg, schedule:)

  use fixture, url <- kraken_fixture.with_server([
    kraken_fixture.Accept(True),
    kraken_fixture.Reject,
  ])
  use client, first, ready <- kraken_fixture.with_client(fixture, url, cfg)
  let _ = await_attempt(fixture, 0)
  let initial_stability = unwrap(process.receive(stability_timers, 1000))
  assert initial_stability.delay_ms == 60_000

  process.send(first.control, kraken_fixture.Close)
  let first_retry = unwrap(process.receive(reconnect_timers, 1000))
  assert first_retry.delay_ms == 5000
  first_retry.fire()
  let _ = await_attempt(fixture, 1)

  let second_retry = unwrap(process.receive(reconnect_timers, 1000))
  assert second_retry.delay_ms == 10_000
  second_retry.fire()
  let second = kraken_fixture.await_open(fixture, 2)
  let _ = await_attempt(fixture, 2)

  let _ = kraken_fixture.await_ready(ready, client.pid, 2)
  let stability = unwrap(process.receive(stability_timers, 1000))
  assert stability.delay_ms == 60_000
  stability.fire()

  process.send(second.control, kraken_fixture.Close)
  let reset_retry = unwrap(process.receive(reconnect_timers, 1000))
  assert reset_retry.delay_ms == 5000
  reset_retry.fire()
  let _ = await_attempt(fixture, 3)
  Nil
}

pub fn instrument_update_does_not_complete_discovery_test() {
  use fixture, url <- kraken_fixture.with_server([kraken_fixture.Accept(False)])
  let base_cfg = kraken_fixture.config()
  let #(schedule, timers, cancelled) =
    manual_schedule(base_cfg.schedule, fn(_, message) {
      case message {
        GenerationEvent(_, DiscoveryDeadlineReached) -> True
        _ -> False
      }
    })
  let cfg = session.Config(..base_cfg, schedule:)
  use client <- kraken_fixture.start_client(url, cfg)

  let first = kraken_fixture.await_open(fixture, 0)
  let _ =
    await_request(fixture, 0, fn(req) {
      req == kraken_fixture.InstrumentSubscribe
    })
  let deadline = unwrap(process.receive(timers, 1000))
  assert deadline.delay_ms == 10_000

  process.send(
    first.control,
    kraken_fixture.Send(
      kraken_fixture.instrument_json("update", [#("BTC/USD", "online")]),
    ),
  )
  assert process.receive(cancelled, 20) == Error(Nil)
  assert process.receive(fixture.opened, 0) == Error(Nil)
  deadline.fire()
  let _ = kraken_fixture.await_open(fixture, 1)

  assert process.is_alive(client.pid)
}

pub fn heartbeats_do_not_extend_the_instrument_snapshot_deadline_test() {
  let logs = process.new_subject()
  let client_logger =
    logger.factory_with_sink(glight.Info, process.send(logs, _))
    |> logger.with_source("kraken")
  let base_cfg = inactivity_test_config()
  let #(schedule, timers, cancelled) =
    manual_schedule(base_cfg.schedule, fn(_, message) {
      case message {
        GenerationEvent(_, DiscoveryDeadlineReached) -> True
        _ -> False
      }
    })
  let cfg = session.Config(..base_cfg, schedule:)
  use fixture, url <- kraken_fixture.with_server([kraken_fixture.Accept(False)])
  use client <- kraken_fixture.start_client_with_logger(url, cfg, client_logger)

  let first = kraken_fixture.await_open(fixture, 0)
  assert next_request(fixture, 0) == kraken_fixture.InstrumentSubscribe
  let deadline = unwrap(process.receive(timers, 1000))
  assert deadline.delay_ms == 10_000

  send_periodic_text(first, heartbeat)
  assert process.receive(fixture.opened, 200) == Error(Nil)
  assert process.is_alive(first.pid)
  assert process.receive(cancelled, 0) == Error(Nil)
  assert process.receive(timers, 0) == Error(Nil)

  deadline.fire()

  let reason = await_retry_logs(logs, string.inspect(client.pid), 0, 5000)
  assert reason == "Kraken instrument snapshot deadline exceeded"
  let _ = kraken_fixture.await_open(fixture, 1)
  let _ = kraken_fixture.await_ready(logs, client.pid, 1)
}

pub fn send_failure_reconnects_without_recreating_price_store_test() {
  use fixture, url <- kraken_fixture.with_server([])
  let created = process.new_subject()
  let cfg =
    session.Config(..kraken_fixture.config(), send_text: fn(_, _) {
      Error("simulated transport failure")
    })

  let assert Ok(client) =
    session.start(
      logger.noop(),
      fn() {
        process.send(created, Nil)
        price_store.new()
      },
      url,
      cfg,
    )
  use <- exception.defer(fn() { kraken_fixture.stop_process(client.pid) })

  let _ = kraken_fixture.await_open(fixture, 0)
  let _ = kraken_fixture.await_open(fixture, 1)

  assert process.receive(created, 1000) == Ok(Nil)
  assert process.receive(created, 0) == Error(Nil)
  assert process.is_alive(client.pid)
}

type ScheduledTimer {
  ScheduledTimer(delay_ms: Int, fire: fn() -> Nil)
}

fn manual_schedule(
  base: fn(Int, Subject(session.Message), session.Message) -> fn() -> Nil,
  matches: fn(Int, session.Message) -> Bool,
) -> #(
  fn(Int, Subject(session.Message), session.Message) -> fn() -> Nil,
  Subject(ScheduledTimer),
  Subject(Nil),
) {
  let timers = process.new_subject()
  let cancelled = process.new_subject()
  let schedule = fn(delay_ms, target, message) {
    case matches(delay_ms, message) {
      True -> {
        process.send(
          timers,
          ScheduledTimer(delay_ms:, fire: fn() { process.send(target, message) }),
        )
        fn() { process.send(cancelled, Nil) }
      }
      False -> base(delay_ms, target, message)
    }
  }
  #(schedule, timers, cancelled)
}

fn assert_periodic_text_keeps_socket_open(
  fixture: kraken_fixture.Fixture,
  opened: kraken_fixture.Opened,
  text: String,
) -> Nil {
  send_periodic_text(opened, text)
  // Wait beyond the inactivity window while frames arrive every 30 ms.
  assert process.receive(fixture.opened, 200) == Error(Nil)
  assert process.is_alive(opened.pid)
  assert process.receive(fixture.requests, 0) == Error(Nil)
}

fn send_periodic_text(opened: kraken_fixture.Opened, text: String) -> Nil {
  [0, 30, 60, 90, 120, 150, 180, 210]
  |> list.each(fn(delay_ms) {
    let _ =
      process.send_after(opened.control, delay_ms, kraken_fixture.Send(text))
    Nil
  })
}

fn is_ticker_subscribe(symbol, request) {
  case request {
    kraken_fixture.TickerSubscribe([requested], _) -> requested == symbol
    _ -> False
  }
}

fn next_request(
  fixture: kraken_fixture.Fixture,
  attempt: Int,
) -> kraken_fixture.Request {
  let #(actual, request) = unwrap(process.receive(fixture.requests, 2000))
  assert actual == attempt
  request
}

fn await_request(fixture: kraken_fixture.Fixture, attempt, matches) {
  let #(actual, request) = unwrap(process.receive(fixture.requests, 2000))
  case actual == attempt && matches(request) {
    True -> request
    False -> await_request(fixture, attempt, matches)
  }
}

fn await_attempt(fixture: kraken_fixture.Fixture, attempt) {
  let #(actual, timestamp) = unwrap(process.receive(fixture.attempts, 2000))
  case actual == attempt {
    True -> timestamp
    False -> await_attempt(fixture, attempt)
  }
}

fn await_retry_logs(
  logs: Subject(LogEntry),
  session_pid: String,
  generation: Int,
  delay_ms: Int,
) -> String {
  let lost =
    kraken_fixture.await_session_log(
      logs,
      session_pid,
      glight.Warning,
      "Kraken connection lost",
      generation,
    )
  let assert Ok(reason) = dict.get(lost, "reason")
  let retry =
    kraken_fixture.await_session_log(
      logs,
      session_pid,
      glight.Warning,
      "Retrying Kraken connection",
      generation,
    )
  assert dict.get(retry, "delay_ms") == Ok(int.to_string(delay_ms))
  reason
}

fn await_price(store, expected, retries) {
  await_symbol_price(store, "BTC/USD", expected, retries)
}

fn await_pair(store, symbol, expected, retries) {
  case pair_store.exists(store, symbol) == expected {
    True -> Nil
    False -> {
      assert retries > 0
      process.sleep(5)
      await_pair(store, symbol, expected, retries - 1)
    }
  }
}

fn await_symbol_price(store, symbol, expected, retries) {
  let price = positive_float.from_float_unsafe(expected)
  case price_store.get_price(store, symbol) {
    Ok(entry) if entry.price == price -> entry
    _ -> {
      assert retries > 0
      process.sleep(5)
      await_symbol_price(store, symbol, expected, retries - 1)
    }
  }
}

fn await_dead(pid, retries) {
  case process.is_alive(pid) {
    True -> {
      assert retries > 0
      process.sleep(5)
      await_dead(pid, retries - 1)
    }
    False -> Nil
  }
}

fn unwrap(value) {
  let assert Ok(value) = value
  value
}

fn with_owner(next: fn(Pid) -> a) -> a {
  let owner = process.spawn_unlinked(process.sleep_forever)
  use <- exception.defer(fn() { kraken_fixture.stop_process(owner) })
  next(owner)
}

fn set_interests(
  subject: Subject(session.Message),
  owner: Pid,
  symbols: List(String),
) -> Nil {
  process.send(subject, ReplaceTickerInterests(owner, set.from_list(symbols)))
}

fn connection_worker(session_pid: Pid, owners: List(Pid)) -> Pid {
  let assert [worker] =
    monitored_processes(session_pid)
    |> list.filter(fn(pid) { !list.contains(owners, pid) })
  worker
}

fn send_fixture_text(opened: kraken_fixture.Opened, text: String) -> Nil {
  process.send(opened.control, kraken_fixture.Send(text))
}

@external(erlang, "process_test_ffi", "monitored_processes")
fn monitored_processes(pid: Pid) -> List(Pid)

@external(erlang, "process_test_ffi", "linked_processes")
fn linked_processes(pid: Pid) -> List(Pid)
