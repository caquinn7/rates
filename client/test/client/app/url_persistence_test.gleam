//// Tests when client updates save converter state to the URL and whether the
//// saved amounts survive a round trip through page data. Covers edits,
//// currency changes, rate updates, and conversion overflow.
////
//// `browser_fixture_ffi.mjs`, through `browser_fixture`, records URL writes
//// and history state and provides a WebSocket stub for subscription effects.

import client.{type Model, Model}
import client/browser/websocket.{OnTextMessage}
import client/converter
import client/converter/side.{Left, Right}
import client/network/rates
import client/support/browser_fixture
import client/ui/button_dropdown.{ArrowDown, Enter}
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import lustre/dev/query
import lustre/dev/simulate
import shared/client_log_level.{Warning}
import shared/client_state.{type ClientState, ClientState, ConverterState}
import shared/currency.{Crypto, Fiat}
import shared/numbers/non_negative_float
import shared/numbers/positive_float
import shared/page_data.{PageData}
import shared/rates/rate_request.{type RateRequest, RateRequest}
import shared/rates/rate_response.{Kraken, RateResponse}
import shared/subscriptions/subscription_id
import shared/websocket_response.{
  RateUnavailable, SubscriptionFailed, SubscriptionUpdate,
}

const bitcoin_id = 1

const ethereum_id = 1027

const usd_id = 2781

const converter_id = "converter-1"

pub fn url_snapshot_preserves_history_state_test() {
  use <- browser_fixture.with_browser
  let model = model_with_left_amount()
  let previous_writes = browser_fixture.url_write_count()
  assert browser_fixture.history_state() == "{\"page\":\"rates\"}"

  let _ = snapshot(model)
  assert browser_fixture.url_write_count() == previous_writes + 1
  assert browser_fixture.history_state() == "{\"page\":\"rates\"}"
}

pub fn small_amount_survives_url_and_page_data_restoration_test() {
  use <- browser_fixture.with_browser
  let initial = model_with_left_amount()
  let assert [target] = initial.converters
  let initial =
    initial
    |> client.model_with_converter(converter.with_amount(
      target,
      Left,
      "0.00000001",
    ))
    |> snapshot

  let saved = saved_state()
  assert saved == ClientState([ConverterState(bitcoin_id, usd_id, 0.00000001)])

  let seed =
    PageData(
      currencies: initial.currencies,
      converters: saved.converters,
      client_log_level: Warning,
    )
    |> page_data.encode
    |> json.to_string

  let assert Ok(page_data) = json.parse(seed, page_data.decoder())
  let restored = client.model_from_page_data(page_data)
  let assert [waiting] = restored.converters
  assert converter.get_parsed_amount(waiting, Left) == Some(amount(0.00000001))
  assert converter.get_parsed_amount(waiting, Right) == None
  let restored =
    receive_response(
      restored,
      SubscriptionUpdate(
        subscription_id.from_string_unsafe(converter_id),
        rate_response(RateRequest(bitcoin_id, usd_id), Some(rate(2.0))),
      ),
    )
  let assert [restored_converter] = restored.converters
  assert converter.get_selected_currency_id(restored_converter, Left)
    == bitcoin_id
  assert converter.get_selected_currency_id(restored_converter, Right) == usd_id
  assert converter.get_parsed_amount(restored_converter, Left)
    == Some(amount(0.00000001))
  assert converter.get_parsed_amount(restored_converter, Right)
    == Some(amount(0.00000002))

  let _ = snapshot(restored)
  assert saved_state() == saved
}

pub fn right_amount_survives_currency_changes_and_url_restoration_test() {
  use <- browser_fixture.with_browser
  let ethereum = Crypto(ethereum_id, "Ethereum", "ETH", Some(2))

  list.each([Left, Right], fn(selection_side) {
    let selections = [
      converter.UserSelectedCurrency(selection_side, ethereum),
      converter.UserPressedKeyInCurrencySelector(selection_side, Enter),
    ]
    let request = case selection_side {
      Left -> RateRequest(ethereum_id, usd_id)
      Right -> RateRequest(bitcoin_id, ethereum_id)
    }

    list.each(selections, fn(selection) {
      let initial = model_with_right_amount()
      let assert [target] = initial.converters
      let #(target, _) =
        converter.update(
          target,
          converter.UserFilteredCurrencies(selection_side, "ETH"),
        )
      let #(target, focus_effect) =
        converter.update(
          target,
          converter.UserPressedKeyInCurrencySelector(selection_side, ArrowDown),
        )
      assert focus_effect == [converter.ScrollToFocusedOption(selection_side)]
      let initial = client.model_with_converter(initial, target)
      let initial = snapshot(initial)
      let previous_url = browser_fixture.encoded_state()
      let previous_writes = browser_fixture.url_write_count()

      let pending =
        update(initial, client.ConverterMessage(converter_id, selection))
      assert browser_fixture.encoded_state() == previous_url
      assert browser_fixture.url_write_count() == previous_writes

      let response = rate_response(request, Some(rate(4.0)))
      let settled =
        receive_response(
          pending,
          SubscriptionUpdate(
            subscription_id.from_string_unsafe(converter_id),
            response,
          ),
        )
      assert browser_fixture.url_write_count() == previous_writes + 1
      let saved = saved_state()
      assert saved
        == ClientState([ConverterState(request.from, request.to, 25.0)])

      let restored =
        client.model_from_page_data(PageData(
          currencies: settled.currencies,
          converters: saved.converters,
          client_log_level: Warning,
        ))
      let assert [waiting] = restored.converters
      assert converter.get_parsed_amount(waiting, Left) == Some(amount(25.0))
      assert converter.get_parsed_amount(waiting, Right) == None
      let restored =
        receive_response(
          restored,
          SubscriptionUpdate(
            subscription_id.from_string_unsafe(converter_id),
            response,
          ),
        )
      let assert [restored_converter] = restored.converters
      assert converter.get_parsed_amount(restored_converter, Left)
        == Some(amount(25.0))
      assert converter.get_parsed_amount(restored_converter, Right)
        == Some(amount(100.0))
    })
  })
}

pub fn unavailable_or_unmatched_rates_keep_the_last_valid_url_test() {
  use <- browser_fixture.with_browser
  let initial = snapshot(model_with_right_amount())
  let previous_url = browser_fixture.encoded_state()
  let previous_writes = browser_fixture.url_write_count()
  let request = RateRequest(ethereum_id, usd_id)
  let id = subscription_id.from_string_unsafe(converter_id)
  let pending = select_ethereum(initial)
  let responses = [
    SubscriptionUpdate(
      id,
      rate_response(RateRequest(bitcoin_id, usd_id), Some(rate(4.0))),
    ),
    SubscriptionUpdate(
      subscription_id.from_string_unsafe("deleted"),
      rate_response(request, Some(rate(4.0))),
    ),
    SubscriptionUpdate(id, rate_response(request, None)),
    SubscriptionFailed(id, request, RateUnavailable),
  ]

  let unavailable =
    list.fold(responses, pending, fn(model, response) {
      let model = receive_response(model, response) |> snapshot
      assert browser_fixture.encoded_state() == previous_url
      assert browser_fixture.url_write_count() == previous_writes
      model
    })

  let _ =
    receive_response(
      unavailable,
      SubscriptionUpdate(id, rate_response(request, Some(rate(4.0)))),
    )
  assert saved_state()
    == ClientState([ConverterState(ethereum_id, usd_id, 25.0)])
  assert browser_fixture.url_write_count() == previous_writes + 1
}

pub fn left_amount_is_saved_immediately_when_changing_currency_test() {
  use <- browser_fixture.with_browser
  let initial = snapshot(model_with_left_amount())
  let previous_writes = browser_fixture.url_write_count()

  let pending = select_ethereum(initial)
  assert saved_state()
    == ClientState([ConverterState(ethereum_id, usd_id, 10.0)])
  assert browser_fixture.url_write_count() == previous_writes + 1

  let _ =
    receive_response(
      pending,
      SubscriptionUpdate(
        subscription_id.from_string_unsafe(converter_id),
        rate_response(RateRequest(ethereum_id, usd_id), Some(rate(4.0))),
      ),
    )
  assert browser_fixture.url_write_count() == previous_writes + 1
}

pub fn clicking_currency_option_saves_url_in_both_dropdown_modes_test() {
  use <- browser_fixture.with_browser
  let app = simulate.simple(fn(model) { model }, update, client.view)
  let option_query =
    query.descendant(
      of: query.element(query.id("currency-selector-converter-1-left")),
      matching: query.class("dd-option")
        |> query.and(query.text("ETH - Ethereum")),
    )

  list.each(["", "ETH"], fn(filter) {
    let initial = snapshot(model_with_left_amount())
    let previous_writes = browser_fixture.url_write_count()
    let pending =
      app
      |> simulate.start(initial)
      |> simulate.message(client.ConverterMessage(
        converter_id,
        converter.UserClickedCurrencySelector(Left),
      ))
      |> simulate.message(client.ConverterMessage(
        converter_id,
        converter.UserFilteredCurrencies(Left, filter),
      ))
      |> simulate.click(option_query)
      |> simulate.model

    let assert [target] = pending.converters
    assert converter.get_selected_currency_id(target, Left) == ethereum_id
    assert saved_state()
      == ClientState([ConverterState(ethereum_id, usd_id, 10.0)])
    assert browser_fixture.url_write_count() == previous_writes + 1
  })
}

pub fn enter_only_saves_url_when_a_currency_is_focused_test() {
  use <- browser_fixture.with_browser
  let initial = snapshot(model_with_left_amount())
  let previous_writes = browser_fixture.url_write_count()
  let opened =
    update(
      initial,
      client.ConverterMessage(
        converter_id,
        converter.UserClickedCurrencySelector(Left),
      ),
    )
  let enter =
    client.ConverterMessage(
      converter_id,
      converter.UserPressedKeyInCurrencySelector(Left, Enter),
    )

  assert update(opened, enter) == opened
  assert browser_fixture.url_write_count() == previous_writes

  let selected =
    opened
    |> update(client.ConverterMessage(
      converter_id,
      converter.UserFilteredCurrencies(Left, "ETH"),
    ))
    |> update(client.ConverterMessage(
      converter_id,
      converter.UserPressedKeyInCurrencySelector(Left, ArrowDown),
    ))
    |> update(enter)

  let assert [target] = selected.converters
  assert converter.get_selected_currency_id(target, Left) == ethereum_id
  assert saved_state()
    == ClientState([ConverterState(ethereum_id, usd_id, 10.0)])
  assert browser_fixture.url_write_count() == previous_writes + 1
}

pub fn ordinary_live_rate_updates_do_not_rewrite_the_url_test() {
  use <- browser_fixture.with_browser
  let initial = snapshot(model_with_left_amount())
  let previous_url = browser_fixture.encoded_state()
  let previous_writes = browser_fixture.url_write_count()

  let _ =
    receive_response(
      initial,
      SubscriptionUpdate(
        subscription_id.from_string_unsafe(converter_id),
        rate_response(RateRequest(bitcoin_id, usd_id), Some(rate(4.0))),
      ),
    )

  assert browser_fixture.encoded_state() == previous_url
  assert browser_fixture.url_write_count() == previous_writes
}

pub fn overflowing_left_amount_survives_url_snapshot_and_restoration_test() {
  use <- browser_fixture.with_browser
  let initial = model_with_left_amount()
  let assert [target] = initial.converters
  let overflowed = converter.with_amount(target, Left, "1.0e308")
  assert converter.get_parsed_amount(overflowed, Left) == Some(amount(1.0e308))
  assert converter.get_parsed_amount(overflowed, Right) == None

  let initial =
    initial
    |> client.model_with_converter(overflowed)
    |> snapshot
  let saved = saved_state()
  assert saved == ClientState([ConverterState(bitcoin_id, usd_id, 1.0e308)])

  let restored =
    client.model_from_page_data(PageData(
      currencies: initial.currencies,
      converters: saved.converters,
      client_log_level: Warning,
    ))
  let restored =
    receive_response(
      restored,
      SubscriptionUpdate(
        subscription_id.from_string_unsafe(converter_id),
        rate_response(RateRequest(bitcoin_id, usd_id), Some(rate(2.0))),
      ),
    )
  let assert [target] = restored.converters
  assert converter.get_parsed_amount(target, Left) == Some(amount(1.0e308))
  assert converter.get_parsed_amount(target, Right) == None
  assert converter.get_rate_status(target) == converter.Current
  let _ = snapshot(restored)
  assert saved_state() == saved
}

pub fn right_amount_overflow_defers_url_snapshot_until_recovery_test() {
  use <- browser_fixture.with_browser
  let initial = snapshot(model_with_right_amount())
  let previous_url = browser_fixture.encoded_state()
  let previous_writes = browser_fixture.url_write_count()
  let request = RateRequest(bitcoin_id, usd_id)
  let id = subscription_id.from_string_unsafe(converter_id)

  let updated =
    receive_response(
      initial,
      SubscriptionUpdate(id, rate_response(request, Some(rate(0.5)))),
    )
  let assert [target] = updated.converters
  let overflowed = converter.with_amount(target, Right, "1.0e308")
  assert converter.get_parsed_amount(overflowed, Right) == Some(amount(1.0e308))
  assert converter.get_parsed_amount(overflowed, Left) == None
  let overflowed =
    updated |> client.model_with_converter(overflowed) |> snapshot
  assert browser_fixture.encoded_state() == previous_url
  assert browser_fixture.url_write_count() == previous_writes

  let recovered =
    receive_response(
      overflowed,
      SubscriptionUpdate(id, rate_response(request, Some(rate(2.0)))),
    )
  let assert [target] = recovered.converters
  assert converter.get_parsed_amount(target, Left) == Some(amount(5.0e307))
  assert converter.get_parsed_amount(target, Right) == Some(amount(1.0e308))
  assert saved_state()
    == ClientState([ConverterState(bitcoin_id, usd_id, 5.0e307)])
  assert browser_fixture.url_write_count() == previous_writes + 1
}

pub fn snapshots_wait_until_all_calculated_left_amounts_are_available_test() {
  use <- browser_fixture.with_browser
  let initial = model_with_right_amount()
  let assert Ok(second) =
    converter.new(
      "converter-2",
      initial.currencies,
      #(ethereum_id, usd_id),
      "25",
    )
  let second = converter.with_rate(second, Some(rate(4.0)))
  let second = converter.with_amount(second, Right, "100")
  let initial =
    snapshot(
      Model(
        ..initial,
        converters: list.append(initial.converters, [second]),
        next_converter_id: 3,
      ),
    )
  let previous_url = browser_fixture.encoded_state()
  let previous_writes = browser_fixture.url_write_count()

  let pending = select_ethereum(initial)
  let pending =
    update(
      pending,
      client.ConverterMessage(
        "converter-2",
        converter.UserSelectedCurrency(
          Left,
          Crypto(bitcoin_id, "Bitcoin", "BTC", Some(1)),
        ),
      ),
    )
  let partly_resolved =
    receive_response(
      pending,
      SubscriptionUpdate(
        subscription_id.from_string_unsafe(converter_id),
        rate_response(RateRequest(ethereum_id, usd_id), Some(rate(8.0))),
      ),
    )
  assert browser_fixture.encoded_state() == previous_url
  assert browser_fixture.url_write_count() == previous_writes

  let _ =
    receive_response(
      partly_resolved,
      SubscriptionUpdate(
        subscription_id.from_string_unsafe("converter-2"),
        rate_response(RateRequest(bitcoin_id, usd_id), Some(rate(5.0))),
      ),
    )
  assert saved_state()
    == ClientState([
      ConverterState(ethereum_id, usd_id, 12.5),
      ConverterState(bitcoin_id, usd_id, 20.0),
    ])
  assert browser_fixture.url_write_count() == previous_writes + 1
}

fn model_with_left_amount() -> Model {
  let model =
    client.model_from_page_data(PageData(
      currencies: [
        Crypto(bitcoin_id, "Bitcoin", "BTC", Some(1)),
        Crypto(ethereum_id, "Ethereum", "ETH", Some(2)),
        Fiat(usd_id, "US Dollar", "USD", "$"),
      ],
      converters: [ConverterState(bitcoin_id, usd_id, 10.0)],
      client_log_level: Warning,
    ))

  {
    let #(model, _) =
      client.update(
        model,
        client.FromRates(
          rates.FromWebSocket(websocket.OnOpen(browser_fixture.socket())),
        ),
      )
    model
  }
  |> receive_response(SubscriptionUpdate(
    subscription_id.from_string_unsafe(converter_id),
    rate_response(RateRequest(bitcoin_id, usd_id), Some(rate(2.0))),
  ))
}

fn model_with_right_amount() -> Model {
  let model = model_with_left_amount()
  let assert [target] = model.converters
  client.model_with_converter(
    model,
    converter.with_amount(target, Right, "100"),
  )
}

fn select_ethereum(model: Model) -> Model {
  update(
    model,
    client.ConverterMessage(
      converter_id,
      converter.UserSelectedCurrency(
        Left,
        Crypto(ethereum_id, "Ethereum", "ETH", Some(2)),
      ),
    ),
  )
}

fn snapshot(model: Model) -> Model {
  update(model, client.AppScheduledStateSnapshot)
}

fn update(model: Model, message: client.Msg) -> Model {
  let #(updated, _) = client.update(model, message)
  updated
}

fn receive_response(model, response) -> Model {
  let payload =
    response
    |> websocket_response.encode
    |> json.to_string

  update(model, client.FromRates(rates.FromWebSocket(OnTextMessage(payload))))
}

fn rate_response(request: RateRequest, rate) {
  RateResponse(request.from, request.to, rate, Kraken, 123)
}

fn rate(value: Float) {
  positive_float.from_float_unsafe(value)
}

fn amount(value: Float) {
  non_negative_float.from_float_unsafe(value)
}

fn saved_state() -> ClientState {
  let assert Ok(state) = client_state.decode(browser_fixture.encoded_state())
  state
}
