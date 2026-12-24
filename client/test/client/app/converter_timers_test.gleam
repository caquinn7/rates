//// Tests timer delivery for loading, edit commits, rate indicators, and saved
//// snapshots, including stale messages after a converter has been deleted.
////
//// `browser_fixture_ffi.mjs`, through `browser_fixture`, advances a fake clock,
//// queues messages dispatched by effects, and exposes WebSocket and URL stubs.

import client.{UserClickedAddConverter, UserClickedDeleteConverter}
import client/converter.{NotTracked, Waiting}
import client/converter/amount_input
import client/converter/side.{Left, Right}
import client/support/amount_fixture
import client/support/app_fixture
import client/support/browser_fixture
import client/support/rate_fixture
import client/ui/auto_resize_input.{InputEvent}
import gleam/list
import gleam/option.{None, Some}
import shared/converter_state.{ConverterState}
import shared/converter_url.{ClientState}
import shared/page_data.{PageData}
import shared/rates/rate_request.{RateRequest}
import shared/subscriptions/subscription_id
import shared/subscriptions/websocket_response.{
  RateUnavailable, SubscriptionFailed, SubscriptionUpdate,
}

pub fn rate_loss_saves_restored_left_amount_and_schedules_snapshot_test() {
  use <- browser_fixture.with_browser
  let data =
    PageData(..app_fixture.page_data(), converters: [
      ConverterState(1, 2781, 10.0),
    ])
  let #(initial, effects) = client.init(data)
  app_fixture.perform(effects)
  browser_fixture.open_socket()
  let connected = app_fixture.deliver_messages(initial)
  let id = subscription_id.from_string_unsafe("converter-1")
  let loaded =
    app_fixture.receive_response(
      connected,
      SubscriptionUpdate(
        id,
        app_fixture.quote(1, 2781, Some(rate_fixture.rate(2.0))),
      ),
    )
  let assert [target] = loaded.converters
  let invalid = converter.with_amount(target, Left, "1,00")
  let pending =
    loaded
    |> client.model_with_converter(invalid)
    |> app_fixture.update(client.ConverterMessage(
      "converter-1",
      converter.UserFocusedAmount(Left, InputEvent("1,00", 4, 4)),
    ))
    |> app_fixture.update(client.ConverterMessage(
      "converter-1",
      converter.UserEnteredAmount(Left, InputEvent("25", 2, 2)),
    ))
  let assert [target] = pending.converters
  assert converter.get_parsed_amount(target, Left) == None
  assert app_fixture.saved_state() == ClientState(data.converters)
  let previous_writes = browser_fixture.url_write_count()

  let untracked =
    app_fixture.receive_response(
      pending,
      SubscriptionUpdate(id, app_fixture.quote(1, 2781, None)),
    )
  let assert [target] = untracked.converters
  assert converter.get_rate_status(target) == NotTracked
  assert converter.get_parsed_amount(target, Left)
    == Some(amount_fixture.amount(25.0))
  let expected_state = ClientState([ConverterState(1, 2781, 25.0)])
  assert app_fixture.saved_state() == expected_state
  assert browser_fixture.url_write_count() == previous_writes + 1

  // The old commit timer is now stale and must not schedule another snapshot.
  browser_fixture.advance_time(300)
  assert app_fixture.deliver_messages(untracked) == untracked
  assert browser_fixture.url_write_count() == previous_writes + 1
  browser_fixture.advance_time(699)
  assert browser_fixture.take_messages() == []
  browser_fixture.advance_time(1)
  let assert [client.AppScheduledStateSnapshot] =
    browser_fixture.take_messages()
  let _ = app_fixture.update(untracked, client.AppScheduledStateSnapshot)
  assert app_fixture.saved_state() == expected_state
  assert browser_fixture.url_write_count() == previous_writes + 2

  browser_fixture.advance_time(1999)
  assert browser_fixture.take_messages() == []
  browser_fixture.advance_time(1)
  assert browser_fixture.take_messages()
    == [
      client.AppScheduledRateChangeIndicatorReset("converter-1", Right, 1),
    ]
}

pub fn startup_loading_timer_does_not_affect_a_replacement_converter_test() {
  use <- browser_fixture.with_browser
  let data =
    PageData(..app_fixture.page_data(), converters: [
      ConverterState(1, 2781, 10.0),
    ])
  let #(initial, effects) = client.init(data)
  app_fixture.perform(effects)
  browser_fixture.advance_time(100)
  let removed =
    app_fixture.update(initial, UserClickedDeleteConverter("converter-1"))
  let added = app_fixture.update(removed, UserClickedAddConverter)
  let assert [target] = added.converters
  assert converter.get_id(target) == "converter-2"
  assert converter.get_rate_status(target) == Waiting(2, False)

  browser_fixture.advance_time(200)
  assert app_fixture.deliver_messages(added) == added
  browser_fixture.advance_time(100)
  let visible = app_fixture.deliver_messages(added)
  let assert [target] = visible.converters
  assert converter.get_rate_status(target) == Waiting(2, True)
}

pub fn deleted_converter_amount_timer_cannot_commit_replacement_edit_test() {
  use <- browser_fixture.with_browser
  let original = app_fixture.two_current_converters()
  let old_pending =
    original
    |> app_fixture.update(client.ConverterMessage(
      "converter-2",
      converter.UserFocusedAmount(Left, InputEvent("20", 2, 2)),
    ))
    |> app_fixture.update(client.ConverterMessage(
      "converter-2",
      converter.UserEnteredAmount(Left, InputEvent("25", 2, 2)),
    ))
  browser_fixture.advance_time(100)

  let replacement_id = "converter-3"
  let replacement =
    old_pending
    |> app_fixture.update(UserClickedDeleteConverter("converter-2"))
    |> app_fixture.update(UserClickedAddConverter)
    |> app_fixture.receive_response(SubscriptionUpdate(
      subscription_id.from_string_unsafe(replacement_id),
      app_fixture.quote(1, 2781, Some(rate_fixture.rate(2.0))),
    ))
  let pending =
    replacement
    |> app_fixture.update(client.ConverterMessage(
      replacement_id,
      converter.UserFocusedAmount(Left, InputEvent("1", 1, 1)),
    ))
    |> app_fixture.update(client.ConverterMessage(
      replacement_id,
      converter.UserEnteredAmount(Left, InputEvent("123", 3, 3)),
    ))
  let assert [_, target] = pending.converters
  let input = converter.get_converter_input(target, Left).amount_input
  assert converter.get_id(target) == replacement_id
  assert amount_input.get_edit_draft(input) == Some("123")
  assert amount_input.has_pending_edit(input)
  assert converter.get_parsed_amount(target, Left)
    == Some(amount_fixture.amount(1.0))
  let previous_writes = browser_fixture.url_write_count()

  // Both edits have revision 2, but the first timer belongs to the deleted row.
  browser_fixture.advance_time(200)
  let stale_messages = browser_fixture.take_messages()
  assert list.contains(
    stale_messages,
    client.ConverterMessage("converter-2", converter.AmountCommitDue(Left, 2)),
  )
  let unchanged = list.fold(stale_messages, pending, app_fixture.update)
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
  let committed = list.fold(messages, unchanged, app_fixture.update)
  let assert [_, target] = committed.converters
  assert converter.get_parsed_amount(target, Left)
    == Some(amount_fixture.amount(123.0))
  assert converter.get_parsed_amount(target, Right)
    == Some(amount_fixture.amount(246.0))
  assert !amount_input.has_pending_edit(
    converter.get_converter_input(target, Left).amount_input,
  )

  browser_fixture.advance_time(999)
  assert browser_fixture.take_messages() == []
  browser_fixture.advance_time(1)
  let _ = app_fixture.deliver_messages(committed)
  assert app_fixture.saved_state()
    == ClientState([
      ConverterState(1, 2781, 10.0),
      ConverterState(1, 2781, 123.0),
    ])
  assert browser_fixture.url_write_count() == previous_writes + 1
}

pub fn overlapping_rate_updates_keep_the_new_indicator_until_its_own_timer_test() {
  use <- browser_fixture.with_browser
  let initial = app_fixture.two_current_converters()
  browser_fixture.advance_time(2900)
  let id = subscription_id.from_string_unsafe("converter-1")
  let changed =
    app_fixture.receive_response(
      initial,
      SubscriptionUpdate(
        id,
        app_fixture.quote(1, 2781, Some(rate_fixture.rate(3.0))),
      ),
    )
  let assert [target, _] = changed.converters
  assert amount_input.get_border_color(
      converter.get_converter_input(target, Right).amount_input,
    )
    == Some(amount_input.Increased)

  // The initial quote's timer must not clear the more recent indication.
  browser_fixture.advance_time(100)
  let after_old_timer = app_fixture.deliver_messages(changed)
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
  let settled = app_fixture.deliver_messages(after_old_timer)
  let assert [target, _] = settled.converters
  assert amount_input.get_border_color(
      converter.get_converter_input(target, Right).amount_input,
    )
    == None
}

pub fn unchanged_rate_refreshes_the_indicator_for_its_full_duration_test() {
  use <- browser_fixture.with_browser
  let initial = app_fixture.two_current_converters()
  browser_fixture.advance_time(2900)
  let id = subscription_id.from_string_unsafe("converter-1")
  let refreshed =
    app_fixture.receive_response(
      initial,
      SubscriptionUpdate(
        id,
        app_fixture.quote(1, 2781, Some(rate_fixture.rate(2.0))),
      ),
    )
  browser_fixture.advance_time(100)
  let after_old_timer = app_fixture.deliver_messages(refreshed)
  let assert [target, _] = after_old_timer.converters
  assert amount_input.get_border_color(
      converter.get_converter_input(target, Right).amount_input,
    )
    == Some(amount_input.NoChange)
  browser_fixture.advance_time(2900)
  let settled = app_fixture.deliver_messages(after_old_timer)
  let assert [target, _] = settled.converters
  assert amount_input.get_border_color(
      converter.get_converter_input(target, Right).amount_input,
    )
    == None
}

pub fn rate_received_during_pending_edit_does_not_extend_existing_indicator_test() {
  use <- browser_fixture.with_browser
  let initial = app_fixture.two_current_converters()
  browser_fixture.advance_time(2900)
  let pending =
    initial
    |> app_fixture.update(client.ConverterMessage(
      "converter-1",
      converter.UserFocusedAmount(Left, InputEvent("10", 2, 2)),
    ))
    |> app_fixture.update(client.ConverterMessage(
      "converter-1",
      converter.UserEnteredAmount(Left, InputEvent("11", 2, 2)),
    ))
  let id = subscription_id.from_string_unsafe("converter-1")
  let received =
    app_fixture.receive_response(
      pending,
      SubscriptionUpdate(
        id,
        app_fixture.quote(1, 2781, Some(rate_fixture.rate(3.0))),
      ),
    )
  let assert [target, _] = received.converters
  assert amount_input.get_border_color(
      converter.get_converter_input(target, Right).amount_input,
    )
    == Some(amount_input.NoChange)
  browser_fixture.advance_time(100)
  let after_old_timer = app_fixture.deliver_messages(received)
  let assert [target, _] = after_old_timer.converters
  assert amount_input.get_border_color(
      converter.get_converter_input(target, Right).amount_input,
    )
    == None
}

pub fn indicator_timers_are_independent_for_each_side_test() {
  use <- browser_fixture.with_browser
  let initial = app_fixture.two_current_converters()
  browser_fixture.advance_time(2900)
  let assert [target, _] = initial.converters
  let switched =
    client.model_with_converter(
      initial,
      converter.with_amount(target, Right, "20"),
    )
  let id = subscription_id.from_string_unsafe("converter-1")
  let received =
    app_fixture.receive_response(
      switched,
      SubscriptionUpdate(
        id,
        app_fixture.quote(1, 2781, Some(rate_fixture.rate(3.0))),
      ),
    )
  browser_fixture.advance_time(100)
  let after_old_timer = app_fixture.deliver_messages(received)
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
  let settled = app_fixture.deliver_messages(after_old_timer)
  let assert [target, _] = settled.converters
  assert amount_input.get_border_color(
      converter.get_converter_input(target, Left).amount_input,
    )
    == None
}

pub fn deleted_converter_rate_messages_and_reset_cannot_affect_replacement_test() {
  use <- browser_fixture.with_browser
  let original = app_fixture.two_current_converters()
  browser_fixture.advance_time(100)
  let deleted_id = subscription_id.from_string_unsafe("converter-2")
  let replacement_id = subscription_id.from_string_unsafe("converter-3")
  let replacement =
    original
    |> app_fixture.update(UserClickedDeleteConverter("converter-2"))
    |> app_fixture.update(UserClickedAddConverter)
    |> app_fixture.receive_response(SubscriptionUpdate(
      replacement_id,
      app_fixture.quote(1, 2781, Some(rate_fixture.rate(4.0))),
    ))
  let assert [_, target] = replacement.converters
  assert converter.get_rate(target) == Some(rate_fixture.rate(4.0))
  assert amount_input.get_border_color(
      converter.get_converter_input(target, Right).amount_input,
    )
    == Some(amount_input.NoChange)

  list.each(
    [
      SubscriptionUpdate(
        deleted_id,
        app_fixture.quote(1, 2781, Some(rate_fixture.rate(5.0))),
      ),
      SubscriptionFailed(deleted_id, RateRequest(1, 2781), RateUnavailable),
    ],
    fn(response) {
      assert app_fixture.receive_response(replacement, response) == replacement
    },
  )

  browser_fixture.advance_time(2900)
  let messages = browser_fixture.take_messages()
  assert list.contains(
    messages,
    client.AppScheduledRateChangeIndicatorReset("converter-2", Right, 1),
  )
  let after_old_reset = list.fold(messages, replacement, app_fixture.update)
  let assert [_, still_glowing] = after_old_reset.converters
  assert still_glowing == target

  browser_fixture.advance_time(100)
  let after_new_reset = app_fixture.deliver_messages(after_old_reset)
  let assert [_, settled] = after_new_reset.converters
  assert amount_input.get_border_color(
      converter.get_converter_input(settled, Right).amount_input,
    )
    == None
}
