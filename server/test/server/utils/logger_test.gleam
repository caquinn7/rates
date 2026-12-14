import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list
import gleam/string
import glight
import server/utils/logger.{LogEntry}

pub fn disabled_debug_never_evaluates_builder_test() {
  [glight.Info, glight.Warning, glight.Error]
  |> list.each(fn(level) {
    use events <- with_log_capture(level)
    let calls = process.new_subject()
    let context = logger.factory() |> logger.with_source("logger_test")

    let result =
      logger.debug_lazy(context, fn(log) {
        process.send(calls, Nil)
        #(log, "Disabled debug event")
      })

    assert result == Nil
    assert process.receive(calls, 0) == Error(Nil)
    assert process.receive(events, 0) == Error(Nil)
  })
}

pub fn enabled_debug_evaluates_builder_once_in_caller_process_test() {
  use events <- with_log_capture(glight.Debug)
  let calls = process.new_subject()
  let context = logger.factory() |> logger.with_source("logger_test")

  let result =
    logger.debug_lazy(context, fn(log) {
      process.send(calls, process.self())
      #(log, "Enabled debug event")
    })

  assert result == Nil
  assert process.receive(calls, 0) == Ok(process.self())
  assert process.receive(calls, 0) == Error(Nil)
  let assert Ok(event) = process.receive(events, 0)
  assert dict.get(report(event), "msg") == Ok("Enabled debug event")
  assert dict.get(report(event), "source") == Ok("logger_test")
  assert process.receive(events, 0) == Error(Nil)
}

pub fn lazy_debug_preserves_eager_report_test() {
  use events <- with_log_capture(glight.Debug)
  let context =
    logger.factory()
    |> logger.with_source("logger_test")
    |> logger.with("received", "payload")

  assert logger.debug(context, "Received websocket message") == Nil

  logger.debug_lazy(context, fn(log) { #(log, "Received websocket message") })

  let assert Ok(eager_event) = process.receive(events, 0)
  let assert Ok(lazy_event) = process.receive(events, 0)
  let expected =
    dict.from_list([
      #("source", "logger_test"),
      #("received", "payload"),
      #("msg", "Received websocket message"),
      #("pid", string.inspect(process.self())),
    ])

  assert report(eager_event) == expected
  assert report(lazy_event) == expected
  assert event_level(lazy_event) == "debug"
  assert process.receive(events, 0) == Error(Nil)
}

pub fn logging_overrides_supplied_source_msg_and_pid_test() {
  use events <- with_log_capture(glight.Debug)
  let context =
    logger.factory()
    |> logger.with_source("logger_test")
    |> logger.with("source", "supplied source")
    |> logger.with("msg", "supplied message")
    |> logger.with("pid", "supplied pid")

  logger.debug(context, "Explicit message")
  logger.debug_lazy(context, fn(log) {
    #(logger.with(log, "source", "lazy override"), "Explicit message")
  })

  let assert Ok(eager_event) = process.receive(events, 0)
  let assert Ok(lazy_event) = process.receive(events, 0)
  let expected =
    dict.from_list([
      #("source", "logger_test"),
      #("msg", "Explicit message"),
      #("pid", string.inspect(process.self())),
    ])

  assert report(eager_event) == expected
  assert report(lazy_event) == expected
  assert process.receive(events, 0) == Error(Nil)
}

pub fn lazy_debug_observes_runtime_level_changes_with_same_context_test() {
  use events <- with_log_capture(glight.Info)
  let calls = process.new_subject()
  let context =
    logger.factory()
    |> logger.with_source("logger_test")
  let build = fn(log) {
    process.send(calls, Nil)
    #(log, "Runtime level event")
  }

  logger.debug_lazy(context, build)
  assert process.receive(calls, 0) == Error(Nil)
  assert process.receive(events, 0) == Error(Nil)

  glight.set_log_level(glight.Debug)
  logger.debug_lazy(context, build)
  assert process.receive(calls, 0) == Ok(Nil)
  let assert Ok(_) = process.receive(events, 0)

  glight.set_log_level(glight.Warning)
  logger.debug_lazy(context, build)
  assert process.receive(calls, 0) == Error(Nil)
  assert process.receive(events, 0) == Error(Nil)

  glight.set_log_level(glight.Debug)
  logger.debug_lazy(context, build)
  assert process.receive(calls, 0) == Ok(Nil)
  let assert Ok(_) = process.receive(events, 0)
  assert process.receive(calls, 0) == Error(Nil)
  assert process.receive(events, 0) == Error(Nil)
}

pub fn builder_failure_emits_native_diagnostic_without_propagating_test() {
  use events <- with_log_capture(glight.Debug)
  let calls = process.new_subject()
  let context =
    logger.factory()
    |> logger.with_source("logger_test")

  let result =
    logger.debug_lazy(context, fn(_) {
      process.send(calls, Nil)
      panic as "debug builder failed"
    })

  assert result == Nil
  assert process.receive(calls, 0) == Ok(Nil)
  assert process.receive(calls, 0) == Error(Nil)
  let assert Ok(event) = process.receive(events, 0)
  assert event_level(event) == "debug"
  let diagnostic = format_message(event)
  assert string.contains(diagnostic, "LAZY_FUN CRASH")
  assert string.contains(diagnostic, "debug builder failed")
  let rendered_json = parse_json_fields(format_json(event))
  assert dict.get(rendered_json, "level") == Ok("debug")
  let assert Ok(json_msg) = dict.get(rendered_json, "msg")
  assert string.contains(json_msg, "LAZY_FUN CRASH")
  assert string.contains(json_msg, "debug builder failed")
  assert process.receive(events, 0) == Error(Nil)
}

pub fn erlang_eager_and_lazy_events_render_with_glight_formatter_test() {
  use events <- with_log_capture(glight.Debug)
  let context =
    logger.factory()
    |> logger.with_source("logger_test")
    |> logger.with("received", "eager")

  logger.info(context, "Eager structured")
  logger.debug_lazy(context, fn(log) {
    #(logger.with(log, "received", "lazy"), "Lazy structured")
  })

  let assert Ok(eager_event) = process.receive(events, 0)
  let assert Ok(lazy_event) = process.receive(events, 0)
  let pid = string.inspect(process.self())

  let eager_console = format_console(eager_event)
  assert string.contains(eager_console, "[INFO] Eager structured")
  assert string.contains(eager_console, "||- source: logger_test")
  assert string.contains(eager_console, "||- received: eager")
  assert string.contains(eager_console, "||- pid: " <> pid)

  let eager_json = parse_json_fields(format_json(eager_event))
  assert dict.get(eager_json, "level") == Ok("info")
  assert dict.get(eager_json, "msg") == Ok("Eager structured")
  assert dict.get(eager_json, "source") == Ok("logger_test")
  assert dict.get(eager_json, "received") == Ok("eager")
  assert dict.get(eager_json, "pid") == Ok(pid)
  assert dict.has_key(eager_json, "time")

  let lazy_console = format_console(lazy_event)
  assert string.contains(lazy_console, "[DEBG] Lazy structured")
  assert string.contains(lazy_console, "||- source: logger_test")
  assert string.contains(lazy_console, "||- received: lazy")
  assert string.contains(lazy_console, "||- pid: " <> pid)

  let lazy_json = parse_json_fields(format_json(lazy_event))
  assert dict.get(lazy_json, "level") == Ok("debug")
  assert dict.get(lazy_json, "msg") == Ok("Lazy structured")
  assert dict.get(lazy_json, "source") == Ok("logger_test")
  assert dict.get(lazy_json, "received") == Ok("lazy")
  assert dict.get(lazy_json, "pid") == Ok(pid)
  assert dict.has_key(lazy_json, "time")

  assert process.receive(events, 0) == Error(Nil)
}

pub fn sink_filters_events_and_skips_disabled_debug_builder_test() {
  let events = process.new_subject()
  let calls = process.new_subject()
  let context =
    logger.factory_with_sink(glight.Warning, process.send(events, _))
    |> logger.with_source("logger_test")

  logger.debug(context, "Filtered debug")
  logger.debug_lazy(context, fn(log) {
    process.send(calls, Nil)
    #(log, "Filtered lazy debug")
  })
  logger.info(context, "Filtered info")
  logger.warning(context, "At threshold")
  logger.error(context, "Above threshold")

  let fields =
    dict.from_list([
      #("source", "logger_test"),
      #("pid", string.inspect(process.self())),
    ])
  assert process.receive(calls, 0) == Error(Nil)
  assert process.receive(events, 0)
    == Ok(LogEntry(glight.Warning, "At threshold", fields))
  assert process.receive(events, 0)
    == Ok(LogEntry(glight.Error, "Above threshold", fields))
  assert process.receive(events, 0) == Error(Nil)
}

pub fn sink_uses_the_emitting_pid_and_preserves_structured_fields_test() {
  let events = process.new_subject()
  let calls = process.new_subject()
  let done = process.new_subject()
  let context =
    logger.factory_with_sink(glight.Debug, fn(entry) {
      process.send(events, #(process.self(), entry))
    })
    |> logger.with_source("logger_test")
    |> logger.with("source", "supplied source")
    |> logger.with("pid", "supplied pid")
    |> logger.with("msg", "supplied message")

  let emitter =
    process.spawn(fn() {
      logger.debug(context, "Eager message")
      logger.debug_lazy(context, fn(log) {
        process.send(calls, process.self())
        let built = logger.with(log, "detail", "built on demand")
        #(built, "Lazy message")
      })
      process.send(done, Nil)
    })

  let pid = string.inspect(emitter)
  let eager_fields = dict.from_list([#("source", "logger_test"), #("pid", pid)])
  let lazy_fields =
    dict.from_list([
      #("source", "logger_test"),
      #("detail", "built on demand"),
      #("pid", pid),
    ])

  assert process.receive(done, 1000) == Ok(Nil)
  assert process.receive(events, 0)
    == Ok(#(emitter, LogEntry(glight.Debug, "Eager message", eager_fields)))
  assert process.receive(events, 0)
    == Ok(#(emitter, LogEntry(glight.Debug, "Lazy message", lazy_fields)))
  assert process.receive(calls, 0) == Ok(emitter)
  assert process.receive(calls, 0) == Error(Nil)
  assert process.receive(events, 0) == Error(Nil)
}

pub fn noop_discards_events_and_skips_debug_lazy_builder_test() {
  use events <- with_log_capture(glight.Debug)
  let calls = process.new_subject()
  let silent = logger.noop()

  logger.debug(silent, "Discarded debug")
  logger.debug_lazy(silent, fn(log) {
    process.send(calls, Nil)
    #(log, "Discarded lazy debug")
  })
  logger.info(silent, "Discarded info")
  logger.warning(silent, "Discarded warning")
  logger.error(silent, "Discarded error")

  assert process.receive(calls, 0) == Error(Nil)
  assert process.receive(events, 0) == Error(Nil)
}

/// Runs a test at the given primary log level, passing it a subject that receives
/// raw Erlang log events emitted by the calling process. Returns the test's result.
///
/// Removes the temporary capture handler and restores the original primary
/// configuration even if the test panics.
fn with_log_capture(
  level: glight.LogLevel,
  run: fn(Subject(Dynamic)) -> a,
) -> a {
  let events = process.new_subject()
  with_capture(level, process.send(events, _), fn() { run(events) })
}

@external(erlang, "logger_test_ffi", "with_capture")
fn with_capture(
  level: glight.LogLevel,
  emit: fn(Dynamic) -> Nil,
  run: fn() -> a,
) -> a

fn report(event: Dynamic) -> Dict(String, String) {
  let assert Ok(message) =
    decode.run(event, decode.at([atom.create("msg")], decode.dynamic))
  let assert Ok(tag) = decode.run(message, decode.at([0], atom.decoder()))
  assert atom.to_string(tag) == "report"
  let assert Ok(fields) =
    decode.run(
      message,
      decode.at([1], decode.dict(decode.string, decode.string)),
    )
  fields
}

fn event_level(event: Dynamic) -> String {
  let assert Ok(level) =
    decode.run(event, decode.at([atom.create("level")], atom.decoder()))
  atom.to_string(level)
}

@external(erlang, "logger_test_ffi", "format_message")
fn format_message(event: Dynamic) -> String

@external(erlang, "logger_test_ffi", "format_console")
fn format_console(event: Dynamic) -> String

@external(erlang, "logger_test_ffi", "format_json")
fn format_json(event: Dynamic) -> String

fn parse_json_fields(line: String) -> Dict(String, String) {
  let assert Ok(fields) =
    json.parse(string.trim(line), decode.dict(decode.string, decode.string))
  fields
}
