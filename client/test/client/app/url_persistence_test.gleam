//// Tests when client updates save converter state to the URL and whether the
//// saved amounts survive a round trip through page data. Covers edits,
//// copied links, currency changes, rate updates, and conversion overflow.
////
//// `browser_fixture_ffi.mjs`, through `browser_fixture`, records URL writes
//// and history state, captures clipboard writes, and stubs WebSocket.

import client.{type Model, Model}
import client/browser/websocket
import client/converter
import client/converter/side.{Left, Right}
import client/network/rates
import client/support/amount_fixture
import client/support/app_fixture
import client/support/browser_fixture
import client/support/rate_fixture
import client/ui/auto_resize_input.{InputEvent}
import client/ui/button_dropdown.{ArrowDown, Enter}
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import lustre/dev/query
import lustre/dev/simulate
import shared/client_log_level.{Warning}
import shared/converter_state.{ConverterState}
import shared/converter_url.{ClientState}
import shared/currency.{Crypto, Fiat}
import shared/page_data.{PageData}
import shared/rates/rate_request.{RateRequest}
import shared/subscriptions/subscription_id
import shared/subscriptions/websocket_response.{
  RateUnavailable, SubscriptionFailed, SubscriptionUpdate,
}

const bitcoin_id = 1

const ethereum_id = 1027

const usd_id = 2781

const converter_id = "converter-1"

pub fn copy_link_snapshots_pending_right_edit_without_changing_history_test() {
  use <- browser_fixture.with_browser
  browser_fixture.set_page_url("https://rates.test/?extra=yes")
  let model =
    app_fixture.two_current_converters()
    |> app_fixture.update(client.ConverterMessage(
      converter_id,
      converter.UserFocusedAmount(Right, InputEvent("20", 2, 2)),
    ))
    |> app_fixture.update(client.ConverterMessage(
      converter_id,
      converter.UserEnteredAmount(Right, InputEvent("50", 2, 2)),
    ))
  let before = browser_fixture.page_url()
  let writes = browser_fixture.url_write_count()
  let copied = app_fixture.update(model, client.CopyLink)
  assert copied.converters == model.converters
  assert browser_fixture.page_url() == before
  assert browser_fixture.url_write_count() == writes
  assert browser_fixture.copied_text()
    == "https://rates.test/?extra=yes&state=v1%3A1-2781-25%3B1-2781-20"
}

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

  let saved = app_fixture.saved_state()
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
  assert converter.get_parsed_amount(waiting, Left)
    == Some(amount_fixture.amount(0.00000001))
  assert converter.get_parsed_amount(waiting, Right) == None
  let restored =
    app_fixture.receive_response(
      restored,
      SubscriptionUpdate(
        subscription_id.from_string_unsafe(converter_id),
        app_fixture.quote(bitcoin_id, usd_id, Some(rate_fixture.rate(2.0))),
      ),
    )
  let assert [restored_converter] = restored.converters
  assert converter.get_selected_currency_id(restored_converter, Left)
    == bitcoin_id
  assert converter.get_selected_currency_id(restored_converter, Right) == usd_id
  assert converter.get_parsed_amount(restored_converter, Left)
    == Some(amount_fixture.amount(0.00000001))
  assert converter.get_parsed_amount(restored_converter, Right)
    == Some(amount_fixture.amount(0.00000002))

  let _ = snapshot(restored)
  assert app_fixture.saved_state() == saved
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
        app_fixture.update(
          initial,
          client.ConverterMessage(converter_id, selection),
        )
      assert browser_fixture.encoded_state() == previous_url
      assert browser_fixture.url_write_count() == previous_writes

      let response =
        app_fixture.quote(
          request.from,
          request.to,
          Some(rate_fixture.rate(4.0)),
        )
      let settled =
        app_fixture.receive_response(
          pending,
          SubscriptionUpdate(
            subscription_id.from_string_unsafe(converter_id),
            response,
          ),
        )
      assert browser_fixture.url_write_count() == previous_writes + 1
      let saved = app_fixture.saved_state()
      assert saved
        == ClientState([ConverterState(request.from, request.to, 25.0)])

      let restored =
        client.model_from_page_data(PageData(
          currencies: settled.currencies,
          converters: saved.converters,
          client_log_level: Warning,
        ))
      let assert [waiting] = restored.converters
      assert converter.get_parsed_amount(waiting, Left)
        == Some(amount_fixture.amount(25.0))
      assert converter.get_parsed_amount(waiting, Right) == None
      let restored =
        app_fixture.receive_response(
          restored,
          SubscriptionUpdate(
            subscription_id.from_string_unsafe(converter_id),
            response,
          ),
        )
      let assert [restored_converter] = restored.converters
      assert converter.get_parsed_amount(restored_converter, Left)
        == Some(amount_fixture.amount(25.0))
      assert converter.get_parsed_amount(restored_converter, Right)
        == Some(amount_fixture.amount(100.0))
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
      app_fixture.quote(bitcoin_id, usd_id, Some(rate_fixture.rate(4.0))),
    ),
    SubscriptionUpdate(
      subscription_id.from_string_unsafe("deleted"),
      app_fixture.quote(request.from, request.to, Some(rate_fixture.rate(4.0))),
    ),
    SubscriptionUpdate(id, app_fixture.quote(request.from, request.to, None)),
    SubscriptionFailed(id, request, RateUnavailable),
  ]

  let unavailable =
    list.fold(responses, pending, fn(model, response) {
      let model = app_fixture.receive_response(model, response) |> snapshot
      assert browser_fixture.encoded_state() == previous_url
      assert browser_fixture.url_write_count() == previous_writes
      model
    })

  let _ =
    app_fixture.receive_response(
      unavailable,
      SubscriptionUpdate(
        id,
        app_fixture.quote(
          request.from,
          request.to,
          Some(rate_fixture.rate(4.0)),
        ),
      ),
    )
  assert app_fixture.saved_state()
    == ClientState([ConverterState(ethereum_id, usd_id, 25.0)])
  assert browser_fixture.url_write_count() == previous_writes + 1
}

pub fn left_amount_is_saved_immediately_when_changing_currency_test() {
  use <- browser_fixture.with_browser
  let initial = snapshot(model_with_left_amount())
  let previous_writes = browser_fixture.url_write_count()

  let pending = select_ethereum(initial)
  assert app_fixture.saved_state()
    == ClientState([ConverterState(ethereum_id, usd_id, 10.0)])
  assert browser_fixture.url_write_count() == previous_writes + 1

  let _ =
    app_fixture.receive_response(
      pending,
      SubscriptionUpdate(
        subscription_id.from_string_unsafe(converter_id),
        app_fixture.quote(ethereum_id, usd_id, Some(rate_fixture.rate(4.0))),
      ),
    )
  assert browser_fixture.url_write_count() == previous_writes + 1
}

pub fn clicking_currency_option_saves_url_in_both_dropdown_modes_test() {
  use <- browser_fixture.with_browser
  let app =
    simulate.simple(fn(model) { model }, app_fixture.update, client.view)
  let option_query =
    query.descendant(
      of: query.element(query.id("currency-selector-converter-1-left")),
      matching: query.class("dd-option")
        |> query.and(query.data("option-id", "1027")),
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
    assert app_fixture.saved_state()
      == ClientState([ConverterState(ethereum_id, usd_id, 10.0)])
    assert browser_fixture.url_write_count() == previous_writes + 1
  })
}

pub fn enter_only_saves_url_when_a_currency_is_focused_test() {
  use <- browser_fixture.with_browser
  let initial = snapshot(model_with_left_amount())
  let previous_writes = browser_fixture.url_write_count()
  let opened =
    app_fixture.update(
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

  assert app_fixture.update(opened, enter) == opened
  assert browser_fixture.url_write_count() == previous_writes

  let selected =
    opened
    |> app_fixture.update(client.ConverterMessage(
      converter_id,
      converter.UserFilteredCurrencies(Left, "ETH"),
    ))
    |> app_fixture.update(client.ConverterMessage(
      converter_id,
      converter.UserPressedKeyInCurrencySelector(Left, ArrowDown),
    ))
    |> app_fixture.update(enter)

  let assert [target] = selected.converters
  assert converter.get_selected_currency_id(target, Left) == ethereum_id
  assert app_fixture.saved_state()
    == ClientState([ConverterState(ethereum_id, usd_id, 10.0)])
  assert browser_fixture.url_write_count() == previous_writes + 1
}

pub fn ordinary_live_rate_updates_do_not_rewrite_the_url_test() {
  use <- browser_fixture.with_browser
  let initial = snapshot(model_with_left_amount())
  let previous_url = browser_fixture.encoded_state()
  let previous_writes = browser_fixture.url_write_count()

  let _ =
    app_fixture.receive_response(
      initial,
      SubscriptionUpdate(
        subscription_id.from_string_unsafe(converter_id),
        app_fixture.quote(bitcoin_id, usd_id, Some(rate_fixture.rate(4.0))),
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
  assert converter.get_parsed_amount(overflowed, Left)
    == Some(amount_fixture.amount(1.0e308))
  assert converter.get_parsed_amount(overflowed, Right) == None

  let initial =
    initial
    |> client.model_with_converter(overflowed)
    |> snapshot
  let saved = app_fixture.saved_state()
  assert saved == ClientState([ConverterState(bitcoin_id, usd_id, 1.0e308)])

  let restored =
    client.model_from_page_data(PageData(
      currencies: initial.currencies,
      converters: saved.converters,
      client_log_level: Warning,
    ))
  let restored =
    app_fixture.receive_response(
      restored,
      SubscriptionUpdate(
        subscription_id.from_string_unsafe(converter_id),
        app_fixture.quote(bitcoin_id, usd_id, Some(rate_fixture.rate(2.0))),
      ),
    )
  let assert [target] = restored.converters
  assert converter.get_parsed_amount(target, Left)
    == Some(amount_fixture.amount(1.0e308))
  assert converter.get_parsed_amount(target, Right) == None
  assert converter.get_rate_status(target) == converter.Current
  let _ = snapshot(restored)
  assert app_fixture.saved_state() == saved
}

pub fn right_amount_overflow_defers_url_snapshot_until_recovery_test() {
  use <- browser_fixture.with_browser
  let initial = snapshot(model_with_right_amount())
  let previous_url = browser_fixture.encoded_state()
  let previous_writes = browser_fixture.url_write_count()
  let request = RateRequest(bitcoin_id, usd_id)
  let id = subscription_id.from_string_unsafe(converter_id)

  let updated =
    app_fixture.receive_response(
      initial,
      SubscriptionUpdate(
        id,
        app_fixture.quote(
          request.from,
          request.to,
          Some(rate_fixture.rate(0.5)),
        ),
      ),
    )
  let assert [target] = updated.converters
  let overflowed = converter.with_amount(target, Right, "1.0e308")
  assert converter.get_parsed_amount(overflowed, Right)
    == Some(amount_fixture.amount(1.0e308))
  assert converter.get_parsed_amount(overflowed, Left) == None
  let overflowed =
    updated |> client.model_with_converter(overflowed) |> snapshot
  assert browser_fixture.encoded_state() == previous_url
  assert browser_fixture.url_write_count() == previous_writes
  assert app_fixture.update(overflowed, client.CopyLink) == overflowed

  let recovered =
    app_fixture.receive_response(
      overflowed,
      SubscriptionUpdate(
        id,
        app_fixture.quote(
          request.from,
          request.to,
          Some(rate_fixture.rate(2.0)),
        ),
      ),
    )
  let assert [target] = recovered.converters
  assert converter.get_parsed_amount(target, Left)
    == Some(amount_fixture.amount(5.0e307))
  assert converter.get_parsed_amount(target, Right)
    == Some(amount_fixture.amount(1.0e308))
  assert app_fixture.saved_state()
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
  let second = converter.with_rate(second, Some(rate_fixture.rate(4.0)))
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
    app_fixture.update(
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
    app_fixture.receive_response(
      pending,
      SubscriptionUpdate(
        subscription_id.from_string_unsafe(converter_id),
        app_fixture.quote(ethereum_id, usd_id, Some(rate_fixture.rate(8.0))),
      ),
    )
  assert browser_fixture.encoded_state() == previous_url
  assert browser_fixture.url_write_count() == previous_writes

  let _ =
    app_fixture.receive_response(
      partly_resolved,
      SubscriptionUpdate(
        subscription_id.from_string_unsafe("converter-2"),
        app_fixture.quote(bitcoin_id, usd_id, Some(rate_fixture.rate(5.0))),
      ),
    )
  assert app_fixture.saved_state()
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

  let #(model, _) =
    client.update(
      model,
      client.FromRates(
        rates.FromWebSocket(websocket.OnOpen(browser_fixture.socket())),
      ),
    )

  model
  |> app_fixture.receive_response(SubscriptionUpdate(
    subscription_id.from_string_unsafe(converter_id),
    app_fixture.quote(bitcoin_id, usd_id, Some(rate_fixture.rate(2.0))),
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
  app_fixture.update(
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
  app_fixture.update(model, client.AppScheduledStateSnapshot)
}
