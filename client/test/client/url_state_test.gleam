//// Tests how converter rows become URL state, when saving must wait for a
//// calculated amount, and which parts of the URL and history are preserved.
////
//// `browser_fixture` uses `browser_fixture_ffi.mjs` to stub the current URL
//// and `history.replaceState` so tests can inspect the result and count writes.

import client/converter.{type Converter}
import client/converter/side.{type Side, Left, Right}
import client/support/browser_fixture
import client/support/rate_fixture
import client/ui/auto_resize_input.{InputEvent}
import client/url_state
import gleam/list
import gleam/option.{None, Some}
import gleam/uri
import shared/converter_state.{ConverterState}
import shared/converter_url.{type ClientState, ClientState}
import shared/currency.{Crypto, Fiat}

pub fn from_converters_preserves_order_and_amounts_test() {
  let converters = [
    new_converter("first", #(1, 2), "100"),
    new_converter("second", #(2, 3), "2.5"),
    new_converter("third", #(3, 1), "500"),
  ]

  assert url_state.from_converters(converters)
    == ClientState([
      ConverterState(1, 2, 100.0),
      ConverterState(2, 3, 2.5),
      ConverterState(3, 1, 500.0),
    ])
  assert url_state.from_converters([]) == ClientState([])
}

pub fn from_converters_uses_default_amount_when_unparseable_test() {
  let target =
    new_converter("first", #(1, 2), "100")
    |> converter.with_amount(Left, "not a number")

  assert url_state.from_converters([target])
    == ClientState([ConverterState(1, 2, 1.0)])
}

pub fn shareable_snapshot_resolves_pending_edits_in_row_order_test() {
  let first =
    new_converter("first", #(1, 2), "10")
    |> pending_edit(Left, "10", "35")
  let second =
    new_converter("second", #(2, 3), "20")
    |> converter.with_rate(Some(rate_fixture.rate(4.0)))
    |> pending_edit(Right, "80", "100")

  let assert Some(snapshot) = url_state.shareable_snapshot([first, second])
  assert url_state.from_converters(snapshot)
    == ClientState([ConverterState(1, 2, 35.0), ConverterState(2, 3, 25.0)])
  assert url_state.from_converters([first, second])
    == ClientState([ConverterState(1, 2, 10.0), ConverterState(2, 3, 20.0)])
}

pub fn shareable_snapshot_rejects_pending_right_edit_without_a_rate_test() {
  let ready = new_converter("first", #(1, 2), "10")
  let pending =
    new_converter("second", #(2, 3), "20")
    |> pending_edit(Right, "", "100")

  assert url_state.can_save([ready, pending])
  assert url_state.shareable_snapshot([ready, pending]) == None
}

/// Leaves an amount draft pending before its scheduled commit.
fn pending_edit(
  target: Converter,
  side: Side,
  initial: String,
  draft: String,
) -> Converter {
  let #(focused, _) =
    converter.update(
      target,
      converter.UserFocusedAmount(side, InputEvent(initial, 0, 0)),
    )
  let #(pending, _) =
    converter.update(
      focused,
      converter.UserEnteredAmount(side, InputEvent(draft, 0, 0)),
    )
  pending
}

pub fn save_waits_for_all_calculated_left_amounts_test() {
  use <- browser_fixture.with_browser
  let ready = new_converter("first", #(1, 2), "10")
  let pending =
    new_converter("second", #(2, 3), "25")
    |> converter.with_amount(Right, "100")

  url_state.save([ready])
  let previous_state = browser_fixture.encoded_state()
  assert previous_state == "v1:1-2-10"
  assert browser_fixture.url_write_count() == 1

  url_state.save([ready, pending])
  assert browser_fixture.encoded_state() == previous_state
  assert browser_fixture.url_write_count() == 1

  let resolved = converter.with_rate(pending, Some(rate_fixture.rate(4.0)))
  url_state.save([ready, resolved])
  assert browser_fixture.encoded_state() == "v1:1-2-10;2-3-25"
  assert browser_fixture.url_write_count() == 2
  assert browser_fixture.history_state() == "{\"page\":\"rates\"}"
}

pub fn save_handles_unparseable_left_amount_and_empty_list_test() {
  use <- browser_fixture.with_browser
  let target = new_converter("first", #(1, 2), "invalid")

  url_state.save([target])
  assert browser_fixture.encoded_state() == "v1:1-2"
  assert browser_fixture.url_write_count() == 1

  url_state.save([])
  assert browser_fixture.encoded_state() == "v1:"
  assert browser_fixture.url_write_count() == 2
}

pub fn save_preserves_url_components_and_history_test() {
  list.each(
    [
      "https://rates.test:8443/converter?tag=one&tag=two%20words&escaped%26key=a%2Bb%26c#results%20section",
      "https://rates.test:8443/converter?tag=one&state=old&tag=two%20words&state=stale&escaped%26key=a%2Bb%26c#results%20section",
    ],
    fn(initial_url) {
      use <- browser_fixture.with_browser
      browser_fixture.set_page_url(initial_url)

      url_state.save([new_converter("first", #(1, 2), "10")])
      assert_saved_url(ClientState([ConverterState(1, 2, 10.0)]), 1)

      url_state.save([new_converter("first", #(2, 3), "25")])
      assert_saved_url(ClientState([ConverterState(2, 3, 25.0)]), 2)
    },
  )
}

fn assert_saved_url(expected: ClientState, writes: Int) -> Nil {
  let assert Ok(parsed) = uri.parse(browser_fixture.page_url())
  assert parsed.scheme == Some("https")
  assert parsed.host == Some("rates.test")
  assert parsed.port == Some(8443)
  assert parsed.path == "/converter"
  assert parsed.fragment == Some("results%20section")
  let assert Some(query) = parsed.query
  let assert Ok(params) = uri.parse_query(query)
  let state_params = list.filter(params, fn(param) { param.0 == "state" })
  let assert [#(_, encoded)] = state_params
  assert converter_url.decode(encoded) == Ok(expected)
  assert list.filter(params, fn(param) { param.0 != "state" })
    == [#("tag", "one"), #("tag", "two words"), #("escaped&key", "a+b&c")]
  assert browser_fixture.url_write_count() == writes
  assert browser_fixture.history_state() == "{\"page\":\"rates\"}"
}

fn new_converter(id: String, pair: #(Int, Int), amount: String) -> Converter {
  let assert Ok(target) =
    converter.new(
      id,
      [
        Fiat(1, "United States Dollar", "USD", "$"),
        Crypto(2, "Bitcoin", "BTC", Some(1)),
        Crypto(3, "Ethereum", "ETH", Some(2)),
      ],
      pair,
      amount,
    )
  target
}
