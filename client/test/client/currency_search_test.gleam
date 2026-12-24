//// Tests how currency search results merge into the shared catalog and update
//// selectors, including late responses after a converter has been deleted.
////
//// `browser_fixture_ffi.mjs`, through `browser_fixture`, lets tests complete
//// HTTP requests in a chosen order and observe URL writes and WebSocket sends.
//// `logger_test_ffi.mjs` captures console output for warning assertions.

import client.{type Model, type Msg}
import client/browser/websocket.{OnOpen}
import client/browser_fixture
import client/converter
import client/converter/currency_selector as selector
import client/converter/side.{type Side, Left, Right}
import client/currency/collection
import client/logger
import client/network/rates
import client/ui/button_dropdown.{ArrowDown}
import gleam/dynamic
import gleam/int
import gleam/javascript/promise.{type Promise}
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import lustre/effect.{type Effect}
import rsvp
import shared/client_log_level.{Off, Warning}
import shared/client_state.{ConverterState}
import shared/currency.{type Currency, Crypto, Fiat}
import shared/numbers/positive_float
import shared/page_data.{PageData}

const first_converter_id = "converter-1"

const second_converter_id = "converter-2"

const bitcoin = Crypto(1, "Bitcoin", "BTC", Some(1))

const ethereum = Crypto(2, "Ethereum", "ETH", Some(2))

const usd = Fiat(2781, "Dollar", "USD", "$")

pub fn merge_rebuilds_all_selectors_and_preserves_state_test() {
  use <- browser_fixture.with_browser

  // Give the selectors different filters and focused options so the response
  // changes some option lists while leaving others intact.
  let original =
    connected_model()
    |> update_converter(
      first_converter_id,
      converter.UserClickedCurrencySelector(Left),
    )
    |> filter_and_focus(first_converter_id, Left, "ET")
    |> filter_and_focus(first_converter_id, Right, "Ethereum")
    |> update_converter(
      second_converter_id,
      converter.UserClickedCurrencySelector(Left),
    )
    |> filter_and_focus(second_converter_id, Left, "USD")

  let assert [first_before, second_before] = original.converters
  assert selector.get_focused_index(get_selector(first_before, Left)) == Some(0)
  assert selector.get_focused_index(get_selector(second_before, Left))
    == Some(0)

  // Both converters already have a working rate and subscription.
  list.each(original.converters, fn(row) {
    assert converter.get_rate(row)
      == Some(positive_float.from_float_unsafe(2.0))
    assert converter.get_parsed_amount(row, Right) != None
  })
  let writes_before_merge = browser_fixture.url_write_count()
  let subscriptions_before_merge = browser_fixture.sent_messages()
  assert list.length(subscriptions_before_merge) == 2

  let ether_classic = Crypto(7, "Ether classic", "ETC", Some(3))
  let updated_bitcoin = Crypto(1, "New bitcoin", "BTC", Some(9))

  // Include both an existing ID with changed metadata and a duplicate new ID.
  let merged =
    update(
      original,
      client.ApiReturnedMatchedCurrencies(
        Ok([ether_classic, updated_bitcoin, ether_classic]),
      ),
    )

  assert_same_currencies(merged.currencies, [
    updated_bitcoin, ethereum, usd, ether_classic,
  ])

  let assert [first_after, second_after] = merged.converters

  // ETC matches the first left filter, so the selector gains an option and
  // clears keyboard focus.
  let first_left = get_selector(first_after, Left)
  assert selector.get_currency_filter(first_left) == "ET"
  assert selector.is_dropdown_visible(first_left)
  assert selector.get_focused_index(first_left) == None
  assert_same_currencies(options(first_left), [ethereum, ether_classic])

  // The other filtered selectors still match the same currencies and retain focus.
  let first_right = get_selector(first_after, Right)
  assert selector.get_currency_filter(first_right) == "Ethereum"
  assert selector.get_focused_index(first_right) == Some(0)
  assert options(first_right) == [ethereum]

  let second_left = get_selector(second_after, Left)
  assert selector.get_currency_filter(second_left) == "USD"
  assert selector.is_dropdown_visible(second_left)
  assert selector.get_focused_index(second_left) == Some(0)
  assert options(second_left) == [usd]

  // The second converter's unfiltered right selector also gains ETC.
  assert list.contains(
    options(get_selector(second_after, Right)),
    ether_classic,
  )

  // Catalog updates preserve conversion state and existing selections, including
  // their original metadata. Options exclude the selected ID on each side.
  list.each(
    [#(first_before, first_after), #(second_before, second_after)],
    fn(pair) {
      let #(before, after) = pair
      assert_same_currencies(
        converter.get_master_currency_list(after),
        merged.currencies,
      )
      assert converter.get_rate(after) == converter.get_rate(before)

      list.each([Left, Right], fn(side) {
        let before_selector = get_selector(before, side)
        let after_selector = get_selector(after, side)
        assert converter.get_parsed_amount(after, side)
          == converter.get_parsed_amount(before, side)
        assert selector.get_selected_currency(after_selector)
          == selector.get_selected_currency(before_selector)
        assert selector.is_dropdown_visible(after_selector)
          == selector.is_dropdown_visible(before_selector)
        assert selector.get_currency_filter(after_selector)
          == selector.get_currency_filter(before_selector)

        let selected_id = converter.get_selected_currency_id(after, side)
        assert !list.any(options(after_selector), fn(currency) {
          currency.id == selected_id
        })
      })
    },
  )

  // Search completion must not change the URL or send another rate request.
  assert browser_fixture.url_write_count() == writes_before_merge
  assert browser_fixture.sent_messages() == subscriptions_before_merge

  // Converters created after discovery also inherit the updated catalog.
  let added = update(merged, client.UserClickedAddConverter)
  let assert [_, _, new_converter] = added.converters
  assert_same_currencies(
    converter.get_master_currency_list(new_converter),
    merged.currencies,
  )
}

pub fn later_response_wins_catalog_conflicts_test() {
  use <- browser_fixture.with_browser

  let earlier = Crypto(9, "Older", "DOG", Some(5))
  let later = Crypto(9, "Newer", "DOG", Some(4))
  let merged =
    model()
    |> update(client.ApiReturnedMatchedCurrencies(Ok([earlier])))
    |> update(client.ApiReturnedMatchedCurrencies(Ok([later])))

  // The metadata from the last received response wins for this currency ID.
  assert_same_currencies(merged.currencies, [bitcoin, ethereum, usd, later])
}

pub fn empty_and_error_responses_preserve_state_test() {
  use <- browser_fixture.with_browser

  let original = model()

  // An empty response can reorder the catalog internally, but must not change
  // its contents or the existing converters' observable state.
  let empty = update(original, client.ApiReturnedMatchedCurrencies(Ok([])))
  assert_same_currencies(empty.currencies, original.currencies)

  let assert [first_before, second_before] = original.converters
  let assert [first_after, second_after] = empty.converters
  list.each(
    [#(first_before, first_after), #(second_before, second_after)],
    fn(pair) {
      let #(before, after) = pair
      assert converter.get_id(after) == converter.get_id(before)
      assert converter.get_rate(after) == converter.get_rate(before)
      assert_same_currencies(
        converter.get_master_currency_list(after),
        converter.get_master_currency_list(before),
      )
      list.each([Left, Right], fn(side) {
        assert converter.get_parsed_amount(after, side)
          == converter.get_parsed_amount(before, side)
        assert get_selector(after, side) == get_selector(before, side)
      })
    },
  )

  // A failed response logs a warning and leaves the entire model intact.
  let warning =
    capture(
      fn() {
        logger.set_level(Warning)
        let failed =
          update(
            original,
            client.ApiReturnedMatchedCurrencies(Error(rsvp.NetworkError)),
          )
        assert failed == original
      },
      fn() { logger.set_level(Off) },
    )
  assert string.contains(warning, "warn:error fetching currencies")
  assert browser_fixture.url_write_count() == 0
  assert browser_fixture.sent_messages() == []
}

pub fn search_responses_arrive_in_reverse_and_survive_deletion_test() -> Promise(
  Nil,
) {
  use <- browser_fixture.with_browser_async

  let cat = Crypto(8, "Cat", "CAT", None)
  let dog = Crypto(9, "Dog", "DOG", None)

  // A local match avoids HTTP entirely.
  let local =
    connected_model()
    |> update_converter(
      first_converter_id,
      converter.UserFilteredCurrencies(Left, "ETH"),
    )
  assert browser_fixture.requests() == []

  // Start two independent remote searches and capture their response promises.
  let #(searching, dog_response) =
    start_search(local, first_converter_id, "DOG")
  let #(searching, cat_response) =
    start_search(searching, second_converter_id, "CAT")
  let assert [#(dog_request_id, _, _), #(cat_request_id, _, _)] =
    browser_fixture.requests()

  // While both requests are pending, change the first row's filter and move its
  // focus to ETH. Delete the second row, which initiated the CAT search.
  let current =
    searching
    |> filter_and_focus(first_converter_id, Left, "ETH")
    |> update(client.UserClickedDeleteConverter(second_converter_id))

  let writes_before_responses = browser_fixture.url_write_count()
  let sent_before_responses = browser_fixture.sent_messages()

  // Deliver CAT first even though DOG was requested first. Each promise
  // resolves when the corresponding real RSVP effect dispatches its message.
  complete_search(cat_request_id, cat)
  use cat_message <- promise.await(cat_response)
  let current = update(current, cat_message)

  complete_search(dog_request_id, dog)
  use dog_message <- promise.map(dog_response)
  let current = update(current, dog_message)

  // Both late results enrich the shared catalog. Neither restores the deleted
  // converter nor changes the surviving converter's current filter or focus.
  let assert [remaining] = current.converters
  let remaining_selector = get_selector(remaining, Left)
  assert converter.get_id(remaining) == first_converter_id
  assert selector.get_currency_filter(remaining_selector) == "ETH"
  assert selector.get_focused_index(remaining_selector) == Some(0)
  assert list.contains(current.currencies, cat)
  assert list.contains(current.currencies, dog)
  assert browser_fixture.url_write_count() == writes_before_responses
  assert browser_fixture.sent_messages() == sent_before_responses

  // The discovered currencies are now available locally, even CAT whose
  // original converter was removed.
  let filtered_by_cat =
    update_converter(
      current,
      first_converter_id,
      converter.UserFilteredCurrencies(Left, "CAT"),
    )
  let assert [remaining] = filtered_by_cat.converters
  assert list.contains(options(get_selector(remaining, Left)), cat)
  assert list.length(browser_fixture.requests()) == 2

  let filtered_by_dog =
    update_converter(
      filtered_by_cat,
      first_converter_id,
      converter.UserFilteredCurrencies(Left, "DOG"),
    )
  let assert [remaining] = filtered_by_dog.converters
  assert list.contains(options(get_selector(remaining, Left)), dog)
  assert list.length(browser_fixture.requests()) == 2

  let selected =
    update_converter(
      filtered_by_dog,
      first_converter_id,
      converter.UserSelectedCurrency(Left, dog),
    )
  let assert [remaining] = selected.converters
  assert converter.get_selected_currency_id(remaining, Left) == dog.id
}

fn connected_model() -> Model {
  let model = model()
  let model =
    client.Model(
      ..model,
      converters: list.map(model.converters, fn(row) {
        converter.with_rate(row, Some(positive_float.from_float_unsafe(2.0)))
      }),
    )
  let connected =
    update(
      model,
      client.FromRates(rates.FromWebSocket(OnOpen(browser_fixture.socket()))),
    )
  assert rates.get_status(connected.rate_connection) == rates.Connected
  connected
}

fn model() -> Model {
  client.model_from_page_data(PageData(
    currencies: [bitcoin, ethereum, usd],
    converters: [ConverterState(1, 2781, 10.0), ConverterState(1, 2781, 20.0)],
    client_log_level: Warning,
  ))
}

fn get_selector(
  row: converter.Converter,
  side: Side,
) -> selector.CurrencySelector {
  converter.get_converter_input(row, side).currency_selector
}

fn options(picker: selector.CurrencySelector) -> List(Currency) {
  picker
  |> selector.get_currencies
  |> collection.flatten
}

fn assert_same_currencies(
  actual: List(Currency),
  expected: List(Currency),
) -> Nil {
  // Catalog order is unspecified because the merge uses a dictionary.
  let by_id = fn(a: Currency, b: Currency) { int.compare(a.id, b.id) }
  assert list.sort(actual, by_id) == list.sort(expected, by_id)
}

fn filter_and_focus(
  model: Model,
  converter_id: String,
  side: Side,
  filter: String,
) -> Model {
  model
  |> update_converter(
    converter_id,
    converter.UserFilteredCurrencies(side, filter),
  )
  |> update_converter(
    converter_id,
    converter.UserPressedKeyInCurrencySelector(side, ArrowDown),
  )
}

fn start_search(
  model: Model,
  converter_id: String,
  filter: String,
) -> #(Model, Promise(Msg)) {
  let #(model, effect) =
    client.update(
      model,
      client.ConverterMessage(
        converter_id,
        converter.UserFilteredCurrencies(Left, filter),
      ),
    )
  let #(response, dispatch) = promise.start()
  perform(effect, dispatch)
  #(model, response)
}

fn complete_search(request_id: Int, currency: Currency) -> Nil {
  let body = json.to_string(json.array([currency], currency.encode))
  browser_fixture.complete_request(request_id, 200, "application/json", body)
}

fn update_converter(
  model: Model,
  converter_id: String,
  message: converter.Msg,
) -> Model {
  update(model, client.ConverterMessage(converter_id, message))
}

fn update(model: Model, msg: Msg) -> Model {
  let #(model, effects) = client.update(model, msg)
  perform(effects, fn(_) { Nil })
  model
}

fn perform(effects: Effect(Msg), dispatch: fn(Msg) -> Nil) -> Nil {
  effect.perform(
    effects,
    dispatch,
    fn(_, _) { Nil },
    fn(_) { Nil },
    dynamic.nil,
    fn(_, _) { Nil },
    fn(_, _) { Nil },
    fn(_) { Nil },
  )
}

@external(javascript, "./logger_test_ffi.mjs", "capture")
fn capture(run: fn() -> Nil, cleanup: fn() -> Nil) -> String
