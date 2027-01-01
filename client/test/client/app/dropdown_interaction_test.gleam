//// Tests currency dropdown clicks, filtering, keyboard navigation, selection,
//// and deferred focus and scrolling in a running Lustre app.
////
//// `dom_fixture_ffi.mjs` runs each scenario in a Node worker with
//// jsdom, dispatches DOM events, and records focus and scroll calls.
//// `browser_fixture_ffi.mjs` supplies HTTP and WebSocket stubs and records URL
//// writes so the tests can check the effects of selecting a currency.

import client/support/browser_fixture
import client/support/dom_fixture
import gleam/javascript/promise.{type Promise}
import gleam/json
import gleam/list
import gleam/option.{Some}
import shared/client_log_level.{Off}
import shared/converter_state.{ConverterState}
import shared/converter_url
import shared/currency.{Crypto, Fiat}
import shared/page_data.{type PageData, PageData}
import shared/rates/rate_request.{RateRequest}
import shared/subscriptions/subscription_id
import shared/subscriptions/subscription_request.{SubscriptionRequest}
import shared/subscriptions/websocket_request.{Subscribe}

const first_left = "currency-selector-converter-1-left"

const first_right = "currency-selector-converter-1-right"

const second_left = "currency-selector-converter-2-left"

const second_right = "currency-selector-converter-2-right"

pub fn document_clicks_test() -> Promise(Nil) {
  dom_fixture.run("../app/dropdown_interaction_test.mjs", "document_clicks")
}

pub fn document_clicks() -> Promise(Nil) {
  use _ <- promise.await(start())
  assert dom_fixture.visible_selectors() == []
  assert selections() == ["BTC", "USD", "ETH", "BTC"]
  assert browser_fixture.url_write_count() == 1
  assert list.length(browser_fixture.sent_messages()) == 2
  assert converter_url.decode(browser_fixture.encoded_state())
    == Ok(initial_data().converters)
  let before = baseline()

  use _ <- promise.await(click_and_render(button(first_left)))
  assert_open(first_left)
  use _ <- promise.await(input_and_render(first_left, "r"))
  use _ <- promise.await(navigate(first_left, "ArrowDown", "ETH - Ethereum"))
  assert dom_fixture.value(filter(first_left)) == "r"

  use _ <- promise.await(click_and_render(filter(first_left)))
  assert_open(first_left)
  use _ <- promise.await(click_and_render(groups(first_left)))
  assert_open(first_left)
  assert highlighted(first_left) == ["ETH - Ethereum"]

  use _ <- promise.await(click_and_render(button(first_left)))
  assert dom_fixture.visible_selectors() == []

  use _ <- promise.await(click_and_render(button(first_left) <> " svg path"))
  assert_open(first_left)
  assert dom_fixture.value(filter(first_left)) == ""
  assert highlighted(first_left) == []
  assert dom_fixture.texts(groups(first_left)) == []

  use _ <- promise.await(click_and_render(button(first_right)))
  assert_open(first_right)
  use _ <- promise.await(click_and_render(button(second_left)))
  assert_open(second_left)
  use _ <- promise.await(click_and_render(button(second_right)))
  assert_open(second_right)

  use _ <- promise.await(click_and_render("#app h1"))
  assert dom_fixture.visible_selectors() == []
  use _ <- promise.await(click_and_render(button(second_right)))
  assert_open(second_right)
  use _ <- promise.await(click_and_render("#outside"))
  assert dom_fixture.visible_selectors() == []
  use _ <- promise.map(click_and_render("#outside"))
  assert dom_fixture.visible_selectors() == []
  assert selections() == ["BTC", "USD", "ETH", "BTC"]
  assert_unchanged(before)
}

pub fn filtering_and_keyboard_navigation_test() -> Promise(Nil) {
  dom_fixture.run(
    "../app/dropdown_interaction_test.mjs",
    "filtering_and_keyboard_navigation",
  )
}

pub fn filtering_and_keyboard_navigation() -> Promise(Nil) {
  use _ <- promise.await(start())
  let before = baseline()
  use _ <- promise.await(click_and_render(button(first_left)))
  assert dom_fixture.texts(options(first_left))
    == ["ETH - Ethereum", "XRP - XRP", "USD - United States Dollar"]
  assert dom_fixture.texts(groups(first_left)) == []
  use _ <- promise.await(navigate(
    first_left,
    "ArrowUp",
    "USD - United States Dollar",
  ))
  use _ <- promise.await(navigate(first_left, "ArrowDown", "ETH - Ethereum"))

  dom_fixture.clear_targets()
  use _ <- promise.await(key_and_render(first_left, "ArrowLeft"))
  assert highlighted(first_left) == ["ETH - Ethereum"]
  assert dom_fixture.scroll_targets() == []
  assert_open(first_left)

  use _ <- promise.await(input_and_render(first_left, "r"))
  assert highlighted(first_left) == []
  assert dom_fixture.texts(groups(first_left)) == ["Crypto", "Fiat"]
  assert dom_fixture.texts(options(first_left))
    == [
      "ETH - Ethereum", "XRP - XRP", "USD - United States Dollar",
      "CAD - Canadian Dollar",
    ]
  use _ <- promise.await(navigate(first_left, "ArrowDown", "ETH - Ethereum"))
  use _ <- promise.await(navigate(first_left, "ArrowDown", "XRP - XRP"))
  use _ <- promise.await(navigate(
    first_left,
    "ArrowDown",
    "USD - United States Dollar",
  ))
  use _ <- promise.await(navigate(
    first_left,
    "ArrowDown",
    "CAD - Canadian Dollar",
  ))
  use _ <- promise.await(navigate(first_left, "ArrowDown", "ETH - Ethereum"))
  use _ <- promise.await(navigate(
    first_left,
    "ArrowUp",
    "CAD - Canadian Dollar",
  ))
  use _ <- promise.await(navigate(
    first_left,
    "ArrowUp",
    "USD - United States Dollar",
  ))
  use _ <- promise.await(navigate(first_left, "ArrowUp", "XRP - XRP"))

  dom_fixture.clear_targets()
  use _ <- promise.await(key_and_render(first_left, "Escape"))
  assert dom_fixture.visible_selectors() == []
  assert dom_fixture.scroll_targets() == []
  assert dom_fixture.focus_targets() == [#(first_left, False)]
  use _ <- promise.await(click_and_render(button(first_left)))
  use _ <- promise.await(input_and_render(first_left, "ETH"))
  assert highlighted(first_left) == []
  assert dom_fixture.texts(options(first_left)) == ["ETH - Ethereum"]
  use _ <- promise.await(key_and_render(first_left, "Enter"))
  assert_open(first_left)
  assert highlighted(first_left) == []
  assert dom_fixture.scroll_targets() == []
  assert_unchanged(before)
  assert browser_fixture.requests() == []

  use _ <- promise.await(input_and_render(first_left, "not-found"))
  assert dom_fixture.texts(options(first_left)) == []
  let assert [
    #(request, "GET", "https://rates.test/api/currencies?symbol=not-found"),
  ] = browser_fixture.requests()
  browser_fixture.complete_request(request, 200, "application/json", "[]")
  use _ <- promise.await(dom_fixture.flush())
  assert dom_fixture.texts(options(first_left)) == []
  assert dom_fixture.texts(groups(first_left)) == []
  dom_fixture.clear_targets()
  dom_fixture.keydown(filter(first_left), "ArrowDown")
  dom_fixture.keydown(filter(first_left), "ArrowUp")
  dom_fixture.keydown(filter(first_left), "Enter")
  use _ <- promise.await(dom_fixture.flush())
  assert_open(first_left)
  assert highlighted(first_left) == []
  assert dom_fixture.scroll_targets() == []

  use _ <- promise.map(input_and_render(first_left, ""))
  assert dom_fixture.texts(options(first_left))
    == ["ETH - Ethereum", "XRP - XRP", "USD - United States Dollar"]
  assert dom_fixture.texts(groups(first_left)) == []
  assert highlighted(first_left) == []
  assert_unchanged(before)
}

pub fn currency_selection_test() -> Promise(Nil) {
  dom_fixture.run("../app/dropdown_interaction_test.mjs", "currency_selection")
}

pub fn currency_selection() -> Promise(Nil) {
  use _ <- promise.await(start())
  let before = baseline()
  use _ <- promise.await(click_and_render(button(first_left)))
  assert_open(first_left)
  assert dom_fixture.texts(options(first_left))
    == ["ETH - Ethereum", "XRP - XRP", "USD - United States Dollar"]
  assert dom_fixture.texts(groups(first_left)) == []
  assert_unchanged(before)
  use _ <- promise.await(click_and_render(options(first_left)))
  assert_selection(
    before,
    ["ETH", "USD", "ETH", "BTC"],
    [ConverterState(1027, 2781, 10.0), ConverterState(1027, 1, 2.5)],
    "converter-1",
    1027,
    2781,
  )

  let before = baseline()
  use _ <- promise.await(click_and_render(button(second_right)))
  use _ <- promise.await(input_and_render(second_right, "CAD"))
  assert_open(second_right)
  assert dom_fixture.texts(groups(second_right)) == ["Fiat"]
  assert dom_fixture.texts(options(second_right)) == ["CAD - Canadian Dollar"]
  assert_unchanged(before)
  use _ <- promise.await(click_and_render(options(second_right)))
  assert_selection(
    before,
    ["ETH", "USD", "ETH", "CAD"],
    [ConverterState(1027, 2781, 10.0), ConverterState(1027, 2784, 2.5)],
    "converter-2",
    1027,
    2784,
  )

  let before = baseline()
  use _ <- promise.await(click_and_render(button(first_right)))
  use _ <- promise.await(navigate(first_right, "ArrowDown", "BTC - Bitcoin"))
  assert_unchanged(before)
  use _ <- promise.map(key_and_render(first_right, "Enter"))
  assert_selection(
    before,
    ["ETH", "BTC", "ETH", "CAD"],
    [ConverterState(1027, 1, 10.0), ConverterState(1027, 2784, 2.5)],
    "converter-1",
    1027,
    1,
  )
}

pub fn touch_focus_test() -> Promise(Nil) {
  dom_fixture.run("../app/dropdown_interaction_test.mjs", "touch_focus")
}

pub fn touch_focus() -> Promise(Nil) {
  use _ <- promise.await(start())
  dom_fixture.enable_touch()
  dom_fixture.clear_targets()
  // The keyboard needs focus during the tap, before the first render.
  dom_fixture.click(button(first_left) <> " svg path")
  assert_open(first_left)
  use _ <- promise.await(dom_fixture.flush())
  assert_open(first_left)
  assert dom_fixture.focus_targets() == [#(first_left, True)]

  use _ <- promise.await(click_and_render(button(first_left)))
  dom_fixture.click(button(first_left))
  assert_open(first_left)
  dom_fixture.click(button(first_right))
  assert dom_fixture.active_selector() == first_right
  use _ <- promise.await(dom_fixture.flush())
  assert_open(first_right)

  use _ <- promise.await(click_and_render(button(first_right)))
  dom_fixture.click(button(first_left))
  dom_fixture.click("#outside")
  use _ <- promise.map(dom_fixture.flush())
  assert dom_fixture.visible_selectors() == []
}

pub fn batched_focus_and_scroll_test() -> Promise(Nil) {
  dom_fixture.run(
    "../app/dropdown_interaction_test.mjs",
    "batched_focus_and_scroll",
  )
}

pub fn batched_focus_and_scroll() -> Promise(Nil) {
  use _ <- promise.await(start())
  let before = baseline()
  dom_fixture.clear_targets()
  dom_fixture.click(button(first_left))
  dom_fixture.click(button(first_right))
  dom_fixture.click(button(second_left))
  use _ <- promise.await(dom_fixture.flush())
  assert_open(second_left)
  assert dom_fixture.focus_targets() == [#(second_left, True)]

  dom_fixture.clear_targets()
  dom_fixture.click(button(second_left))
  dom_fixture.click(button(first_right))
  dom_fixture.click(button(first_right))
  use _ <- promise.await(dom_fixture.flush())
  assert dom_fixture.visible_selectors() == []
  assert dom_fixture.focus_targets() == []

  use _ <- promise.await(click_and_render(button(first_left)))
  dom_fixture.clear_targets()
  dom_fixture.keydown(filter(first_left), "ArrowDown")
  dom_fixture.keydown(filter(first_left), "ArrowDown")
  dom_fixture.keydown(filter(first_left), "ArrowDown")
  use _ <- promise.await(dom_fixture.flush())
  assert highlighted(first_left) == ["USD - United States Dollar"]
  assert list.unique(dom_fixture.scroll_targets())
    == [#(first_left, "USD - United States Dollar", True)]

  // A queued scroll must not target an option whose focus is cleared by
  // a later input event, even if its dropdown remains visible.
  dom_fixture.clear_targets()
  dom_fixture.keydown(filter(first_left), "ArrowUp")
  dom_fixture.input(filter(first_left), "ETH")
  use _ <- promise.await(dom_fixture.flush())
  assert_open(first_left)
  assert highlighted(first_left) == []
  assert dom_fixture.scroll_targets() == []

  dom_fixture.clear_targets()
  dom_fixture.keydown(filter(first_left), "ArrowDown")
  dom_fixture.click("#outside")
  use _ <- promise.await(dom_fixture.flush())
  assert dom_fixture.visible_selectors() == []
  assert dom_fixture.scroll_targets() == []
  assert_unchanged(before)

  // Removing a converter in the same frame as its queued focus and scroll
  // leaves neither of those deferred effects a target.
  dom_fixture.clear_targets()
  dom_fixture.click(button(first_left))
  dom_fixture.keydown(filter(first_left), "ArrowDown")
  dom_fixture.click(".remove-pair")
  use _ <- promise.map(dom_fixture.flush())
  assert dom_fixture.visible_selectors() == []
  assert selections() == ["ETH", "BTC"]
  assert dom_fixture.focus_targets() == [#(second_left, False)]
  assert dom_fixture.scroll_targets() == []
}

fn start() -> Promise(Nil) {
  dom_fixture.connect(initial_data())
}

fn initial_data() -> PageData {
  PageData(
    currencies: [
      Crypto(1, "Bitcoin", "BTC", Some(1)),
      Crypto(1027, "Ethereum", "ETH", Some(2)),
      Crypto(52, "XRP", "XRP", Some(3)),
      Fiat(2781, "United States Dollar", "USD", "$"),
      Fiat(2784, "Canadian Dollar", "CAD", "$"),
    ],
    converters: [
      ConverterState(1, 2781, 10.0),
      ConverterState(1027, 1, 2.5),
    ],
    client_log_level: Off,
  )
}

type Baseline {
  Baseline(writes: Int, sent: List(String), state: String)
}

fn baseline() -> Baseline {
  Baseline(
    browser_fixture.url_write_count(),
    browser_fixture.sent_messages(),
    browser_fixture.encoded_state(),
  )
}

fn assert_unchanged(before: Baseline) -> Nil {
  assert baseline() == before
}

fn assert_selection(
  before: Baseline,
  symbols: List(String),
  states: List(converter_state.ConverterState),
  converter_id: String,
  from: Int,
  to: Int,
) -> Nil {
  assert dom_fixture.visible_selectors() == []
  assert selections() == symbols
  assert browser_fixture.url_write_count() == before.writes + 1
  assert converter_url.decode(browser_fixture.encoded_state()) == Ok(states)
  let sent = browser_fixture.sent_messages()
  assert list.take(sent, list.length(before.sent)) == before.sent
  let assert [request] = list.drop(sent, list.length(before.sent))
  assert json.parse(request, websocket_request.decoder())
    == Ok(
      Subscribe([
        SubscriptionRequest(
          subscription_id.from_string_unsafe(converter_id),
          RateRequest(from, to),
        ),
      ]),
    )
}

fn selections() -> List(String) {
  dom_fixture.texts("[id^='currency-selector-'] > button")
}

fn button(id: String) -> String {
  "#" <> id <> " > button"
}

fn filter(id: String) -> String {
  "#" <> id <> " .dd-dropdown input"
}

fn options(id: String) -> String {
  "#" <> id <> " .dd-option"
}

fn groups(id: String) -> String {
  "#" <> id <> " .dd-dropdown > div:has(> .options-container) > div:first-child"
}

fn highlighted(id: String) -> List(String) {
  dom_fixture.texts("#" <> id <> " .dd-option-focused")
}

fn assert_open(id: String) -> Nil {
  assert dom_fixture.visible_selectors() == [id]
  assert dom_fixture.active_selector() == id
}

fn click_and_render(selector: String) -> Promise(Nil) {
  dom_fixture.click(selector)
  dom_fixture.flush()
}

fn input_and_render(id: String, value: String) -> Promise(Nil) {
  dom_fixture.input(filter(id), value)
  dom_fixture.flush()
}

fn key_and_render(id: String, key: String) -> Promise(Nil) {
  dom_fixture.keydown(filter(id), key)
  dom_fixture.flush()
}

fn navigate(id: String, key: String, expected: String) -> Promise(Nil) {
  dom_fixture.clear_targets()
  use _ <- promise.map(key_and_render(id, key))
  assert highlighted(id) == [expected]
  assert dom_fixture.scroll_targets() == [#(id, expected, True)]
  assert_open(id)
}

pub fn viewport_resize_test() -> Promise(Nil) {
  dom_fixture.run("../app/dropdown_interaction_test.mjs", "viewport_resize")
}

pub fn viewport_resize() -> Promise(Nil) {
  use _ <- promise.await(start())
  let trigger = "#" <> first_left
  let menu = trigger <> " .dd-dropdown"
  dom_fixture.set_rect(trigger, 300, 340)
  dom_fixture.resize_viewport(0, 800)
  use _ <- promise.await(click_and_render(button(first_left)))
  assert !dom_fixture.matches(menu, "[data-above]")
  assert dom_fixture.style(menu, "max-height") == "320px"
  assert dom_fixture.resize_listeners() == 1

  // A keyboard shrinks the viewport and shifts its top below the page origin.
  dom_fixture.resize_viewport(100, 300)
  assert dom_fixture.matches(menu, "[data-above]")
  assert dom_fixture.style(menu, "max-height") == "192px"
  dom_fixture.blur(filter(first_left))
  assert dom_fixture.resize_listeners() == 0
  dom_fixture.resize_viewport(0, 800)
  assert dom_fixture.matches(menu, "[data-above]")
  assert dom_fixture.style(menu, "max-height") == "192px"

  use _ <- promise.await(click_and_render(button(first_left)))
  dom_fixture.set_scroll_top(menu, 90)
  assert dom_fixture.scroll_top(menu) == 90
  use _ <- promise.await(click_and_render(button(first_left)))
  assert_open(first_left)
  assert dom_fixture.scroll_top(menu) == 0
  assert !dom_fixture.matches(menu, "[data-above]")
  assert dom_fixture.style(menu, "max-height") == "320px"
  assert dom_fixture.resize_listeners() == 1
  promise.resolve(Nil)
}
