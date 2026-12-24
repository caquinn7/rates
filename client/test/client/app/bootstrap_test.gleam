//// Tests model construction from page data, startup failures, and how initial
//// rate responses settle converter rows.
////
//// `browser_fixture_ffi.mjs`, through `browser_fixture`, stubs WebSocket and
//// browser history and lets tests advance the initial loading timer.

import client.{FromRates}
import client/browser/websocket.{InvalidUrl, SocketInitFailed}
import client/converter.{Current, NotTracked, Waiting}
import client/converter/amount_input
import client/converter/side.{Left, Right}
import client/network/rates
import client/support/amount_fixture
import client/support/app_fixture
import client/support/browser_fixture
import client/support/rate_fixture
import client/url_state
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import shared/client_log_level.{Warning}
import shared/converter_state.{ConverterState}
import shared/converter_url.{ClientState}
import shared/currency.{Crypto, Fiat}
import shared/page_data.{PageData}
import shared/subscriptions/subscription_id
import shared/subscriptions/websocket_response.{SubscriptionUpdate}

pub fn startup_requires_both_default_converter_currencies_test() {
  let default = converter_state.default_converter
  let cases = [
    #(default.from, ConverterState(1027, 2781, 10.0)),
    #(default.to, ConverterState(1, 1027, 10.0)),
  ]

  list.each(cases, fn(example) {
    let #(missing_id, valid_converter) = example
    use <- browser_fixture.with_browser
    let data = app_fixture.page_data()
    let currencies =
      list.filter(data.currencies, fn(currency) { currency.id != missing_id })

    // Both the startup fallback and adding a row need the default pair,
    // even when a saved converter can be constructed from the catalog.
    list.each([default, valid_converter], fn(converter_state) {
      let seed = PageData(..data, currencies:, converters: [converter_state])

      assert browser_fixture.capture_panic(fn() { client.init(seed) })
        == Ok(
          "currency catalog is missing default converter currency ID "
          <> int.to_string(missing_id),
        )
      assert browser_fixture.url_write_count() == 0
      assert browser_fixture.socket_urls() == []
      assert browser_fixture.pending_timer_count() == 0
    })
  })
}

pub fn startup_invalid_resolved_url_reaches_application_update_test() {
  use <- browser_fixture.with_browser
  browser_fixture.set_page_url("ftp://rates.test/")
  let #(initial, effects) =
    client.init(PageData(..app_fixture.page_data(), converters: []))
  app_fixture.perform(effects)

  assert rates.get_status(initial.rate_connection) == rates.Connecting
  assert browser_fixture.socket_urls() == []
  let assert [message] = browser_fixture.take_messages()
  assert message
    == FromRates(
      rates.FromWebSocket(InvalidUrl("Unsupported WebSocket URL protocol: ftp:")),
    )
  assert browser_fixture.capture_panic(fn() { client.update(initial, message) })
    == Ok(
      "invalid url used to open websocket: Unsupported WebSocket URL protocol: ftp:",
    )
  assert browser_fixture.pending_timer_count() == 0
}

pub fn startup_socket_constructor_failure_reaches_application_update_test() {
  use <- browser_fixture.with_browser
  browser_fixture.set_socket_constructor_error(
    "SecurityError",
    "Socket blocked",
  )
  let #(initial, effects) =
    client.init(PageData(..app_fixture.page_data(), converters: []))
  app_fixture.perform(effects)

  assert rates.get_status(initial.rate_connection) == rates.Connecting
  assert browser_fixture.socket_urls() == []
  let assert [message] = browser_fixture.take_messages()
  assert message
    == FromRates(
      rates.FromWebSocket(SocketInitFailed("SecurityError: Socket blocked")),
    )
  assert browser_fixture.capture_panic(fn() { client.update(initial, message) })
    == Ok("websocket initialization failed: SecurityError: Socket blocked")
  assert browser_fixture.pending_timer_count() == 0
}

pub fn startup_preserves_rows_url_and_delayed_loading_test() {
  use <- browser_fixture.with_browser
  let encoded =
    app_fixture.page_data()
    |> page_data.encode
    |> json.to_string
  assert !string.contains(encoded, "\"rate\":")
  let assert Ok(data) = json.parse(encoded, page_data.decoder())
  let #(initial, effects) = client.init(data)

  assert app_fixture.saved_state() == ClientState(data.converters)
  assert url_state.from_converters(initial.converters)
    == app_fixture.saved_state()
  assert list.map(initial.converters, fn(target) {
      converter.get_rate_status(target)
    })
    == [Waiting(1, False), Waiting(2, False), Waiting(3, False)]
  assert initial.next_converter_id == 4
  assert initial.next_loading_token == 4
  assert !app_fixture.has_spinner(initial)
  assert !string.contains(app_fixture.render(initial), "price not tracked")
  assert string.contains(
    app_fixture.render(initial),
    "rate-indicator-converter-1",
  )
  assert string.contains(app_fixture.render(initial), "btn-info")

  app_fixture.perform(effects)
  assert browser_fixture.pending_timer_count() == 3
  browser_fixture.advance_time(299)
  assert browser_fixture.take_messages() == []
  browser_fixture.advance_time(1)
  let visible = app_fixture.deliver_messages(initial)
  assert list.map(visible.converters, fn(target) {
      converter.get_rate_status(target)
    })
    == [Waiting(1, True), Waiting(2, True), Waiting(3, True)]
  assert app_fixture.has_spinner(visible)
  assert app_fixture.saved_state() == ClientState(data.converters)
}

pub fn startup_quotes_settle_rows_independently_test() {
  use <- browser_fixture.with_browser
  let data =
    PageData(..app_fixture.page_data(), converters: [
      ConverterState(1, 2781, 10.0),
      ConverterState(1027, 2781, 20.0),
      ConverterState(2781, 1, 30.0),
    ])
  let #(initial, effects) = client.init(data)
  app_fixture.perform(effects)
  assert browser_fixture.pending_timer_count() == 3
  browser_fixture.open_socket()
  let connected = app_fixture.deliver_messages(initial)
  let settled =
    connected
    |> app_fixture.receive_response(SubscriptionUpdate(
      subscription_id.from_string_unsafe("converter-1"),
      app_fixture.quote(1, 2781, Some(rate_fixture.rate(2.0))),
    ))
    |> app_fixture.receive_response(SubscriptionUpdate(
      subscription_id.from_string_unsafe("converter-2"),
      app_fixture.quote(1027, 2781, None),
    ))

  let assert [current, untracked, waiting] = settled.converters
  assert converter.get_rate_status(current) == Current
  assert converter.get_rate_status(untracked) == NotTracked
  assert amount_input.get_display_text(
      converter.get_converter_input(untracked, Right).amount_input,
    )
    == "price not tracked"
  assert converter.get_rate_status(waiting) == Waiting(3, False)

  browser_fixture.advance_time(300)
  let visible = app_fixture.deliver_messages(settled)
  let assert [still_current, still_untracked, still_waiting] =
    visible.converters
  assert still_current == current
  assert still_untracked == untracked
  assert converter.get_rate_status(still_waiting) == Waiting(3, True)
}

pub fn fast_startup_responses_ignore_the_initial_loading_timer_test() {
  list.each([Some(rate_fixture.rate(2.0)), None], fn(price) {
    use <- browser_fixture.with_browser
    let data =
      PageData(..app_fixture.page_data(), converters: [
        ConverterState(1, 2781, 10.0),
      ])
    let #(initial, effects) = client.init(data)
    app_fixture.perform(effects)
    let settled =
      app_fixture.receive_response(
        initial,
        SubscriptionUpdate(
          subscription_id.from_string_unsafe("converter-1"),
          app_fixture.quote(1, 2781, price),
        ),
      )
    browser_fixture.advance_time(300)
    assert app_fixture.deliver_messages(settled) == settled
    assert !app_fixture.has_spinner(settled)
  })
}

pub fn model_from_page_data_constructs_waiting_converters_test() {
  let currencies = [
    Fiat(1, "United States Dollar", "USD", "$"),
    Crypto(2, "Bitcoin", "BTC", Some(1)),
    Crypto(3, "Ethereum", "ETH", Some(2)),
  ]
  let converter_states = [
    ConverterState(from: 1, to: 2, amount: 100.0),
    ConverterState(from: 2, to: 3, amount: 2.5),
  ]
  let data =
    PageData(
      currencies:,
      converters: converter_states,
      client_log_level: Warning,
    )

  let model = client.model_from_page_data(data)

  assert model.currencies == currencies
  assert rates.get_status(model.rate_connection) == rates.Connecting
  assert url_state.from_converters(model.converters).converters
    == converter_states

  let assert [converter1, converter2] = model.converters
  assert converter.get_id(converter1) == "converter-1"
  assert converter.get_id(converter2) == "converter-2"
  assert converter.get_selected_currency_id(converter1, Left) == 1
  assert converter.get_selected_currency_id(converter1, Right) == 2
  assert converter.get_selected_currency_id(converter2, Left) == 2
  assert converter.get_selected_currency_id(converter2, Right) == 3
  assert converter.get_parsed_amount(converter1, Left)
    == Some(amount_fixture.amount(100.0))
  assert converter.get_parsed_amount(converter2, Left)
    == Some(amount_fixture.amount(2.5))

  list.each(model.converters, fn(target) {
    assert converter.get_rate(target) == None
    assert converter.get_rate_status(target) == Waiting(0, False)
    assert converter.get_parsed_amount(target, Right) == None
    assert amount_input.get_display_text(
        converter.get_converter_input(target, Right).amount_input,
      )
      == ""
  })
}

pub fn model_from_page_data_preserves_duplicate_pairs_and_small_amounts_test() {
  let converter_states = [
    ConverterState(1, 2781, 0.00000001),
    ConverterState(1, 2781, 20.0),
  ]
  let data =
    PageData(
      currencies: [
        Crypto(1, "Bitcoin", "BTC", Some(1)),
        Fiat(2781, "United States Dollar", "USD", "$"),
      ],
      converters: converter_states,
      client_log_level: Warning,
    )

  let model = client.model_from_page_data(data)
  let assert [first, second] = model.converters
  assert converter.get_id(first) == "converter-1"
  assert converter.get_id(second) == "converter-2"
  assert url_state.from_converters(model.converters).converters
    == converter_states
  assert converter.get_rate_status(first) == Waiting(0, False)
  assert converter.get_rate_status(second) == Waiting(0, False)
}
