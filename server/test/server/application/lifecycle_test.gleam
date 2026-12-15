import exception
import gleam/erlang/atom
import gleam/erlang/process
import server/application/lifecycle

pub fn sigterm_signal_handler_invokes_shutdown_callback_test() {
  let triggered = process.new_subject()
  let assert Ok(handler_id) =
    lifecycle.install_sigterm_handler(fn() { process.send(triggered, Nil) })
  use <- exception.defer(fn() {
    lifecycle.uninstall_sigterm_handler(handler_id)
  })

  notify_sigterm()
  assert process.receive(triggered, 1000) == Ok(Nil)
}

fn notify_sigterm() -> Nil {
  erlang_gen_event_notify(
    atom.create("erl_signal_server"),
    atom.create("sigterm"),
  )
}

@external(erlang, "gen_event", "notify")
fn erlang_gen_event_notify(manager: atom.Atom, event: atom.Atom) -> Nil
