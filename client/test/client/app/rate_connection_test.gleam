//// Tests how the rate connection retries, updates subscriptions as rows change,
//// and recovers without losing entered amounts.
////
//// `browser_fixture_ffi.mjs`, through `browser_fixture`, stubs WebSocket and
//// browser history, records subscriptions, and controls retry time and jitter.

import client.{
  type Model, FromRates, UserClickedAddConverter, UserClickedDeleteConverter,
}
import client/browser/websocket.{OnClose, SocketInitFailed}
import client/converter.{Current, Failed}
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
import gleam/option.{Some}
import gleam/string
import shared/converter_state.{ConverterState}
import shared/converter_url.{ClientState}
import shared/currency.{Crypto}
import shared/page_data.{PageData}
import shared/rates/rate_request.{type RateRequest, RateRequest}
import shared/subscriptions/subscription_id
import shared/subscriptions/subscription_request.{SubscriptionRequest}
import shared/subscriptions/websocket_request.{Subscribe, Unsubscribe}
import shared/subscriptions/websocket_response.{
  RateUnavailable, SubscriptionFailed, SubscriptionUpdate,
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
  let reconnecting = app_fixture.update(disconnected, retry)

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

pub fn websocket_subscribes_all_rows_and_keeps_received_rates_on_reconnect_test() {
  use <- browser_fixture.with_browser
  let data = app_fixture.page_data()
  let #(initial, effects) = client.init(data)
  app_fixture.perform(effects)
  browser_fixture.open_socket()
  let connected = app_fixture.deliver_messages(initial)
  assert connected.converters == initial.converters
  assert_subscriptions(browser_fixture.sent_messages())
  let loaded =
    app_fixture.receive_response(
      connected,
      SubscriptionUpdate(
        subscription_id.from_string_unsafe("converter-1"),
        app_fixture.quote(1, 2781, Some(rate_fixture.rate(2.0))),
      ),
    )
  let assert [target, ..] = loaded.converters
  assert converter.get_rate_status(target) == Current

  let disconnected =
    app_fixture.update(loaded, FromRates(rates.FromWebSocket(OnClose(1001))))
  assert disconnected.converters == loaded.converters
  let reconnecting =
    app_fixture.update(disconnected, FromRates(rates.ReconnectDue))
  browser_fixture.open_socket()
  let reconnected = app_fixture.deliver_messages(reconnecting)
  assert reconnected.converters == loaded.converters
  assert_subscriptions(list.drop(browser_fixture.sent_messages(), 3))
  assert app_fixture.saved_state() == ClientState(data.converters)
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

  assert string.contains(app_fixture.render(initial), ">Connecting<")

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
  let connected = app_fixture.deliver_messages(after_failures)
  assert rates.get_status(connected.rate_connection) == rates.Connected
  assert string.contains(app_fixture.render(connected), ">Connected<")
  let disconnected = close_and_deliver(connected)
  assert string.contains(app_fixture.render(disconnected), ">Connecting<")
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

pub fn websocket_subscribes_to_current_converters_after_disconnected_changes_test() {
  use <- browser_fixture.with_browser
  let #(initial, effects) = client.init(app_fixture.page_data())
  app_fixture.perform(effects)
  browser_fixture.open_socket()
  let connected = app_fixture.deliver_messages(initial)
  let initial_messages = browser_fixture.sent_messages()
  assert_subscriptions(initial_messages)

  browser_fixture.close_socket(1001)
  let disconnected = app_fixture.deliver_messages(connected)
  let updated =
    disconnected
    |> app_fixture.update(UserClickedDeleteConverter("converter-2"))
    |> app_fixture.update(UserClickedAddConverter)
    |> app_fixture.update(client.ConverterMessage(
      "converter-1",
      converter.UserClickedCurrencySelector(Left),
    ))
    |> app_fixture.update(client.ConverterMessage(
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
  assert app_fixture.saved_state() == expected_state

  browser_fixture.advance_time(1250)
  let reconnecting = app_fixture.deliver_messages(updated)
  assert rates.get_status(reconnecting.rate_connection) == rates.Reconnecting(1)
  assert browser_fixture.sent_messages() == initial_messages

  browser_fixture.open_socket()
  let reconnected = app_fixture.deliver_messages(reconnecting)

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
  assert app_fixture.saved_state() == expected_state
}

pub fn connected_currency_changes_subscribe_only_the_changed_converter_test() {
  list.each([Left, Right], fn(side) {
    use <- browser_fixture.with_browser
    let connected = app_fixture.two_current_converters()
    let assert [unchanged, _] = connected.converters
    let before = browser_fixture.sent_messages()
    let ethereum = Crypto(1027, "Ethereum", "ETH", Some(2))

    let changed =
      connected
      |> app_fixture.update(client.ConverterMessage(
        "converter-2",
        converter.UserClickedCurrencySelector(side),
      ))
      |> app_fixture.update(client.ConverterMessage(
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
  let connected = app_fixture.two_current_converters()
  let assert [unchanged, _] = connected.converters
  let before = browser_fixture.sent_messages()

  let deleted =
    app_fixture.update(connected, UserClickedDeleteConverter("converter-2"))

  assert deleted.converters == [unchanged]
  let assert [message] =
    list.drop(browser_fixture.sent_messages(), list.length(before))
  assert json.parse(message, websocket_request.decoder())
    == Ok(Unsubscribe(subscription_id.from_string_unsafe("converter-2")))
}

pub fn connection_failure_before_first_quote_recovers_without_losing_state_test() {
  use <- browser_fixture.with_browser
  let data = app_fixture.page_data()
  let #(initial, effects) = client.init(data)
  app_fixture.perform(effects)

  let disconnected =
    app_fixture.update(initial, FromRates(rates.FromWebSocket(OnClose(1001))))
  assert disconnected.converters == initial.converters
  assert app_fixture.saved_state() == ClientState(data.converters)
  assert browser_fixture.sent_messages() == []

  // Include the first retry's maximum positive jitter.
  browser_fixture.advance_time(1250)
  let reconnecting = app_fixture.deliver_messages(disconnected)
  assert rates.get_status(reconnecting.rate_connection) == rates.Reconnecting(1)
  assert app_fixture.has_spinner(reconnecting)
  assert url_state.from_converters(reconnecting.converters)
    == ClientState(data.converters)

  browser_fixture.open_socket()
  let connected = app_fixture.deliver_messages(reconnecting)
  assert_subscriptions(browser_fixture.sent_messages())
  let loaded =
    app_fixture.receive_response(
      connected,
      SubscriptionUpdate(
        subscription_id.from_string_unsafe("converter-1"),
        app_fixture.quote(1, 2781, Some(rate_fixture.rate(2.0))),
      ),
    )
  let assert [target, ..] = loaded.converters
  assert converter.get_rate_status(target) == Current
  assert converter.get_parsed_amount(target, Right)
    == Some(amount_fixture.amount(0.00000002))
  assert app_fixture.saved_state() == ClientState(data.converters)
}

pub fn websocket_failure_then_success_preserves_saved_amounts_test() {
  use <- browser_fixture.with_browser
  let data = app_fixture.page_data()
  let #(initial, effects) = client.init(data)
  app_fixture.perform(effects)
  browser_fixture.open_socket()
  let connected = app_fixture.deliver_messages(initial)
  let id = subscription_id.from_string_unsafe("converter-1")
  let failed =
    app_fixture.receive_response(
      connected,
      SubscriptionFailed(id, RateRequest(1, 2781), RateUnavailable),
    )
  let assert [target, ..] = failed.converters
  assert converter.get_rate_status(target) == Failed(RateUnavailable)
  assert converter.get_parsed_amount(target, Left)
    == Some(amount_fixture.amount(0.00000001))
  assert amount_input.get_display_text(
      converter.get_converter_input(target, Right).amount_input,
    )
    == ""
  assert string.contains(
    app_fixture.render(failed),
    "Rate unavailable. Retrying automatically.",
  )
  assert app_fixture.saved_state() == ClientState(data.converters)

  let recovered =
    app_fixture.receive_response(
      failed,
      SubscriptionUpdate(
        id,
        app_fixture.quote(1, 2781, Some(rate_fixture.rate(2.0))),
      ),
    )
  let assert [target, ..] = recovered.converters
  assert converter.get_rate_status(target) == Current
  assert converter.get_parsed_amount(target, Right)
    == Some(amount_fixture.amount(0.00000002))
  assert !string.contains(app_fixture.render(recovered), "Rate unavailable")
  assert url_state.from_converters(recovered.converters)
    == ClientState(data.converters)
  assert app_fixture.saved_state() == ClientState(data.converters)
}

fn start_empty_client() -> Model {
  let #(model, effects) =
    client.init(PageData(..app_fixture.page_data(), converters: []))
  app_fixture.perform(effects)
  assert list.length(browser_fixture.socket_urls()) == 1
  model
}

fn close_and_deliver(model: Model) -> Model {
  browser_fixture.close_socket(1001)
  let disconnected = app_fixture.deliver_messages(model)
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
  let retried = list.fold(messages, model, app_fixture.update)
  assert rates.get_status(retried.rate_connection)
    == rates.Reconnecting(attempt)
  assert string.contains(
    app_fixture.render(retried),
    ">Reconnecting (" <> int.to_string(attempt) <> ")<",
  )
  assert list.length(browser_fixture.socket_urls()) == socket_count + 1
  assert browser_fixture.pending_timer_count() == 0
  retried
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
