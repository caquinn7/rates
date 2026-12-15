//// Owns the application controller, root supervisor shutdown, and VM signals.

import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/result
import gleam/string
import server/utils/logger.{type Logger}

const controller_init_timeout_ms = 35_000

const default_shutdown_wait_ms = 20_000

/// Opaque handle to a running Rates application, holding the root supervisor
/// PID and its controller actor subject for orderly shutdown.
@internal
pub opaque type Application {
  Application(root_pid: Pid, controller: Subject(ControllerMessage))
}

type ControllerState {
  ControllerState(root_pid: Pid)
}

type ControllerMessage {
  Stop(reply: Subject(Nil))
  TrappedExit(process.ExitMessage)
}

@internal
pub type SignalHandlerId

type RunEvent {
  RootExited(process.Down)
  ShutdownSignal
}

/// Blocks until SIGTERM or root supervisor exit, then stops the VM.
pub fn run(app: Application, app_logger: Logger) -> Nil {
  let root_monitor = process.monitor(app.root_pid)
  // Unlink the controller after monitoring so an unexpected root supervisor
  // exit notifies us via the monitor and runs clean error logging + stop_vm(1).
  case process.subject_owner(app.controller) {
    Ok(controller_pid) -> process.unlink(controller_pid)
    Error(Nil) -> Nil
  }
  let signal_subject = process.new_subject()
  let signal_handler =
    install_sigterm_handler(fn() { process.send(signal_subject, Nil) })

  let selector =
    process.new_selector()
    |> process.select_specific_monitor(root_monitor, RootExited)
    |> process.select_map(signal_subject, fn(_) { ShutdownSignal })

  let event = process.selector_receive_forever(selector)
  process.demonitor_process(root_monitor)
  case signal_handler {
    Ok(id) -> uninstall_sigterm_handler(id)
    Error(_) -> Nil
  }

  case event {
    ShutdownSignal -> {
      app_logger
      |> logger.info("Received SIGTERM; shutting down server")

      stop(app)
      let _ = stop_vm(0)
      Nil
    }
    RootExited(down) -> {
      app_logger
      |> logger.with("reason", string.inspect(down.reason))
      |> logger.error("Application root supervisor exited")

      let _ = stop_vm(1)
      Nil
    }
  }
}

/// Returns the root supervisor's PID.
@internal
pub fn pid(app: Application) -> Pid {
  app.root_pid
}

/// Requests an orderly OTP `shutdown` of the application root supervisor and
/// waits for the tree to finish draining. Safe to call from any process and
/// idempotent when called repeatedly.
@internal
pub fn stop(app: Application) -> Nil {
  case process.subject_owner(app.controller) {
    Ok(controller_pid) -> {
      let monitor = process.monitor(controller_pid)
      let reply = process.new_subject()
      process.send(app.controller, Stop(reply))
      let _ =
        process.new_selector()
        |> process.select(reply)
        |> process.select_specific_monitor(monitor, fn(_) { Nil })
        |> process.selector_receive(default_shutdown_wait_ms + 1000)
      process.demonitor_process(monitor)
      Nil
    }
    Error(Nil) -> Nil
  }
}

/// Starts the controller as the OTP parent of the supplied root supervisor.
pub fn start(
  root_builder: static_supervisor.Builder,
) -> Result(Application, actor.StartError) {
  actor.new_with_initialiser(controller_init_timeout_ms, fn(self) {
    process.trap_exits(True)
    use started <- result.try(
      static_supervisor.start(root_builder)
      |> result.map_error(fn(error) {
        "Failed to start application root supervisor: " <> string.inspect(error)
      }),
    )
    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_trapped_exits(TrappedExit)

    ControllerState(root_pid: started.pid)
    |> actor.initialised
    |> actor.selecting(selector)
    |> actor.returning(Application(root_pid: started.pid, controller: self))
    |> Ok
  })
  |> actor.on_message(handle_controller_message)
  |> actor.start
  |> result.map(fn(started) { started.data })
}

fn handle_controller_message(
  state: ControllerState,
  message: ControllerMessage,
) -> actor.Next(ControllerState, ControllerMessage) {
  case message {
    Stop(reply) -> {
      shutdown_root(state.root_pid)
      process.send(reply, Nil)
      actor.stop()
    }

    TrappedExit(process.ExitMessage(pid, reason)) if pid == state.root_pid ->
      exit_with_reason(reason)

    TrappedExit(process.ExitMessage(_, process.Normal)) -> actor.continue(state)

    TrappedExit(process.ExitMessage(_, reason)) -> {
      shutdown_root(state.root_pid)
      exit_with_reason(reason)
    }
  }
}

fn shutdown_root(root_pid: Pid) -> Nil {
  let monitor = process.monitor(root_pid)
  process.send_abnormal_exit(root_pid, atom.create("shutdown"))
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(default_shutdown_wait_ms)
  process.demonitor_process(monitor)
  Nil
}

fn exit_with_reason(
  reason: process.ExitReason,
) -> actor.Next(ControllerState, ControllerMessage) {
  case reason {
    process.Normal -> actor.stop()
    process.Killed -> {
      process.trap_exits(False)
      process.kill(process.self())
      actor.stop()
    }
    process.Abnormal(reason) -> {
      process.trap_exits(False)
      process.send_abnormal_exit(process.self(), reason)
      actor.stop()
    }
  }
}

/// Replaces Erlang's default `erl_signal_handler` on `erl_signal_server` so
/// `SIGTERM` invokes `callback` instead of stopping the VM immediately.
@external(erlang, "application_signal_ffi", "install_sigterm_handler")
@internal
pub fn install_sigterm_handler(
  callback: fn() -> Nil,
) -> Result(SignalHandlerId, Dynamic)

/// Restores the previous `erl_signal_server` handler state using the token
/// returned by `install_sigterm_handler`.
@external(erlang, "application_signal_ffi", "uninstall_sigterm_handler")
@internal
pub fn uninstall_sigterm_handler(id: SignalHandlerId) -> Nil

@external(erlang, "init", "stop")
fn stop_vm(code: Int) -> Dynamic
