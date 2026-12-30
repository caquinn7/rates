import client/ui/button_dropdown.{ArrowDown, ArrowUp, Enter, Other}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import lustre/dev/query
import lustre/effect.{type Effect}
import lustre/element
import lustre/element/html

pub fn calculate_next_focused_index_arrow_down_from_none_test() {
  assert Some(0)
    == button_dropdown.calculate_next_focused_index(None, ArrowDown, 5)
}

pub fn calculate_next_focused_index_arrow_up_from_none_test() {
  assert Some(4)
    == button_dropdown.calculate_next_focused_index(None, ArrowUp, 5)
}

pub fn calculate_next_focused_index_arrow_down_wraps_around_test() {
  assert Some(0)
    == button_dropdown.calculate_next_focused_index(Some(4), ArrowDown, 5)
}

pub fn calculate_next_focused_index_arrow_up_wraps_around_test() {
  assert Some(4)
    == button_dropdown.calculate_next_focused_index(Some(0), ArrowUp, 5)
}

pub fn calculate_next_focused_index_arrow_down_moves_forward_test() {
  assert Some(2)
    == button_dropdown.calculate_next_focused_index(Some(1), ArrowDown, 5)
  assert Some(3)
    == button_dropdown.calculate_next_focused_index(Some(2), ArrowDown, 5)
}

pub fn calculate_next_focused_index_arrow_up_moves_backward_test() {
  assert Some(2)
    == button_dropdown.calculate_next_focused_index(Some(3), ArrowUp, 5)
  assert Some(1)
    == button_dropdown.calculate_next_focused_index(Some(2), ArrowUp, 5)
}

pub fn calculate_next_focused_index_enter_key_preserves_index_test() {
  assert Some(2)
    == button_dropdown.calculate_next_focused_index(Some(2), Enter, 5)
  assert None == button_dropdown.calculate_next_focused_index(None, Enter, 5)
}

pub fn calculate_next_focused_index_other_key_preserves_index_test() {
  assert Some(3)
    == button_dropdown.calculate_next_focused_index(Some(3), Other, 5)
  assert None == button_dropdown.calculate_next_focused_index(None, Other, 5)
}

pub fn calculate_next_focused_index_empty_list_returns_none_test() {
  assert None
    == button_dropdown.calculate_next_focused_index(None, ArrowDown, 0)
  assert None == button_dropdown.calculate_next_focused_index(None, ArrowUp, 0)
  assert None
    == button_dropdown.calculate_next_focused_index(Some(0), ArrowDown, 0)
  assert None
    == button_dropdown.calculate_next_focused_index(Some(2), ArrowUp, 0)
}

pub fn calculate_next_focused_index_single_item_list_test() {
  assert Some(0)
    == button_dropdown.calculate_next_focused_index(None, ArrowDown, 1)
  assert Some(0)
    == button_dropdown.calculate_next_focused_index(None, ArrowUp, 1)
  assert Some(0)
    == button_dropdown.calculate_next_focused_index(Some(0), ArrowDown, 1)
  assert Some(0)
    == button_dropdown.calculate_next_focused_index(Some(0), ArrowUp, 1)
}

pub fn deferred_focus_and_scroll_ignore_missing_elements_test() {
  assert run_before_paint(button_dropdown.focus_filter("picker"), []) == []
  assert run_before_paint(
      button_dropdown.scroll_to_focused_option("picker"),
      [],
    )
    == []
}

pub fn deferred_focus_and_scroll_ignore_hidden_dropdown_test() {
  // The input and highlighted option still exist in the hidden dropdown.
  let hidden = [
    #("#picker input", "filter"),
    #("#picker .dd-option-focused", "option"),
    #("#picker .dd-dropdown input", "filter"),
    #("#picker .dd-dropdown .dd-option-focused", "option"),
  ]

  assert run_before_paint(button_dropdown.focus_filter("picker"), hidden) == []
  assert run_before_paint(
      button_dropdown.scroll_to_focused_option("picker"),
      hidden,
    )
    == []
}

pub fn deferred_effects_use_the_current_rendered_elements_test() {
  let focus = button_dropdown.focus_filter("picker")
  let scroll = button_dropdown.scroll_to_focused_option("picker")
  let filter_selector = "#picker .dd-dropdown:not([hidden]) input"
  let focused_selector = "#picker .dd-dropdown:not([hidden]) .dd-option-focused"

  assert run_before_paint(focus, [#(filter_selector, "filter")])
    == [#("focus", "filter")]

  // The same scheduled effect can run against different render results.
  assert run_before_paint(scroll, [#(focused_selector, "first")])
    == [#("scroll", "first")]
  assert run_before_paint(scroll, [#(focused_selector, "second")])
    == [#("scroll", "second")]
  assert run_before_paint(scroll, []) == []
}

pub fn rendered_dropdown_marks_only_the_focused_option_test() {
  list.each([button_dropdown.Flat, button_dropdown.Grouped], fn(mode) {
    let dropdown =
      button_dropdown.ButtonDropdown(
        id: "picker",
        button: button_dropdown.Button(html.text("Select"), Nil),
        dropdown: button_dropdown.Dropdown(
          filter: "",
          options: [
            #("First", [
              button_dropdown.DropdownOption("1", html.text("One"), False, Nil),
            ]),
            #("Second", [
              button_dropdown.DropdownOption("2", html.text("Two"), True, Nil),
            ]),
          ],
          mode:,
          on_filter: fn(_) { Nil },
          on_keydown: fn(_) { Nil },
        ),
        show_dropdown: True,
      )

    let view = button_dropdown.view(dropdown)
    assert string.contains(element.to_string(view), "dd-dropdown")
    let assert [focused] =
      query.find_all(view, query.element(query.class("dd-option-focused")))
    assert query.matches(focused, query.text("Two"))
  })
}

/// Runs Lustre's before-paint callbacks with a document that represents the
/// matching elements at the time of execution. Records focus and scroll calls.
@external(javascript, "./button_dropdown_test_ffi.mjs", "runBeforePaint")
fn run_before_paint(
  effect: Effect(Nil),
  matches: List(#(String, String)),
) -> List(#(String, String))

/// Without a visual viewport the dropdown fits against window.innerHeight.
pub fn dropdown_fit_boundaries_test() {
  let focus = button_dropdown.focus_filter("picker")
  assert fit_menu(focus, 400, 328) == #(False, "320px")
  assert fit_menu(focus, 400, 327) == #(True, "320px")
  assert fit_menu(focus, 200, 200) == #(False, "192px")
  assert fit_menu(focus, 70, 50) == #(True, "96px")
  assert fit_menu(focus, 30, 120) == #(False, "112px")
}

@external(javascript, "./button_dropdown_test_ffi.mjs", "fitMenu")
fn fit_menu(effect: Effect(Nil), above: Int, below: Int) -> #(Bool, String)
