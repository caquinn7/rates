import gleam/string
import glight
import server/application
import server/env_config.{type EnvConfig}
import server/utils/logger.{type LoggerFactory}

pub fn main() {
  let env_config = load_env_config()
  let logger_factory = create_logger_factory(env_config.log_level)
  application.run(env_config, logger_factory)
}

fn load_env_config() -> EnvConfig {
  case env_config.load() {
    Ok(c) -> c
    Error(msg) -> panic as { "failed to load env_config: " <> msg }
  }
}

fn create_logger_factory(log_level: String) -> LoggerFactory {
  let log_level = case string.lowercase(log_level) {
    "error" -> glight.Error
    "warn" -> glight.Warning
    "info" -> glight.Info
    "debug" -> glight.Debug
    _ -> glight.Info
  }

  let assert Ok(Nil) =
    glight.configure([glight.Console, glight.File("server.log")])

  glight.set_log_level(log_level)
  glight.set_is_color(True)

  logger.factory()
}
