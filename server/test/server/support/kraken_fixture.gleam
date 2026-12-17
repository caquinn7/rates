//// A scripted local Kraken WebSocket endpoint shared by server tests.

import exception
import gleam/bytes_tree
import gleam/dict.{type Dict}
import gleam/dynamic/decode.{type Decoder}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/http/request
import gleam/http/response as http_response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/string
import glight
import mist
import server/integrations/kraken/internal/session
import server/integrations/kraken/price_store
import server/utils/logger.{type LogEntry, type Logger, LogEntry}
import server/utils/time

/// Scripts the fixture's response to a WebSocket connection attempt.
pub type Plan {
  /// Accepts with automatic ticker replies. Sends an instrument snapshot on
  /// subscribe when `snapshot` is `True`.
  Accept(snapshot: Bool)

  /// Accepts and sends an instrument snapshot. The test sends ticker
  /// confirmations and quotes explicitly.
  ManualTickers

  /// Rejects the WebSocket upgrade with HTTP 503.
  Reject

  /// Waits the given number of milliseconds before accepting with an
  /// instrument snapshot and automatic ticker replies.
  DelayedAccept(Int)
}

/// Commands a test can send to an open fixture socket.
pub type Control {
  /// Sends a WebSocket text frame containing the supplied payload.
  Send(String)

  /// Closes the fixture socket to simulate a normal disconnect.
  Close
}

/// A decoded request from the Kraken client.
pub type Request {
  InstrumentSubscribe
  InstrumentUnsubscribe
  TickerSubscribe(List(String), Int)
  TickerUnsubscribe(List(String), Int)
  UnexpectedMethod(String)
}

/// Reports a WebSocket connection accepted by the fixture.
pub type Opened {
  Opened(
    /// Zero-based attempt number. Rejected attempts also advance the count.
    attempt: Int,
    /// Subject for sending commands to the open socket.
    control: Subject(Control),
    /// Fixture socket process used for liveness checks and abrupt disconnects.
    pid: Pid,
  )
}

/// Reports connection attempts and client requests from the scripted server.
pub type Fixture {
  Fixture(
    /// Reports each accepted WebSocket when its socket process starts.
    opened: Subject(Opened),
    /// Reports each decoded client request with its connection attempt number.
    requests: Subject(#(Int, Request)),
    /// Reports every attempt number and its monotonic timestamp in milliseconds,
    /// including attempts the server rejects.
    attempts: Subject(#(Int, Int)),
  )
}

/// Requests a plan for the next connection attempt and advances the sequence.
type NextAttempt {
  NextAttempt(
    /// Receives the zero-based attempt number and its plan.
    Subject(#(Int, Plan)),
  )
}

/// Default timeouts and deterministic backoff for the fixture client.
pub fn config() -> session.Config {
  session.Config(
    ..session.default_config(),
    jitter_ms: fn() { 0 },
    schedule: fast_schedule,
  )
}

fn fast_schedule(
  delay_ms: Int,
  target: Subject(session.Message),
  message: session.Message,
) -> fn() -> Nil {
  let scaled_delay_ms = case message {
    session.GenerationEvent(_, session.TickerSendReady(_)) ->
      int.max(5, delay_ms / 20)
    session.GenerationEvent(_, session.ReconnectDelayElapsed) ->
      int.max(1, delay_ms / 500)
    _ -> delay_ms
  }

  session.default_schedule(scaled_delay_ms, target, message)
}

/// Runs a test with a ready Kraken client and the fixture's request stream.
pub fn with_kraken(
  run: fn(actor.Started(session.SessionHandle), Subject(#(Int, Request))) -> a,
) -> a {
  use fixture, url <- with_server([])
  use client, _, _ <- with_client(fixture, url, config())
  run(client, fixture.requests)
}

/// Runs a test with a loopback server using the given connection plans.
/// Attempts beyond the supplied plans are accepted with automatic replies.
pub fn with_server(plans: List(Plan), run: fn(Fixture, String) -> a) -> a {
  let fixture =
    Fixture(
      opened: process.new_subject(),
      requests: process.new_subject(),
      attempts: process.new_subject(),
    )
  let sequence = start_connection_sequence(plans)

  use <- exception.defer(fn() { stop_process(sequence.pid) })

  let ready = process.new_subject()
  let handler = fn(req) {
    handle_connection_attempt(req, sequence.data, fixture)
  }

  let assert Ok(server) =
    handler
    |> mist.new
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(ready, port) })
    |> mist.start

  use <- exception.defer(fn() { stop_process(server.pid) })

  let assert Ok(port) = process.receive(ready, 1000)
  let url = "http://127.0.0.1:" <> int.to_string(port) <> "/ws"

  run(fixture, url)
}

fn start_connection_sequence(
  plans: List(Plan),
) -> actor.Started(Subject(NextAttempt)) {
  let assert Ok(sequence) =
    actor.new(#(0, plans))
    |> actor.on_message(fn(state, message) {
      let NextAttempt(reply) = message
      let #(attempt, plans) = state
      let #(plan, remaining) = case plans {
        [] -> #(Accept(True), [])
        [plan, ..rest] -> #(plan, rest)
      }

      process.send(reply, #(attempt, plan))
      actor.continue(#(attempt + 1, remaining))
    })
    |> actor.start

  sequence
}

fn handle_connection_attempt(
  req: request.Request(mist.Connection),
  sequence: Subject(NextAttempt),
  fixture: Fixture,
) -> http_response.Response(mist.ResponseData) {
  let #(attempt, plan) = process.call(sequence, 1000, NextAttempt)
  process.send(fixture.attempts, #(attempt, time.monotonic_time_ms()))

  case plan {
    Reject ->
      http_response.new(503)
      |> http_response.set_body(mist.Bytes(bytes_tree.new()))

    Accept(snapshot) -> accept_connection(req, fixture, attempt, snapshot, True)

    ManualTickers -> accept_connection(req, fixture, attempt, True, False)

    DelayedAccept(delay_ms) -> {
      process.sleep(delay_ms)
      accept_connection(req, fixture, attempt, True, True)
    }
  }
}

fn accept_connection(
  req: request.Request(mist.Connection),
  fixture: Fixture,
  attempt: Int,
  snapshot: Bool,
  auto_tickers: Bool,
) -> http_response.Response(mist.ResponseData) {
  mist.websocket(
    req,
    on_init: fn(_) {
      let control = process.new_subject()
      process.send(fixture.opened, Opened(attempt, control, process.self()))

      let selector =
        process.new_selector()
        |> process.select(control)

      #(Nil, Some(selector))
    },
    handler: fn(state, message, socket) {
      case message {
        mist.Custom(Send(text)) -> {
          send_frame(socket, text)
          mist.continue(state)
        }

        mist.Custom(Close) -> mist.stop()

        mist.Text(text) -> {
          let assert Ok(request) = json.parse(text, request_decoder())
          process.send(fixture.requests, #(attempt, request))

          respond_to_request(socket, request, attempt, snapshot, auto_tickers)
          mist.continue(state)
        }

        _ -> mist.continue(state)
      }
    },
    on_close: fn(_) { Nil },
  )
}

fn respond_to_request(
  socket: mist.WebsocketConnection,
  request: Request,
  attempt: Int,
  snapshot: Bool,
  auto_tickers: Bool,
) -> Nil {
  case request {
    InstrumentSubscribe if snapshot -> send_frame(socket, instrument_snapshot())

    TickerSubscribe(symbols, id) if auto_tickers ->
      list.each(symbols, fn(symbol) {
        send_frame(socket, ticker_confirmation_json(symbol, id))

        // Delay the recovery quote until tests explicitly request it.
        case attempt {
          0 -> send_frame(socket, ticker_json(symbol, 100))
          _ -> Nil
        }
      })

    TickerUnsubscribe(symbols, id) if auto_tickers ->
      list.each(symbols, fn(symbol) {
        send_frame(socket, ticker_unsubscribe_confirmation_json(symbol, id))
      })

    _ -> Nil
  }
}

pub fn start_client(
  url: String,
  cfg: session.Config,
  run: fn(actor.Started(session.SessionHandle)) -> a,
) -> a {
  start_client_with_logger(url, cfg, logger.noop(), run)
}

pub fn start_client_with_logger(
  url: String,
  cfg: session.Config,
  client_logger: Logger,
  run: fn(actor.Started(session.SessionHandle)) -> a,
) -> a {
  let assert Ok(client) =
    session.start(client_logger, price_store.new, url, cfg)
  use <- exception.defer(fn() { stop_process(client.pid) })
  run(client)
}

/// Starts the client and waits for its first connection and discovery.
pub fn with_client(
  fixture: Fixture,
  url: String,
  cfg: session.Config,
  run: fn(actor.Started(session.SessionHandle), Opened, Subject(LogEntry)) -> a,
) -> a {
  let ready = process.new_subject()
  let client_logger =
    logger.factory_with_sink(glight.Info, fn(entry) {
      case entry.message {
        "Kraken connection ready" -> process.send(ready, entry)
        _ -> Nil
      }
    })
    |> logger.with_source("kraken")

  use client <- start_client_with_logger(url, cfg, client_logger)
  let opened = await_open(fixture, 0)
  let _ = await_ready(ready, client.pid, 0)
  run(client, opened, ready)
}

pub fn await_ready(
  ready: Subject(LogEntry),
  pid: Pid,
  generation: Int,
) -> Dict(String, String) {
  await_session_log(
    ready,
    string.inspect(pid),
    glight.Info,
    "Kraken connection ready",
    generation,
  )
}

fn request_decoder() -> Decoder(Request) {
  use method <- decode.field("method", decode.string)
  case method {
    "subscribe" | "unsubscribe" -> {
      use channel <- decode.subfield(["params", "channel"], decode.string)
      case channel, method {
        "instrument", "subscribe" -> decode.success(InstrumentSubscribe)
        "instrument", _ -> decode.success(InstrumentUnsubscribe)
        _, _ -> {
          use symbols <- decode.subfield(
            ["params", "symbol"],
            decode.list(decode.string),
          )
          use id <- decode.field("req_id", decode.int)
          case method {
            "subscribe" -> decode.success(TickerSubscribe(symbols, id))
            _ -> decode.success(TickerUnsubscribe(symbols, id))
          }
        }
      }
    }

    _ -> decode.success(UnexpectedMethod(method))
  }
}

pub fn await_open(fixture: Fixture, attempt: Int) -> Opened {
  let assert Ok(opened) = process.receive(fixture.opened, 2000)
  case opened.attempt == attempt {
    True -> opened
    False -> await_open(fixture, attempt)
  }
}

/// Receives the next ticker subscription change, skipping other requests.
pub fn await_ticker_request(requests: Subject(#(a, Request))) -> Request {
  let assert Ok(#(_, message)) = process.receive(requests, 1000)
  case message {
    TickerSubscribe(_, _) | TickerUnsubscribe(_, _) -> message
    _ -> await_ticker_request(requests)
  }
}

pub fn is_unsubscribe(request: Request, symbols: List(String)) -> Bool {
  case request {
    TickerUnsubscribe(actual, _) -> actual == symbols
    _ -> False
  }
}

/// Checks that no ticker subscription changes arrive during the given interval.
pub fn assert_no_ticker_request(
  requests: Subject(#(a, Request)),
  duration_ms: Int,
) -> Nil {
  let deadline = time.monotonic_time_ms() + duration_ms
  assert_no_ticker_until(requests, deadline)
}

fn assert_no_ticker_until(
  requests: Subject(#(a, Request)),
  deadline: Int,
) -> Nil {
  let remaining = int.max(0, deadline - time.monotonic_time_ms())

  case process.receive(requests, remaining) {
    Ok(#(_, TickerSubscribe(_, _))) | Ok(#(_, TickerUnsubscribe(_, _))) ->
      panic as "Unexpected upstream subscription change"
    Ok(_) -> assert_no_ticker_until(requests, deadline)
    Error(_) -> Nil
  }
}

pub fn await_session_log(
  logs: Subject(LogEntry),
  session_pid: String,
  level: glight.LogLevel,
  message: String,
  generation: Int,
) -> Dict(String, String) {
  let deadline = time.monotonic_time_ms() + 2000
  let assert Ok(LogEntry(actual_level, actual_message, fields)) =
    receive_session_log(logs, session_pid, deadline)

  assert actual_level == level
  assert actual_message == message
  assert dict.get(fields, "generation") == Ok(int.to_string(generation))
  fields
}

pub fn receive_session_log(
  logs: Subject(LogEntry),
  session_pid: String,
  deadline: Int,
) -> Result(LogEntry, Nil) {
  let remaining = int.max(0, deadline - time.monotonic_time_ms())
  case process.receive(logs, remaining) {
    Ok(entry) ->
      case dict.get(entry.fields, "pid") == Ok(session_pid) {
        True -> Ok(entry)
        False -> receive_session_log(logs, session_pid, deadline)
      }
    Error(Nil) -> Error(Nil)
  }
}

pub fn stop_process(pid: Pid) -> Nil {
  process.unlink(pid)
  let monitor = process.monitor(pid)
  process.kill(pid)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(1000)
  Nil
}

fn send_frame(socket, text) {
  let assert Ok(_) = mist.send_text_frame(socket, text)
  Nil
}

pub fn ticker_confirmation_json(symbol: String, id: Int) -> String {
  ticker_acknowledgment_json("subscribe", symbol, id)
}

pub fn ticker_unsubscribe_confirmation_json(symbol: String, id: Int) -> String {
  ticker_acknowledgment_json("unsubscribe", symbol, id)
}

fn ticker_acknowledgment_json(
  method: String,
  symbol: String,
  id: Int,
) -> String {
  "{\"method\":\""
  <> method
  <> "\",\"success\":true,\"req_id\":"
  <> int.to_string(id)
  <> ",\"result\":{\"channel\":\"ticker\",\"symbol\":\""
  <> symbol
  <> "\"}}"
}

pub fn ticker_rejection_json(
  method: String,
  id: Int,
  symbol: Option(String),
  reason: String,
) -> String {
  let fields = [
    #("method", json.string(method)),
    #("success", json.bool(False)),
    #("req_id", json.int(id)),
    #("error", json.string(reason)),
  ]
  case symbol {
    Some(symbol) -> [#("symbol", json.string(symbol)), ..fields]
    None -> fields
  }
  |> json.object
  |> json.to_string
}

pub fn ticker_json(symbol: String, price: Int) -> String {
  ticker_json_with_timestamp(symbol, price, "2026-11-08T13:56:00.550875Z")
}

pub fn ticker_json_with_timestamp(
  symbol: String,
  price: Int,
  timestamp: String,
) -> String {
  "{\"channel\":\"ticker\",\"type\":\"update\",\"data\":[{\"symbol\":\""
  <> symbol
  <> "\",\"last\":"
  <> int.to_string(price)
  <> ",\"timestamp\":\""
  <> timestamp
  <> "\"}]}"
}

pub fn instrument_json(
  kind: String,
  instruments: List(#(String, String)),
) -> String {
  json.object([
    #("channel", json.string("instrument")),
    #("type", json.string(kind)),
    #(
      "data",
      json.object([
        #(
          "pairs",
          json.array(instruments, fn(instrument) {
            let #(symbol, status) = instrument
            json.object([
              #("symbol", json.string(symbol)),
              #("status", json.string(status)),
            ])
          }),
        ),
      ]),
    ),
  ])
  |> json.to_string
}

pub fn instrument_snapshot() -> String {
  instrument_json("snapshot", [#("BTC/USD", "online"), #("ETH/USD", "online")])
}
