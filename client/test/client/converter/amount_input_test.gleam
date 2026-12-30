import client/converter/amount_input
import client/support/amount_fixture
import client/ui/auto_resize_input.{type InputEvent, InputEvent, Selection}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import shared/currency.{Crypto}

const bitcoin = Crypto(1, "Bitcoin", "BTC", None)

pub fn new_creates_empty_input_test() {
  let input = amount_input.new()

  assert amount_input.get_display_text(input) == ""
  assert amount_input.get_parsed(input) == None
  assert amount_input.get_entered_text(input) == None
  assert amount_input.get_edit_draft(input) == None
  assert amount_input.get_edit_selection(input) == None
  assert !amount_input.has_pending_edit(input)
  assert amount_input.update_draft(input, event("1")) == Error(Nil)
  assert amount_input.commit_pending_edit(input, 0) == Error(Nil)
  assert amount_input.finish_edit(input, "1") == #(input, False)
}

pub fn placeholder_operations_preserve_pending_edit_test() {
  let focused =
    amount_input.new()
    |> amount_input.with_started_edit(event(""))
  let assert Ok(#(pending, revision)) =
    amount_input.update_draft(focused, event("2.5000"))
  let assert Ok(committed) = amount_input.commit_pending_edit(pending, revision)
  let assert Ok(#(pending, revision)) =
    amount_input.update_draft(committed, InputEvent("12,345.600", 4, 7))
  let selection = Some(Selection("12345.600", 3, 6, revision))

  assert amount_input.get_parsed(pending) == Some(amount_fixture.amount(2.5))
  assert amount_input.get_entered_text(pending) == Some("2.5000")

  let cleared = amount_input.with_cleared_amount(pending)
  let untracked = amount_input.with_untracked_price(pending)
  let overflowed = amount_input.with_conversion_overflow(pending)

  assert amount_input.get_display_text(cleared) == ""
  assert amount_input.get_display_text(untracked) == "price not tracked"
  assert amount_input.get_display_text(overflowed) == "amount too large"

  list.each([cleared, untracked, overflowed], fn(input) {
    assert amount_input.get_parsed(input) == None
    assert amount_input.get_entered_text(input) == None
    assert amount_input.get_edit_draft(input) == Some("12345.600")
    assert amount_input.get_edit_selection(input) == selection
    assert amount_input.copy_value(input) == Some("12345.600")
    assert amount_input.has_pending_edit(input)
    assert result.is_ok(amount_input.commit_pending_edit(input, revision))
  })
}

pub fn commit_pending_edit_keeps_numeric_and_entered_values_consistent_test() {
  let cases = [
    #(".5000", "0.5000", "0.5000", 0.5),
    #("123.", "123", "123", 123.0),
    #("1,234.567890", "1,234.567890", "1234.567890", 1234.56789),
    #("1.2300e10", "1.2300e10", "1.2300e10", 12_300_000_000.0),
  ]

  list.each(cases, fn(example) {
    let #(text, display, retained, value) = example
    let focused =
      amount_input.new()
      |> amount_input.with_amount(bitcoin, "7")
      |> amount_input.with_started_edit(event("7"))
    let assert Ok(#(pending, revision)) =
      amount_input.update_draft(focused, event(text))
    assert amount_input.get_parsed(pending) == Some(amount_fixture.amount(7.0))

    let assert Ok(committed) =
      amount_input.commit_pending_edit(pending, revision)

    assert amount_input.get_display_text(committed) == display
    assert amount_input.get_entered_text(committed) == Some(retained)
    assert amount_input.get_parsed(committed)
      == Some(amount_fixture.amount(value))
    assert amount_input.get_edit_draft(committed)
      == Some(string.replace(text, ",", ""))
    assert amount_input.get_edit_selection(committed) == None
    assert !amount_input.has_pending_edit(committed)
    assert amount_input.commit_pending_edit(committed, revision) == Error(Nil)
  })
}

pub fn stale_revision_is_rejected_and_invalid_draft_can_commit_test() {
  let focused =
    amount_input.new()
    |> amount_input.with_amount(bitcoin, "7")
    |> amount_input.with_started_edit(event("7"))
  let assert Ok(#(first, first_revision)) =
    amount_input.update_draft(focused, event("42"))
  let assert Ok(#(pending, revision)) =
    amount_input.update_draft(first, event("1,00"))

  assert revision == first_revision + 1
  assert amount_input.update_draft(pending, event("1,00")) == Error(Nil)
  assert amount_input.commit_pending_edit(pending, first_revision) == Error(Nil)
  assert amount_input.get_parsed(pending) == Some(amount_fixture.amount(7.0))

  let assert Ok(committed) = amount_input.commit_pending_edit(pending, revision)
  assert amount_input.get_display_text(committed) == "1,00"
  assert amount_input.get_parsed(committed) == None
  assert amount_input.get_entered_text(committed) == None
  assert amount_input.get_edit_draft(committed) == Some("1,00")
  assert !amount_input.has_pending_edit(committed)
  assert amount_input.commit_pending_edit(committed, revision) == Error(Nil)
}

pub fn finish_edit_commits_latest_text_and_invalidates_revision_test() {
  let focused =
    amount_input.new()
    |> amount_input.with_started_edit(event(""))
  let assert Ok(#(pending, revision)) =
    amount_input.update_draft(focused, event("2"))

  let #(finished, committed) = amount_input.finish_edit(pending, "3.1400")
  assert committed
  assert amount_input.get_parsed(finished) == Some(amount_fixture.amount(3.14))
  assert amount_input.get_display_text(finished) == "3.1400"
  assert amount_input.get_entered_text(finished) == Some("3.1400")
  assert amount_input.get_edit_draft(finished) == None
  assert amount_input.get_edit_selection(finished) == None
  assert amount_input.commit_pending_edit(finished, revision) == Error(Nil)

  let focused = amount_input.with_started_edit(finished, event("3.1400"))
  let assert Ok(#(_, next_revision)) =
    amount_input.update_draft(focused, event("4"))
  assert next_revision == revision + 3
}

pub fn finishing_untouched_edit_preserves_stored_value_test() {
  let value = amount_fixture.amount(1.23456789)
  let original =
    amount_input.new()
    |> amount_input.with_parsed_amount(bitcoin, value)
  let display = amount_input.get_display_text(original)
  let focused = amount_input.with_started_edit(original, event(display))
  let assert Some(draft) = amount_input.get_edit_draft(focused)
  assert draft != display

  // The DOM can still contain the rounded display before the focus rewrite.
  let #(finished, committed) = amount_input.finish_edit(focused, display)
  assert !committed
  assert amount_input.get_parsed(finished) == Some(value)
  assert amount_input.get_display_text(finished) == display
  assert amount_input.get_edit_draft(finished) == None

  // An untouched edit can outlive a live update to the committed amount.
  let latest = amount_fixture.amount(3.0)
  let updated = amount_input.with_parsed_amount(focused, bitcoin, latest)
  let #(finished, committed) = amount_input.finish_edit(updated, draft)
  assert !committed
  assert amount_input.get_parsed(finished) == Some(latest)
  assert amount_input.get_display_text(finished) == "3"
  assert amount_input.get_entered_text(finished) == None
  assert amount_input.get_edit_draft(finished) == None
}

fn event(text: String) -> InputEvent {
  let offset = string.length(text)
  InputEvent(text, offset, offset)
}

pub fn copy_uses_visible_precision_and_rejects_non_numeric_text_test() {
  let empty = amount_input.new()
  let calculated =
    amount_input.with_parsed_amount(
      empty,
      bitcoin,
      amount_fixture.amount(12_345.678912),
    )
  assert amount_input.copy_value(calculated) == Some("12345.6789")
  list.each(
    [
      empty,
      amount_input.with_untracked_price(empty),
      amount_input.with_conversion_overflow(empty),
      amount_input.with_amount(empty, bitcoin, "oops"),
    ],
    fn(input) {
      assert amount_input.copy_value(input) == None
    },
  )
}
