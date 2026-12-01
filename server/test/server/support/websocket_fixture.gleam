//// Loopback HTTP and WebSocket clients for route integration tests.

import exception
import gleam/erlang/process.{type Pid, type Subject}
import gleam/http/request
import gleam/int
import mist
import stratus

type BrowserMessage {
  Send(String)
  Close
}

pub opaque type Browser {
  Browser(pid: Pid, messages: Subject(stratus.InternalMessage(BrowserMessage)))
}

/// Runs a test with an HTTP server on an ephemeral loopback port.
pub fn with_http_application(handler, run) {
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
  run("http://127.0.0.1:" <> int.to_string(port), port)
}

/// Runs a test with a connected client and a subject for incoming text frames.
pub fn with_browser(url: String, run: fn(Browser, Subject(String)) -> a) -> a {
  let replies = process.new_subject()
  let assert Ok(request) = request.to(url)
  let assert Ok(browser) =
    request
    |> stratus.new(Nil)
    |> stratus.on_message(fn(state, message, conn) {
      handle_browser_message(state, message, conn, replies)
    })
    |> stratus.start
  use <- exception.defer(fn() { stop_process(browser.pid) })

  run(Browser(browser.pid, browser.data), replies)
}

pub fn pid(browser: Browser) -> Pid {
  browser.pid
}

pub fn send(browser: Browser, text: String) -> Nil {
  process.send(browser.messages, stratus.to_user_message(Send(text)))
}

pub fn close(browser: Browser) -> Nil {
  process.send(browser.messages, stratus.to_user_message(Close))
}

fn handle_browser_message(
  state: a,
  message: stratus.Message(BrowserMessage),
  conn: stratus.Connection,
  replies: Subject(String),
) -> stratus.Next(a, b) {
  case message {
    stratus.Text(text) -> {
      process.send(replies, text)
      stratus.continue(state)
    }

    stratus.User(Send(text)) -> {
      let assert Ok(_) = stratus.send_text_message(conn, text)
      stratus.continue(state)
    }

    stratus.User(Close) -> {
      let assert Ok(_) = stratus.close(conn, stratus.Normal(<<>>))
      stratus.stop()
    }

    stratus.Binary(_) -> stratus.continue(state)
  }
}

pub fn await_dead(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(1000)
  Nil
}

pub fn stop_process(pid: Pid) -> Nil {
  process.unlink(pid)
  process.kill(pid)
  await_dead(pid)
}
