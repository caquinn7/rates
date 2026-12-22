import gleam/erlang/process.{type Pid}
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor.{type Supervisor}
import gleam/result
import mist
import server/web/router
import server/web/services.{type Services}
import shared/client_log_level.{type Level}

/// Starts the Mist supervisor with the application's request router.
pub fn start(
  bind: String,
  port: Int,
  secret_key_base: String,
  client_log_level: Level,
  services: Services,
  on_started: Option(fn(Pid, Int) -> Nil),
) -> actor.StartResult(Supervisor) {
  let builder =
    router.route_request(_, secret_key_base, client_log_level, services)
    |> mist.new
    |> mist.bind(bind)
    |> mist.port(port)

  case on_started {
    Some(callback) -> {
      let port_subject = process.new_subject()
      let builder =
        mist.after_start(builder, fn(port, _, _) {
          process.send(port_subject, port)
        })
      use started <- result.try(mist.start(builder))
      let started_port =
        process.receive(port_subject, 1000)
        |> result.unwrap(port)
      callback(started.pid, started_port)
      Ok(started)
    }
    None -> mist.start(builder)
  }
}
