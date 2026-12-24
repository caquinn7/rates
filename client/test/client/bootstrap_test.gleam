//// Tests client startup from page data, converter row changes, WebSocket
//// subscriptions and reconnects, and the timers for edits and rate indicators.
////
//// `browser_fixture_ffi.mjs`, through `browser_fixture`, stubs WebSocket and
//// browser history and controls time and reconnect jitter. Tests can drive
//// socket events, inspect outgoing messages and URL writes, and fire timers.

import client.{
  type Model, type Msg, FromRates, UserClickedAddConverter,
  UserClickedDeleteConverter,
}
import client/browser/websocket.{
  InvalidUrl, OnClose, OnTextMessage, SocketInitFailed,
}
import client/browser_fixture
import client/converter.{Current, Failed, NotTracked, Waiting}
import client/converter/amount_input
import client/converter/side.{Left, Right}
import client/network/rates
import client/ui/auto_resize_input.{InputEvent}
import client/url_state
import gleam/dynamic
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import lustre/dev/query
import lustre/dev/simulate
import lustre/effect.{type Effect}
import lustre/element
import shared/client_log_level.{Warning}
import shared/client_state.{type ClientState, ClientState, ConverterState}
import shared/currency.{Crypto, Fiat}
import shared/numbers/non_negative_float.{type NonNegativeFloat}
import shared/numbers/positive_float.{type PositiveFloat}
import shared/page_data.{type PageData, PageData}
import shared/rates/rate_request.{type RateRequest, RateRequest}
import shared/rates/rate_response.{type RateResponse, Kraken, RateResponse}
import shared/subscriptions/subscription_id
import shared/subscriptions/subscription_request.{SubscriptionRequest}
import shared/websocket_request.{Subscribe, Unsubscribe}
import shared/websocket_response.{
  type WebsocketResponse, RateUnavailable, SubscriptionFailed,
  SubscriptionUpdate,
}

pub fn startup_requires_both_default_converter_currencies_test() {
  let default = client_state.default_converter
  let cases = [
    #(default.from, ConverterState(1027, 2781, 10.0)),
    #(default.to, ConverterState(1, 1027, 10.0)),
  ]

  list.each(cases, fn(example) {
    let #(missing_id, valid_converter) = example
    use <- browser_fixture.with_browser
    let data = page_data()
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
  let #(initial, effects) = client.init(PageData(..page_data(), converters: []))
  perform(effects)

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
  let #(initial, effects) = client.init(PageData(..page_data(), converters: []))
  perform(effects)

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

pub fn reconnect_socket_constructor_failure_reaches_application_update_test() {
  use <- browser_fixture.with_browser
  browser_fixture.set_random(0.5)
  let initial = start_empty_client()
  let disconnected = close_and_deliver(initial)
  browser_fixture.set_socket_constructor_error(
    "SecurityError",
    "Socket blocked",
  )
  browser_fixture.advance_time(1000)
  let assert [retry] = browser_fixture.take_messages()
  assert retry == FromRates(rates.ReconnectDue)
  let reconnecting = update(disconnected, retry)

  assert rates.get_status(reconnecting.rate_connection) == rates.Reconnecting(1)
  assert browser_fixture.socket_urls() == ["https://rates.test/ws/converter"]
  let assert [failure] = browser_fixture.take_messages()
  assert failure
    == FromRates(
      rates.FromWebSocket(SocketInitFailed("SecurityError: Socket blocked")),
    )
  assert browser_fixture.capture_panic(fn() {
      client.update(reconnecting, failure)
    })
    == Ok("websocket initialization failed: SecurityError: Socket blocked")
  assert browser_fixture.pending_timer_count() == 0
}

pub fn startup_preserves_rows_url_and_delayed_loading_test() {
  use <- browser_fixture.with_browser
  let encoded =
    page_data()
    |> page_data.encode
    |> json.to_string
  assert !string.contains(encoded, "\"rate\":")
  let assert Ok(data) = json.parse(encoded, page_data.decoder())
  let #(initial, effects) = client.init(data)

  assert saved_state() == ClientState(data.converters)
  assert url_state.from_converters(initial.converters) == saved_state()
  assert list.map(initial.converters, fn(target) {
      converter.get_rate_status(target)
    })
    == [Waiting(1, False), Waiting(2, False), Waiting(3, False)]
  assert initial.next_converter_id == 4
  assert initial.next_loading_token == 4
  assert !has_spinner(initial)
  assert !string.contains(render(initial), "price not tracked")
  assert string.contains(render(initial), "rate-indicator-converter-1")
  assert string.contains(render(initial), "btn-info")

  perform(effects)
  assert browser_fixture.pending_timer_count() == 3
  browser_fixture.advance_time(299)
  assert browser_fixture.take_messages() == []
  browser_fixture.advance_time(1)
  let visible = deliver_messages(initial)
  assert list.map(visible.converters, fn(target) {
      converter.get_rate_status(target)
    })
    == [Waiting(1, True), Waiting(2, True), Waiting(3, True)]
  assert has_spinner(visible)
  assert saved_state() == ClientState(data.converters)
}

pub fn startup_single_row_controls_and_add_click_test() {
  use <- browser_fixture.with_browser
  let data =
    PageData(..page_data(), converters: [
      ConverterState(9999, 2781, 1.0),
      ConverterState(1, 2781, 10.0),
      ConverterState(1, 9999, 1.0),
    ])
  let #(initial, _) = client.init(data)
  assert_row_controls(initial, [#("converter-2", 1, 0)])

  let added = click_control(initial, "btn-info")
  assert_row_controls(added, [#("converter-2", 0, 1), #("converter-4", 1, 1)])
  assert list.map(added.converters, converter.get_rate_status)
    == [Waiting(1, False), Waiting(2, False)]
}

pub fn startup_multiple_row_controls_and_delete_clicks_test() {
  use <- browser_fixture.with_browser
  let data =
    PageData(..page_data(), converters: [
      ConverterState(1, 2781, 10.0),
      ConverterState(9999, 2781, 1.0),
      ConverterState(1027, 2781, 20.0),
      ConverterState(1, 2781, 30.0),
      ConverterState(1, 9999, 1.0),
    ])
  let #(initial, _) = client.init(data)
  assert_row_controls(initial, [
    #("converter-1", 0, 1),
    #("converter-3", 0, 1),
    #("converter-4", 1, 1),
  ])

  let after_first = click_control(initial, "btn-warning")
  assert_row_controls(after_first, [
    #("converter-3", 0, 1),
    #("converter-4", 1, 1),
  ])
  let after_next = click_control(after_first, "btn-warning")
  assert_row_controls(after_next, [#("converter-4", 1, 0)])
  assert list.map(after_next.converters, converter.get_rate_status)
    == [Waiting(3, False)]
}

// Inspect each real rendered row, including which converter it contains.
fn assert_row_controls(model: Model, expected: List(#(String, Int, Int))) {
  let rows = converter_rows(model)
  assert list.length(rows) == list.length(expected)

  rows
  |> list.zip(expected)
  |> list.each(fn(pair) {
    let #(row, #(id, adds, deletes)) = pair
    assert list.length(query.find_all(
        row,
        query.element(query.id("rate-indicator-" <> id)),
      ))
      == 1
    assert list.length(query.find_all(
        row,
        query.element(query.class("btn-info")),
      ))
      == adds
    assert list.length(query.find_all(
        row,
        query.element(query.class("btn-warning")),
      ))
      == deletes
  })
}

fn converter_rows(model: Model) -> List(element.Element(Msg)) {
  client.view(model)
  |> query.find_all(query.child(
    of: query.element(query.class("converters")),
    matching: query.tag("div"),
  ))
}

// Click the first matching control in the full application view.
fn click_control(model: Model, class: String) -> Model {
  simulate.application(
    init: fn(model) { #(model, effect.none()) },
    update: client.update,
    view: client.view,
  )
  |> simulate.start(model)
  |> simulate.click(query.element(query.class(class)))
  |> simulate.model
}

pub fn startup_quotes_settle_rows_independently_test() {
  use <- browser_fixture.with_browser
  let data =
    PageData(..page_data(), converters: [
      ConverterState(1, 2781, 10.0),
      ConverterState(1027, 2781, 20.0),
      ConverterState(2781, 1, 30.0),
    ])
  let #(initial, effects) = client.init(data)
  perform(effects)
  assert browser_fixture.pending_timer_count() == 3
  browser_fixture.open_socket()
  let connected = deliver_messages(initial)
  let settled =
    connected
    |> receive_response(SubscriptionUpdate(
      subscription_id.from_string_unsafe("converter-1"),
      quote(1, 2781, Some(rate(2.0))),
    ))
    |> receive_response(SubscriptionUpdate(
      subscription_id.from_string_unsafe("converter-2"),
      quote(1027, 2781, None),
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
  let visible = deliver_messages(settled)
  let assert [still_current, still_untracked, still_waiting] =
    visible.converters
  assert still_current == current
  assert still_untracked == untracked
  assert converter.get_rate_status(still_waiting) == Waiting(3, True)
}

pub fn websocket_subscribes_all_rows_and_keeps_received_rates_on_reconnect_test() {
  use <- browser_fixture.with_browser
  let data = page_data()
  let #(initial, effects) = client.init(data)
  perform(effects)
  browser_fixture.open_socket()
  let connected = deliver_messages(initial)
  assert connected.converters == initial.converters
  assert_subscriptions(browser_fixture.sent_messages())
  let loaded =
    receive_response(
      connected,
      SubscriptionUpdate(
        subscription_id.from_string_unsafe("converter-1"),
        quote(1, 2781, Some(rate(2.0))),
      ),
    )
  let assert [target, ..] = loaded.converters
  assert converter.get_rate_status(target) == Current

  let disconnected =
    update(loaded, FromRates(rates.FromWebSocket(OnClose(1001))))
  assert disconnected.converters == loaded.converters
  let reconnecting = update(disconnected, FromRates(rates.ReconnectDue))
  browser_fixture.open_socket()
  let reconnected = deliver_messages(reconnecting)
  assert reconnected.converters == loaded.converters
  assert_subscriptions(list.drop(browser_fixture.sent_messages(), 3))
  assert saved_state() == ClientState(data.converters)
}

pub fn reconnect_jitter_and_rounding_control_the_first_retry_test() {
  // Math.random is in [0, 1); rounding can still produce the upper bound.
  list.each(
    [#(0.0, 750), #(0.0009, 750), #(0.001, 751), #(0.999999, 1250)],
    fn(example) {
      let #(random, delay) = example
      use <- browser_fixture.with_browser
      browser_fixture.set_random(random)
      let initial = start_empty_client()
      let disconnected = close_and_deliver(initial)
      let _ = expect_retry(disconnected, delay, 1)
      Nil
    },
  )
}

pub fn reconnect_backoff_caps_and_resets_after_open_test() {
  use <- browser_fixture.with_browser
  browser_fixture.set_random(0.5)
  let initial = start_empty_client()

  // Each failed socket doubles the base delay until it reaches 30 seconds.
  // Continue past 32 attempts to exercise the cap over a prolonged outage.
  let after_failures =
    int.range(1, 34, initial, fn(model, attempt) {
      let disconnected = close_and_deliver(model)
      let delay = case attempt {
        1 -> 1000
        2 -> 2000
        3 -> 4000
        4 -> 8000
        5 -> 16_000
        _ -> 30_000
      }
      expect_retry(disconnected, delay, attempt)
    })

  browser_fixture.open_socket()
  let connected = deliver_messages(after_failures)
  assert rates.get_status(connected.rate_connection) == rates.Connected
  let disconnected = close_and_deliver(connected)
  let _ = expect_retry(disconnected, 1000, 1)
  Nil
}

pub fn capped_reconnect_delay_includes_jitter_test() {
  list.each([#(0.0, 22_500), #(0.999999, 37_500)], fn(example) {
    let #(random, capped_delay) = example
    use <- browser_fixture.with_browser
    browser_fixture.set_random(random)
    let initial = start_empty_client()
    let capped =
      int.range(1, 6, initial, fn(model, attempt) {
        let disconnected = close_and_deliver(model)
        // The first five delays at the two jitter extremes.
        let delay = case random, attempt {
          0.0, 1 -> 750
          0.0, 2 -> 1500
          0.0, 3 -> 3000
          0.0, 4 -> 6000
          0.0, _ -> 12_000
          _, 1 -> 1250
          _, 2 -> 2500
          _, 3 -> 5000
          _, 4 -> 10_000
          _, _ -> 20_000
        }
        expect_retry(disconnected, delay, attempt)
      })
    let disconnected = close_and_deliver(capped)
    let _ = expect_retry(disconnected, capped_delay, 6)
    Nil
  })
}

fn start_empty_client() -> Model {
  let #(model, effects) = client.init(PageData(..page_data(), converters: []))
  perform(effects)
  assert list.length(browser_fixture.socket_urls()) == 1
  model
}

fn close_and_deliver(model: Model) -> Model {
  browser_fixture.close_socket(1001)
  let disconnected = deliver_messages(model)
  assert browser_fixture.pending_timer_count() == 1
  disconnected
}

fn expect_retry(model: Model, delay: Int, attempt: Int) -> Model {
  let socket_count = list.length(browser_fixture.socket_urls())
  browser_fixture.advance_time(delay - 1)
  assert browser_fixture.take_messages() == []
  assert list.length(browser_fixture.socket_urls()) == socket_count
  browser_fixture.advance_time(1)
  let messages = browser_fixture.take_messages()
  assert messages == [FromRates(rates.ReconnectDue)]
  let retried = list.fold(messages, model, update)
  assert rates.get_status(retried.rate_connection)
    == rates.Reconnecting(attempt)
  assert list.length(browser_fixture.socket_urls()) == socket_count + 1
  assert browser_fixture.pending_timer_count() == 0
  retried
}

pub fn websocket_subscribes_to_current_converters_after_disconnected_changes_test() {
  use <- browser_fixture.with_browser
  let #(initial, effects) = client.init(page_data())
  perform(effects)
  browser_fixture.open_socket()
  let connected = deliver_messages(initial)
  let initial_messages = browser_fixture.sent_messages()
  assert_subscriptions(initial_messages)

  browser_fixture.close_socket(1001)
  let disconnected = deliver_messages(connected)
  let updated =
    disconnected
    |> update(UserClickedDeleteConverter("converter-2"))
    |> update(UserClickedAddConverter)
    |> update(client.ConverterMessage(
      "converter-1",
      converter.UserClickedCurrencySelector(Left),
    ))
    |> update(client.ConverterMessage(
      "converter-1",
      converter.UserSelectedCurrency(
        Left,
        Crypto(1027, "Ethereum", "ETH", Some(2)),
      ),
    ))

  // Changes are persisted while disconnected, with no WebSocket traffic.
  assert browser_fixture.sent_messages() == initial_messages
  let expected_state =
    ClientState([
      ConverterState(1027, 2781, 0.00000001),
      ConverterState(1, 2781, 30.0),
      ConverterState(1, 2781, 1.0),
    ])
  assert saved_state() == expected_state

  browser_fixture.advance_time(1250)
  let reconnecting = deliver_messages(updated)
  assert rates.get_status(reconnecting.rate_connection) == rates.Reconnecting(1)
  assert browser_fixture.sent_messages() == initial_messages

  browser_fixture.open_socket()
  let reconnected = deliver_messages(reconnecting)

  assert rates.get_status(reconnected.rate_connection) == rates.Connected
  assert reconnected.converters == reconnecting.converters
  assert subscriptions(list.drop(
      browser_fixture.sent_messages(),
      list.length(initial_messages),
    ))
    == [
      #("converter-1", RateRequest(1027, 2781)),
      #("converter-3", RateRequest(1, 2781)),
      #("converter-4", RateRequest(1, 2781)),
    ]
  assert saved_state() == expected_state
}

pub fn connected_currency_changes_subscribe_only_the_changed_converter_test() {
  list.each([Left, Right], fn(side) {
    use <- browser_fixture.with_browser
    let connected = two_current_converters()
    let assert [unchanged, _] = connected.converters
    let before = browser_fixture.sent_messages()
    let ethereum = Crypto(1027, "Ethereum", "ETH", Some(2))

    let changed =
      connected
      |> update(client.ConverterMessage(
        "converter-2",
        converter.UserClickedCurrencySelector(side),
      ))
      |> update(client.ConverterMessage(
        "converter-2",
        converter.UserSelectedCurrency(side, ethereum),
      ))

    let assert [still_unchanged, target] = changed.converters
    assert still_unchanged == unchanged
    assert converter.get_selected_currency_id(target, side) == 1027
    let request = case side {
      Left -> RateRequest(1027, 2781)
      Right -> RateRequest(1, 1027)
    }
    let assert [message] =
      list.drop(browser_fixture.sent_messages(), list.length(before))
    assert json.parse(message, websocket_request.decoder())
      == Ok(
        Subscribe([
          SubscriptionRequest(
            subscription_id.from_string_unsafe("converter-2"),
            request,
          ),
        ]),
      )
  })
}

pub fn connected_deletion_unsubscribes_only_the_deleted_converter_test() {
  use <- browser_fixture.with_browser
  let connected = two_current_converters()
  let assert [unchanged, _] = connected.converters
  let before = browser_fixture.sent_messages()

  let deleted = update(connected, UserClickedDeleteConverter("converter-2"))

  assert deleted.converters == [unchanged]
  let assert [message] =
    list.drop(browser_fixture.sent_messages(), list.length(before))
  assert json.parse(message, websocket_request.decoder())
    == Ok(Unsubscribe(subscription_id.from_string_unsafe("converter-2")))
}

pub fn connection_failure_before_first_quote_recovers_without_losing_state_test() {
  use <- browser_fixture.with_browser
  let data = page_data()
  let #(initial, effects) = client.init(data)
  perform(effects)

  let disconnected =
    update(initial, FromRates(rates.FromWebSocket(OnClose(1001))))
  assert disconnected.converters == initial.converters
  assert saved_state() == ClientState(data.converters)
  assert browser_fixture.sent_messages() == []

  // Include the first retry's maximum positive jitter.
  browser_fixture.advance_time(1250)
  let reconnecting = deliver_messages(disconnected)
  assert rates.get_status(reconnecting.rate_connection) == rates.Reconnecting(1)
  assert has_spinner(reconnecting)
  assert url_state.from_converters(reconnecting.converters)
    == ClientState(data.converters)

  browser_fixture.open_socket()
  let connected = deliver_messages(reconnecting)
  assert_subscriptions(browser_fixture.sent_messages())
  let loaded =
    receive_response(
      connected,
      SubscriptionUpdate(
        subscription_id.from_string_unsafe("converter-1"),
        quote(1, 2781, Some(rate(2.0))),
      ),
    )
  let assert [target, ..] = loaded.converters
  assert converter.get_rate_status(target) == Current
  assert converter.get_parsed_amount(target, Right) == Some(amount(0.00000002))
  assert saved_state() == ClientState(data.converters)
}

pub fn websocket_failure_then_success_preserves_saved_amounts_test() {
  use <- browser_fixture.with_browser
  let data = page_data()
  let #(initial, effects) = client.init(data)
  perform(effects)
  browser_fixture.open_socket()
  let connected = deliver_messages(initial)
  let id = subscription_id.from_string_unsafe("converter-1")
  let failed =
    receive_response(
      connected,
      SubscriptionFailed(id, RateRequest(1, 2781), RateUnavailable),
    )
  let assert [target, ..] = failed.converters
  assert converter.get_rate_status(target) == Failed(RateUnavailable)
  assert converter.get_parsed_amount(target, Left) == Some(amount(0.00000001))
  assert amount_input.get_display_text(
      converter.get_converter_input(target, Right).amount_input,
    )
    == ""
  assert string.contains(
    render(failed),
    "Rate unavailable. Retrying automatically.",
  )
  assert saved_state() == ClientState(data.converters)

  let recovered =
    receive_response(
      failed,
      SubscriptionUpdate(id, quote(1, 2781, Some(rate(2.0)))),
    )
  let assert [target, ..] = recovered.converters
  assert converter.get_rate_status(target) == Current
  assert converter.get_parsed_amount(target, Right) == Some(amount(0.00000002))
  assert !string.contains(render(recovered), "Rate unavailable")
  assert url_state.from_converters(recovered.converters)
    == ClientState(data.converters)
  assert saved_state() == ClientState(data.converters)
}

pub fn rate_loss_saves_restored_left_amount_and_schedules_snapshot_test() {
  use <- browser_fixture.with_browser
  let data =
    PageData(..page_data(), converters: [ConverterState(1, 2781, 10.0)])
  let #(initial, effects) = client.init(data)
  perform(effects)
  browser_fixture.open_socket()
  let connected = deliver_messages(initial)
  let id = subscription_id.from_string_unsafe("converter-1")
  let loaded =
    receive_response(
      connected,
      SubscriptionUpdate(id, quote(1, 2781, Some(rate(2.0)))),
    )
  let assert [target] = loaded.converters
  let invalid = converter.with_amount(target, Left, "1,00")
  let pending =
    loaded
    |> client.model_with_converter(invalid)
    |> update(client.ConverterMessage(
      "converter-1",
      converter.UserFocusedAmount(Left, InputEvent("1,00", 4, 4)),
    ))
    |> update(client.ConverterMessage(
      "converter-1",
      converter.UserEnteredAmount(Left, InputEvent("25", 2, 2)),
    ))
  let assert [target] = pending.converters
  assert converter.get_parsed_amount(target, Left) == None
  assert saved_state() == ClientState(data.converters)
  let previous_writes = browser_fixture.url_write_count()

  let untracked =
    receive_response(pending, SubscriptionUpdate(id, quote(1, 2781, None)))
  let assert [target] = untracked.converters
  assert converter.get_rate_status(target) == NotTracked
  assert converter.get_parsed_amount(target, Left) == Some(amount(25.0))
  let expected_state = ClientState([ConverterState(1, 2781, 25.0)])
  assert saved_state() == expected_state
  assert browser_fixture.url_write_count() == previous_writes + 1

  // The old commit timer is now stale and must not schedule another snapshot.
  browser_fixture.advance_time(300)
  assert deliver_messages(untracked) == untracked
  assert browser_fixture.url_write_count() == previous_writes + 1
  browser_fixture.advance_time(699)
  assert browser_fixture.take_messages() == []
  browser_fixture.advance_time(1)
  let assert [client.AppScheduledStateSnapshot] =
    browser_fixture.take_messages()
  let _ = update(untracked, client.AppScheduledStateSnapshot)
  assert saved_state() == expected_state
  assert browser_fixture.url_write_count() == previous_writes + 2

  browser_fixture.advance_time(1999)
  assert browser_fixture.take_messages() == []
  browser_fixture.advance_time(1)
  assert browser_fixture.take_messages()
    == [
      client.AppScheduledRateChangeIndicatorReset("converter-1", Right, 1),
    ]
}

pub fn fast_startup_responses_ignore_the_initial_loading_timer_test() {
  list.each([Some(rate(2.0)), None], fn(price) {
    use <- browser_fixture.with_browser
    let data =
      PageData(..page_data(), converters: [ConverterState(1, 2781, 10.0)])
    let #(initial, effects) = client.init(data)
    perform(effects)
    let settled =
      receive_response(
        initial,
        SubscriptionUpdate(
          subscription_id.from_string_unsafe("converter-1"),
          quote(1, 2781, price),
        ),
      )
    browser_fixture.advance_time(300)
    assert deliver_messages(settled) == settled
    assert !has_spinner(settled)
  })
}

pub fn startup_loading_timer_does_not_affect_a_replacement_converter_test() {
  use <- browser_fixture.with_browser
  let data =
    PageData(..page_data(), converters: [ConverterState(1, 2781, 10.0)])
  let #(initial, effects) = client.init(data)
  perform(effects)
  browser_fixture.advance_time(100)
  let removed = update(initial, UserClickedDeleteConverter("converter-1"))
  let added = update(removed, UserClickedAddConverter)
  let assert [target] = added.converters
  assert converter.get_id(target) == "converter-2"
  assert converter.get_rate_status(target) == Waiting(2, False)

  browser_fixture.advance_time(200)
  assert deliver_messages(added) == added
  browser_fixture.advance_time(100)
  let visible = deliver_messages(added)
  let assert [target] = visible.converters
  assert converter.get_rate_status(target) == Waiting(2, True)
}

pub fn converter_ids_keep_increasing_after_skipped_initial_rows_and_deletions_test() {
  use <- browser_fixture.with_browser
  let data =
    PageData(..page_data(), converters: [
      ConverterState(1, 2781, 10.0),
      ConverterState(9999, 2781, 20.0),
      ConverterState(1027, 2781, 30.0),
      ConverterState(1, 9999, 40.0),
    ])
  let #(initial, effects) = client.init(data)
  perform(effects)
  browser_fixture.open_socket()
  let connected = deliver_messages(initial)
  assert list.map(connected.converters, converter.get_id)
    == ["converter-1", "converter-3"]
  assert connected.next_converter_id == 5

  let added = update(connected, UserClickedAddConverter)
  assert list.map(added.converters, converter.get_id)
    == ["converter-1", "converter-3", "converter-5"]

  let final =
    list.fold(
      ["converter-6", "converter-7", "converter-8"],
      added,
      fn(model, id) {
        let assert [_, _, last] = model.converters
        let replaced =
          model
          |> update(UserClickedDeleteConverter(converter.get_id(last)))
          |> update(UserClickedAddConverter)
        assert list.map(replaced.converters, converter.get_id)
          == ["converter-1", "converter-3", id]
        replaced
      },
    )
  assert final.next_converter_id == 9
}

pub fn deleted_converter_amount_timer_cannot_commit_replacement_edit_test() {
  use <- browser_fixture.with_browser
  let original = two_current_converters()
  let old_pending =
    original
    |> update(client.ConverterMessage(
      "converter-2",
      converter.UserFocusedAmount(Left, InputEvent("20", 2, 2)),
    ))
    |> update(client.ConverterMessage(
      "converter-2",
      converter.UserEnteredAmount(Left, InputEvent("25", 2, 2)),
    ))
  browser_fixture.advance_time(100)

  let replacement_id = "converter-3"
  let replacement =
    old_pending
    |> update(UserClickedDeleteConverter("converter-2"))
    |> update(UserClickedAddConverter)
    |> receive_response(SubscriptionUpdate(
      subscription_id.from_string_unsafe(replacement_id),
      quote(1, 2781, Some(rate(2.0))),
    ))
  let pending =
    replacement
    |> update(client.ConverterMessage(
      replacement_id,
      converter.UserFocusedAmount(Left, InputEvent("1", 1, 1)),
    ))
    |> update(client.ConverterMessage(
      replacement_id,
      converter.UserEnteredAmount(Left, InputEvent("123", 3, 3)),
    ))
  let assert [_, target] = pending.converters
  let input = converter.get_converter_input(target, Left).amount_input
  assert converter.get_id(target) == replacement_id
  assert amount_input.get_edit_draft(input) == Some("123")
  assert amount_input.has_pending_edit(input)
  assert converter.get_parsed_amount(target, Left) == Some(amount(1.0))
  let previous_writes = browser_fixture.url_write_count()

  // Both edits have revision 2, but the first timer belongs to the deleted row.
  browser_fixture.advance_time(200)
  let stale_messages = browser_fixture.take_messages()
  assert list.contains(
    stale_messages,
    client.ConverterMessage("converter-2", converter.AmountCommitDue(Left, 2)),
  )
  let unchanged = list.fold(stale_messages, pending, update)
  assert unchanged == pending
  assert browser_fixture.url_write_count() == previous_writes

  browser_fixture.advance_time(99)
  assert browser_fixture.take_messages() == []
  browser_fixture.advance_time(1)
  let messages = browser_fixture.take_messages()
  assert list.contains(
    messages,
    client.ConverterMessage(replacement_id, converter.AmountCommitDue(Left, 2)),
  )
  let committed = list.fold(messages, unchanged, update)
  let assert [_, target] = committed.converters
  assert converter.get_parsed_amount(target, Left) == Some(amount(123.0))
  assert converter.get_parsed_amount(target, Right) == Some(amount(246.0))
  assert !amount_input.has_pending_edit(
    converter.get_converter_input(target, Left).amount_input,
  )

  browser_fixture.advance_time(999)
  assert browser_fixture.take_messages() == []
  browser_fixture.advance_time(1)
  let _ = deliver_messages(committed)
  assert saved_state()
    == ClientState([
      ConverterState(1, 2781, 10.0),
      ConverterState(1, 2781, 123.0),
    ])
  assert browser_fixture.url_write_count() == previous_writes + 1
}

pub fn overlapping_rate_updates_keep_the_new_indicator_until_its_own_timer_test() {
  use <- browser_fixture.with_browser
  let initial = two_current_converters()
  browser_fixture.advance_time(2900)
  let id = subscription_id.from_string_unsafe("converter-1")
  let changed =
    receive_response(
      initial,
      SubscriptionUpdate(id, quote(1, 2781, Some(rate(3.0)))),
    )
  let assert [target, _] = changed.converters
  assert amount_input.get_border_color(
      converter.get_converter_input(target, Right).amount_input,
    )
    == Some(amount_input.Increased)

  // The initial quote's timer must not clear the more recent indication.
  browser_fixture.advance_time(100)
  let after_old_timer = deliver_messages(changed)
  let assert [target, other] = after_old_timer.converters
  assert amount_input.get_border_color(
      converter.get_converter_input(target, Right).amount_input,
    )
    == Some(amount_input.Increased)
  assert amount_input.get_border_color(
      converter.get_converter_input(other, Right).amount_input,
    )
    == None

  browser_fixture.advance_time(2899)
  assert browser_fixture.take_messages() == []
  browser_fixture.advance_time(1)
  let settled = deliver_messages(after_old_timer)
  let assert [target, _] = settled.converters
  assert amount_input.get_border_color(
      converter.get_converter_input(target, Right).amount_input,
    )
    == None
}

pub fn unchanged_rate_refreshes_the_indicator_for_its_full_duration_test() {
  use <- browser_fixture.with_browser
  let initial = two_current_converters()
  browser_fixture.advance_time(2900)
  let id = subscription_id.from_string_unsafe("converter-1")
  let refreshed =
    receive_response(
      initial,
      SubscriptionUpdate(id, quote(1, 2781, Some(rate(2.0)))),
    )
  browser_fixture.advance_time(100)
  let after_old_timer = deliver_messages(refreshed)
  let assert [target, _] = after_old_timer.converters
  assert amount_input.get_border_color(
      converter.get_converter_input(target, Right).amount_input,
    )
    == Some(amount_input.NoChange)
  browser_fixture.advance_time(2900)
  let settled = deliver_messages(after_old_timer)
  let assert [target, _] = settled.converters
  assert amount_input.get_border_color(
      converter.get_converter_input(target, Right).amount_input,
    )
    == None
}

pub fn rate_received_during_pending_edit_does_not_extend_existing_indicator_test() {
  use <- browser_fixture.with_browser
  let initial = two_current_converters()
  browser_fixture.advance_time(2900)
  let pending =
    initial
    |> update(client.ConverterMessage(
      "converter-1",
      converter.UserFocusedAmount(Left, InputEvent("10", 2, 2)),
    ))
    |> update(client.ConverterMessage(
      "converter-1",
      converter.UserEnteredAmount(Left, InputEvent("11", 2, 2)),
    ))
  let id = subscription_id.from_string_unsafe("converter-1")
  let received =
    receive_response(
      pending,
      SubscriptionUpdate(id, quote(1, 2781, Some(rate(3.0)))),
    )
  let assert [target, _] = received.converters
  assert amount_input.get_border_color(
      converter.get_converter_input(target, Right).amount_input,
    )
    == Some(amount_input.NoChange)
  browser_fixture.advance_time(100)
  let after_old_timer = deliver_messages(received)
  let assert [target, _] = after_old_timer.converters
  assert amount_input.get_border_color(
      converter.get_converter_input(target, Right).amount_input,
    )
    == None
}

pub fn indicator_timers_are_independent_for_each_side_test() {
  use <- browser_fixture.with_browser
  let initial = two_current_converters()
  browser_fixture.advance_time(2900)
  let assert [target, _] = initial.converters
  let switched =
    client.model_with_converter(
      initial,
      converter.with_amount(target, Right, "20"),
    )
  let id = subscription_id.from_string_unsafe("converter-1")
  let received =
    receive_response(
      switched,
      SubscriptionUpdate(id, quote(1, 2781, Some(rate(3.0)))),
    )
  browser_fixture.advance_time(100)
  let after_old_timer = deliver_messages(received)
  let assert [target, _] = after_old_timer.converters
  assert amount_input.get_border_color(
      converter.get_converter_input(target, Right).amount_input,
    )
    == None
  assert amount_input.get_border_color(
      converter.get_converter_input(target, Left).amount_input,
    )
    == Some(amount_input.Increased)
  browser_fixture.advance_time(2900)
  let settled = deliver_messages(after_old_timer)
  let assert [target, _] = settled.converters
  assert amount_input.get_border_color(
      converter.get_converter_input(target, Left).amount_input,
    )
    == None
}

pub fn deleted_converter_rate_messages_and_reset_cannot_affect_replacement_test() {
  use <- browser_fixture.with_browser
  let original = two_current_converters()
  browser_fixture.advance_time(100)
  let deleted_id = subscription_id.from_string_unsafe("converter-2")
  let replacement_id = subscription_id.from_string_unsafe("converter-3")
  let replacement =
    original
    |> update(UserClickedDeleteConverter("converter-2"))
    |> update(UserClickedAddConverter)
    |> receive_response(SubscriptionUpdate(
      replacement_id,
      quote(1, 2781, Some(rate(4.0))),
    ))
  let assert [_, target] = replacement.converters
  assert converter.get_rate(target) == Some(rate(4.0))
  assert amount_input.get_border_color(
      converter.get_converter_input(target, Right).amount_input,
    )
    == Some(amount_input.NoChange)

  list.each(
    [
      SubscriptionUpdate(deleted_id, quote(1, 2781, Some(rate(5.0)))),
      SubscriptionFailed(deleted_id, RateRequest(1, 2781), RateUnavailable),
    ],
    fn(response) {
      assert receive_response(replacement, response) == replacement
    },
  )

  browser_fixture.advance_time(2900)
  let messages = browser_fixture.take_messages()
  assert list.contains(
    messages,
    client.AppScheduledRateChangeIndicatorReset("converter-2", Right, 1),
  )
  let after_old_reset = list.fold(messages, replacement, update)
  let assert [_, still_glowing] = after_old_reset.converters
  assert still_glowing == target

  browser_fixture.advance_time(100)
  let after_new_reset = deliver_messages(after_old_reset)
  let assert [_, settled] = after_new_reset.converters
  assert amount_input.get_border_color(
      converter.get_converter_input(settled, Right).amount_input,
    )
    == None
}

pub fn waiting_converters_still_allow_adding_a_converter_test() {
  use <- browser_fixture.with_browser
  let data = page_data()
  let #(initial, effects) = client.init(data)
  perform(effects)
  browser_fixture.open_socket()
  let connected = deliver_messages(initial)

  // Keep the existing rows and append a converter with the default state.
  let updated = update(connected, UserClickedAddConverter)
  let assert [first, second, third, new_converter] = updated.converters
  assert [first, second, third] == connected.converters
  assert converter.get_id(new_converter) == "converter-4"
  assert converter.get_selected_currency_id(new_converter, Left) == 1
  assert converter.get_selected_currency_id(new_converter, Right) == 2781
  assert converter.get_parsed_amount(new_converter, Left) == Some(amount(1.0))
  assert converter.get_rate_status(new_converter) == Waiting(4, False)

  // Send one new subscription after the three startup subscriptions.
  let assert [_, _, _, subscription_message] = browser_fixture.sent_messages()
  let assert Ok(Subscribe([subscription])) =
    json.parse(subscription_message, websocket_request.decoder())
  assert subscription_id.to_string(subscription.id) == "converter-4"
  assert subscription.rate_request == RateRequest(1, 2781)

  // Persist the new converter alongside the original state.
  let expected_converters =
    list.append(data.converters, [ConverterState(1, 2781, 1.0)])
  assert saved_state() == ClientState(expected_converters)
}

fn page_data() -> PageData {
  PageData(
    client_log_level: Warning,
    currencies: [
      Crypto(1, "Bitcoin", "BTC", Some(1)),
      Crypto(1027, "Ethereum", "ETH", Some(2)),
      Fiat(2781, "US Dollar", "USD", "$"),
    ],
    converters: [
      ConverterState(1, 2781, 0.00000001),
      ConverterState(1027, 2781, 20.0),
      ConverterState(1, 2781, 30.0),
    ],
  )
}

fn two_current_converters() -> Model {
  let data =
    PageData(..page_data(), converters: [
      ConverterState(1, 2781, 10.0),
      ConverterState(1, 2781, 20.0),
    ])
  let #(initial, effects) = client.init(data)
  perform(effects)
  browser_fixture.open_socket()
  deliver_messages(initial)
  |> receive_response(SubscriptionUpdate(
    subscription_id.from_string_unsafe("converter-1"),
    quote(1, 2781, Some(rate(2.0))),
  ))
  |> receive_response(SubscriptionUpdate(
    subscription_id.from_string_unsafe("converter-2"),
    quote(1, 2781, Some(rate(2.0))),
  ))
}

fn quote(from, to, rate) -> RateResponse {
  RateResponse(from, to, rate, Kraken, 123)
}

fn rate(value: Float) -> PositiveFloat {
  positive_float.from_float_unsafe(value)
}

fn amount(value: Float) -> NonNegativeFloat {
  non_negative_float.from_float_unsafe(value)
}

fn saved_state() -> ClientState {
  let assert Ok(state) = client_state.decode(browser_fixture.encoded_state())
  state
}

fn assert_subscriptions(messages: List(String)) -> Nil {
  assert subscriptions(messages)
    == [
      #("converter-1", RateRequest(1, 2781)),
      #("converter-2", RateRequest(1027, 2781)),
      #("converter-3", RateRequest(1, 2781)),
    ]
}

fn subscriptions(messages: List(String)) -> List(#(String, RateRequest)) {
  messages
  |> list.flat_map(fn(message) {
    let assert Ok(Subscribe(requests)) =
      json.parse(message, websocket_request.decoder())
    requests
  })
  |> list.sort(fn(a, b) {
    string.compare(
      subscription_id.to_string(a.id),
      subscription_id.to_string(b.id),
    )
  })
  |> list.map(fn(request) {
    #(subscription_id.to_string(request.id), request.rate_request)
  })
}

fn update(model: Model, message: Msg) -> Model {
  let #(model, effects) = client.update(model, message)
  perform(effects)
  model
}

fn receive_response(model: Model, response: WebsocketResponse) -> Model {
  update(
    model,
    FromRates(
      rates.FromWebSocket(OnTextMessage(
        response
        |> websocket_response.encode
        |> json.to_string,
      )),
    ),
  )
}

fn perform(effects: Effect(Msg)) -> Nil {
  effect.perform(
    effects,
    browser_fixture.record_message,
    fn(_, _) { Nil },
    fn(_) { Nil },
    dynamic.nil,
    fn(_, _) { Nil },
    fn(_, _) { Nil },
    fn(_) { Nil },
  )
}

fn deliver_messages(model: Model) -> Model {
  list.fold(browser_fixture.take_messages(), model, update)
}

fn render(model: Model) -> String {
  model
  |> client.view
  |> element.to_string
}

fn has_spinner(model: Model) -> Bool {
  string.contains(render(model), "aria-label=\"Loading rate\"")
}
