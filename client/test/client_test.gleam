import client/logger
import gleeunit
import shared/client_log_level

pub fn main() {
  logger.set_level(client_log_level.Off)
  gleeunit.main()
}
