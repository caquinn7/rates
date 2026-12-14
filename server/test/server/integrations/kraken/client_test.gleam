import exception
import gleam/bytes_tree
import gleam/erlang/process
import gleam/http/response
import gleam/int
import gleam/option.{None}
import gleam/otp/actor
import mist
import server/integrations/kraken/client
import server/integrations/kraken/price_store
import server/utils/logger

pub fn startup_waits_for_websocket_handshake_test() {
  let handshake_started = process.new_subject()
  let handler = fn(req) {
    let resume = process.new_subject()
    process.send(handshake_started, resume)
    let assert Ok(Nil) = process.receive(resume, 1000)
    accept_websocket(req)
  }
  use url <- with_server(handler)

  let result = process.new_subject()
  let starter =
    process.spawn_unlinked(fn() {
      process.send(
        result,
        client.start_with_url(logger.noop(), price_store.new, url),
      )
      process.sleep_forever()
    })
  use <- exception.defer(fn() { stop_process(starter) })

  let assert Ok(resume) = process.receive(handshake_started, 1000)
  assert process.receive(result, 20) == Error(Nil)
  process.send(resume, Nil)

  let assert Ok(Ok(started)) = process.receive(result, 1000)
  stop_process(started.pid)
}

pub fn startup_returns_websocket_handshake_failure_test() {
  let handshake_started = process.new_subject()
  let handler = fn(_) {
    let resume = process.new_subject()
    process.send(handshake_started, resume)
    let assert Ok(Nil) = process.receive(resume, 1000)

    response.new(503)
    |> response.set_body(mist.Bytes(bytes_tree.new()))
  }
  use url <- with_server(handler)

  let create_store = fn() {
    panic as "Price store must not be created after a failed handshake"
  }

  let result = process.new_subject()
  let starter =
    process.spawn_unlinked(fn() {
      process.send(
        result,
        client.start_with_url(logger.noop(), create_store, url),
      )
    })
  use <- exception.defer(fn() { stop_process(starter) })

  let assert Ok(resume) = process.receive(handshake_started, 1000)
  assert process.receive(result, 20) == Error(Nil)
  process.send(resume, Nil)

  let assert Ok(Error(actor.InitFailed(_))) = process.receive(result, 1000)
}

pub fn startup_returns_the_price_store_creation_error_test() {
  use url <- with_server(accept_websocket)
  let diagnostic = "simulated ETS allocation error"
  let create_store = fn() { Error(diagnostic) }

  let assert Error(actor.InitFailed(reason)) =
    client.start_with_url(logger.noop(), create_store, url)
  assert reason == "Could not create Kraken price store\n" <> diagnostic
}

fn accept_websocket(req) {
  mist.websocket(
    req,
    on_init: fn(_) { #(Nil, None) },
    handler: fn(state, _, _) { mist.continue(state) },
    on_close: fn(_) { Nil },
  )
}

fn with_server(handler, run) {
  let ready = process.new_subject()
  let assert Ok(server) =
    handler
    |> mist.new
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(ready, port) })
    |> mist.start

  use <- exception.defer(fn() { stop_process(server.pid) })

  let assert Ok(port) = process.receive(ready, 1000)
  run("http://127.0.0.1:" <> int.to_string(port) <> "/ws")
}

fn stop_process(pid: process.Pid) {
  process.unlink(pid)
  let monitor = process.monitor(pid)
  process.kill(pid)

  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(1000)

  Nil
}
