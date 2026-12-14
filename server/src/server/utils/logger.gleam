//// Structured logging with immutable context fields and an optional event sink.
////
//// Callers create a `LoggerFactory` at the composition root and finalize a
//// component `Logger` via `with_source` before passing it into a module.
////
//// Each emitted event sets `"source"` from the finalized logger and `"pid"` to
//// the emitting process's PID, overriding any supplied values. The PID is
//// captured at log time, so a logger can be shared across processes.

import gleam/dict.{type Dict}
import gleam/erlang/process
import gleam/order.{type Order, Lt}
import gleam/string
import glight

/// A structured event delivered to an injected sink.
/// The explicit message is separate from the fields, which include `"source"`
/// and the emitting `"pid"`.
pub type LogEntry {
  LogEntry(
    level: glight.LogLevel,
    message: String,
    fields: Dict(String, String),
  )
}

/// Unfinalized logging destination used at composition boundaries to construct
/// component loggers via `with_source`.
pub opaque type LoggerFactory {
  LoggerFactory(backend: Backend)
}

/// Immutable, source-scoped logging context and its destination.
pub opaque type Logger {
  Logger(source: String, context: glight.LoggerContext, backend: Backend)
}

type Backend {
  Erlang
  Sink(minimum_level: glight.LogLevel, emit: fn(LogEntry) -> Nil)
  Noop
}

/// Creates a logger factory backed by Erlang's logger.
pub fn factory() -> LoggerFactory {
  LoggerFactory(Erlang)
}

/// Creates a logger factory that delivers events at or above the minimum level
/// to the supplied sink. The sink runs synchronously in the emitting process.
pub fn factory_with_sink(
  minimum_level: glight.LogLevel,
  emit: fn(LogEntry) -> Nil,
) -> LoggerFactory {
  LoggerFactory(Sink(minimum_level, emit))
}

/// Finalizes a component logger with a fixed `"source"` field.
pub fn with_source(factory: LoggerFactory, source: String) -> Logger {
  Logger(source:, context: glight.logger(), backend: factory.backend)
}

/// Creates a silent logger that discards all events and skips lazy debug
/// builders. Intended for tests that do not assert on logs.
pub fn noop() -> Logger {
  Logger(source: "", context: glight.logger(), backend: Noop)
}

/// Returns a new logger with the field added or its previous value replaced.
/// The original logger is unchanged. Reserved fields (`"source"`, `"pid"`, and
/// `"msg"`) are always set by the logger at emission time.
pub fn with(logger: Logger, key: String, value: String) -> Logger {
  Logger(..logger, context: glight.with(logger.context, key, value))
}

pub fn debug(logger: Logger, message: String) -> Nil {
  log(logger, glight.Debug, message)
}

/// Builds and logs a debug event only when the given logger permits it. The
/// builder receives the finalized logger, supplies the fields and message, and
/// runs once in the emitting process. Keep field construction and message
/// formatting inside it to defer that work.
///
/// With the Erlang backend, later filters may still discard the event. Erlang
/// reports builder failures as diagnostic log events.
pub fn debug_lazy(
  logger: Logger,
  build: fn(Logger) -> #(Logger, String),
) -> Nil {
  case logger.backend {
    Erlang ->
      erlang_log_lazy(glight.Debug, fn(_) {
        let #(context, message) = build(logger)
        report(Logger(..context, source: logger.source), message)
      })

    Sink(glight.Debug, emit) -> {
      let #(context, message) = build(logger)
      emit_entry(
        emit,
        glight.Debug,
        Logger(..context, source: logger.source),
        message,
      )
    }

    // The sink's minimum level is above Debug (or the logger is a noop), so skip the builder.
    Sink(_, _) | Noop -> Nil
  }
}

pub fn info(logger: Logger, message: String) -> Nil {
  log(logger, glight.Info, message)
}

pub fn warning(logger: Logger, message: String) -> Nil {
  log(logger, glight.Warning, message)
}

pub fn error(logger: Logger, message: String) -> Nil {
  log(logger, glight.Error, message)
}

fn log(logger: Logger, level: glight.LogLevel, message: String) -> Nil {
  case logger.backend {
    Erlang -> emit_glight(context_for_log(logger), level, message)

    Sink(minimum_level, emit) ->
      case compare_levels(level, minimum_level) {
        Lt -> Nil
        _ -> emit_entry(emit, level, logger, message)
      }

    Noop -> Nil
  }
}

fn emit_glight(
  context: glight.LoggerContext,
  level: glight.LogLevel,
  message: String,
) -> Nil {
  let _ = case level {
    glight.Emergency -> glight.emergency(context, message)
    glight.Alert -> glight.alert(context, message)
    glight.Critical -> glight.critical(context, message)
    glight.Error -> glight.error(context, message)
    glight.Warning -> glight.warning(context, message)
    glight.Notice -> glight.notice(context, message)
    glight.Info -> glight.info(context, message)
    glight.Debug -> glight.debug(context, message)
  }
  Nil
}

fn context_for_log(logger: Logger) -> glight.LoggerContext {
  logger.context
  |> glight.with("source", logger.source)
  |> glight.with("pid", string.inspect(process.self()))
}

fn report(logger: Logger, message: String) -> glight.LoggerContext {
  logger
  |> context_for_log
  |> glight.with("msg", message)
}

fn emit_entry(
  emit: fn(LogEntry) -> Nil,
  level: glight.LogLevel,
  logger: Logger,
  message: String,
) -> Nil {
  let fields =
    logger
    |> context_for_log
    |> dict.delete("msg")
  emit(LogEntry(level, message, fields))
}

@external(erlang, "logger", "compare_levels")
fn compare_levels(
  level: glight.LogLevel,
  minimum_level: glight.LogLevel,
) -> Order

@external(erlang, "logger_ffi", "log_lazy")
fn erlang_log_lazy(
  level: glight.LogLevel,
  build_report: fn(Nil) -> glight.LoggerContext,
) -> Nil
