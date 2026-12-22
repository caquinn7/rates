import client/logger
import gleam/string

@external(javascript, "./logger_test_ffi.mjs", "capture")
fn capture(run: fn() -> Nil, cleanup: fn() -> Nil) -> String

fn messages() {
  logger.debug("debug")
  logger.info("info")
  logger.warning("warning")
  logger.error("error")
}

pub fn thresholds_and_runtime_changes_test() {
  let output =
    capture(
      fn() {
        logger.set_level(logger.Debug)
        messages()
        logger.set_level(logger.Info)
        messages()
        logger.set_level(logger.Warning)
        messages()
        logger.set_level(logger.Error)
        messages()
        logger.set_level(logger.Off)
        messages()
        logger.set_level(logger.Debug)
        logger.debug("again")
      },
      fn() { logger.set_level(logger.Off) },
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
