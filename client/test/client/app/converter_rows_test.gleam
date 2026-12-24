//// Tests converter row controls, adding and deleting rows, and allocation of
//// converter IDs across startup and row changes.
////
//// `browser_fixture_ffi.mjs`, through `browser_fixture`, stubs WebSocket and
//// browser history so tests can initialize the app and observe saved rows.

import client.{
  type Model, type Msg, UserClickedAddConverter, UserClickedDeleteConverter,
}
import client/converter.{Waiting}
import client/converter/side.{Left, Right}
import client/support/amount_fixture
import client/support/app_fixture
import client/support/browser_fixture
import gleam/json
import gleam/list
import gleam/option.{Some}
import lustre/dev/query
import lustre/dev/simulate
import lustre/effect
import lustre/element
import shared/converter_state.{ConverterState}
import shared/converter_url.{ClientState}
import shared/page_data.{PageData}
import shared/rates/rate_request.{RateRequest}
import shared/subscriptions/subscription_id
import shared/subscriptions/websocket_request.{Subscribe}

pub fn startup_single_row_controls_and_add_click_test() {
  use <- browser_fixture.with_browser
  let data =
    PageData(..app_fixture.page_data(), converters: [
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
    PageData(..app_fixture.page_data(), converters: [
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

pub fn converter_ids_keep_increasing_after_skipped_initial_rows_and_deletions_test() {
  use <- browser_fixture.with_browser
  let data =
    PageData(..app_fixture.page_data(), converters: [
      ConverterState(1, 2781, 10.0),
      ConverterState(9999, 2781, 20.0),
      ConverterState(1027, 2781, 30.0),
      ConverterState(1, 9999, 40.0),
    ])
  let #(initial, effects) = client.init(data)
  app_fixture.perform(effects)
  browser_fixture.open_socket()
  let connected = app_fixture.deliver_messages(initial)
  assert list.map(connected.converters, converter.get_id)
    == ["converter-1", "converter-3"]
  assert connected.next_converter_id == 5

  let added = app_fixture.update(connected, UserClickedAddConverter)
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
          |> app_fixture.update(
            UserClickedDeleteConverter(converter.get_id(last)),
          )
          |> app_fixture.update(UserClickedAddConverter)
        assert list.map(replaced.converters, converter.get_id)
          == ["converter-1", "converter-3", id]
        replaced
      },
    )
  assert final.next_converter_id == 9
}

pub fn waiting_converters_still_allow_adding_a_converter_test() {
  use <- browser_fixture.with_browser
  let data = app_fixture.page_data()
  let #(initial, effects) = client.init(data)
  app_fixture.perform(effects)
  browser_fixture.open_socket()
  let connected = app_fixture.deliver_messages(initial)

  // Keep the existing rows and append a converter with the default state.
  let updated = app_fixture.update(connected, UserClickedAddConverter)
  let assert [first, second, third, new_converter] = updated.converters
  assert [first, second, third] == connected.converters
  assert converter.get_id(new_converter) == "converter-4"
  assert converter.get_selected_currency_id(new_converter, Left) == 1
  assert converter.get_selected_currency_id(new_converter, Right) == 2781
  assert converter.get_parsed_amount(new_converter, Left)
    == Some(amount_fixture.amount(1.0))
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
  assert app_fixture.saved_state() == ClientState(expected_converters)
}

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
