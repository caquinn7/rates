import client/browser/websocket.{
  InvalidUrl, OnClose, OnTextMessage, OnUnsupportedMessageType, SocketInitFailed,
}
import client/support/browser_fixture
import gleam/dynamic
import gleam/list
import lustre/effect

pub fn init_resolves_paths_against_the_page_url_test() {
  let cases = [
    #("/ws/converter/", "https://rates.test:8443/ws/converter/"),
    #("/ws%23fragment", "https://rates.test:8443/ws%23fragment"),
    #("ws?pair=BTC", "https://rates.test:8443/app/ws?pair=BTC"),
    #("../ws", "https://rates.test:8443/ws"),
    #("//api.example/ws", "https://api.example/ws"),
    #("wss://api.example/ws", "wss://api.example/ws"),
    #("ws://api.example:9000/ws", "ws://api.example:9000/ws"),
  ]

  list.each(cases, fn(test_case) {
    use <- browser_fixture.with_browser
    let #(path, expected) = test_case
    browser_fixture.set_page_url("https://rates.test:8443/app/")

    init_socket(path)

    assert browser_fixture.socket_urls() == [expected]
    assert browser_fixture.take_messages() == []
  })
}

pub fn init_dispatches_invalid_url_for_unparseable_or_unsupported_urls_test() {
  let cases = [
    #("https://[invalid", "TypeError: Invalid URL"),
    #("ftp://api.example/ws", "Unsupported WebSocket URL protocol: ftp:"),
  ]

  list.each(cases, fn(test_case) {
    use <- browser_fixture.with_browser
    let #(path, reason) = test_case
    init_socket(path)

    assert browser_fixture.socket_urls() == []
    assert browser_fixture.take_messages() == [InvalidUrl(reason)]
  })
}

pub fn init_dispatches_invalid_url_for_url_fragments_test() {
  list.each(["/ws#fragment", "/ws#"], fn(path) {
    use <- browser_fixture.with_browser
    init_socket(path)

    assert browser_fixture.socket_urls() == []
    assert browser_fixture.take_messages()
      == [InvalidUrl("WebSocket URL cannot contain a fragment")]
  })
}

pub fn init_dispatches_socket_init_failed_when_the_socket_constructor_throws_test() {
  use <- browser_fixture.with_browser
  browser_fixture.set_page_url("https://rates.test/")
  let reason =
    "An insecure WebSocket connection may not be initiated from a page loaded over HTTPS."
  browser_fixture.set_socket_constructor_error("SecurityError", reason)

  init_socket("ws://api.example/ws")

  assert browser_fixture.socket_urls() == []
  assert browser_fixture.take_messages()
    == [SocketInitFailed("SecurityError: " <> reason)]
}

pub fn init_dispatches_text_and_rejects_binary_messages_test() {
  use <- browser_fixture.with_browser
  init_socket("/ws/converter")

  browser_fixture.receive_text_message("hello")
  browser_fixture.receive_binary_messages()
  browser_fixture.receive_text_message("")

  assert browser_fixture.take_messages()
    == [
      OnTextMessage("hello"),
      OnUnsupportedMessageType("Blob"),
      OnUnsupportedMessageType("ArrayBuffer"),
      OnTextMessage(""),
    ]
}

pub fn init_dispatches_raw_close_codes_test() {
  list.each([1000, 1006, 4001], fn(code) {
    use <- browser_fixture.with_browser
    init_socket("/ws/converter")

    browser_fixture.close_socket(code)

    assert browser_fixture.take_messages() == [OnClose(code)]
  })
}

fn init_socket(path: String) -> Nil {
  effect.perform(
    websocket.init(path),
    browser_fixture.record_message,
    fn(_, _) { Nil },
    fn(_) { Nil },
    dynamic.nil,
    fn(_, _) { Nil },
    fn(_, _) { Nil },
    fn(_) { Nil },
  )
}
