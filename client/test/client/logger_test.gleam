import client/logger
import gleam/string
import shared/client_log_level.{Debug, Error, Info, Off, Warning}

pub fn thresholds_and_runtime_changes_test() {
  let output =
    capture(
      fn() {
        logger.set_level(Debug)
        messages()
        logger.set_level(Info)
        messages()
        logger.set_level(Warning)
        messages()
        logger.set_level(Error)
        messages()
        logger.set_level(Off)
        messages()
        logger.set_level(Debug)
        logger.debug("again")
      },
      fn() { logger.set_level(Off) },
    )

  let expected =
    string.join(
      [
        "debug:debug|info:info|warn:warning|error:error",
        "info:info|warn:warning|error:error",
        "warn:warning|error:error",
        "error:error",
        "debug:again",
      ],
      "|",
    )
  assert output == expected
}

/// Captures synchronous console log calls made during `run` as pipe-separated
/// `method:message` entries in call order. Restores the original console methods
/// and invokes `cleanup` even if `run` throws.
@external(javascript, "./logger_test_ffi.mjs", "capture")
fn capture(run: fn() -> Nil, cleanup: fn() -> Nil) -> String

fn messages() {
  logger.debug("debug")
  logger.info("info")
  logger.warning("warning")
  logger.error("error")
}
