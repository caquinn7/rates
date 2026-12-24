import client/support/dom_fixture as dom
import client/ui/auto_resize_input.{type InputEvent, InputEvent, Selection}
import gleam/int
import gleam/javascript/promise.{type Promise}
import gleam/option.{type Option, None, Some}
import lustre
import lustre/attribute
import lustre/effect.{type Effect}
import lustre/element.{type Element}
import lustre/element/html

pub fn selection_restoration_checks_current_element_test() {
  let effect =
    auto_resize_input.restore_selection("amount", Selection("1234", 1, 3, 7))
  assert run(effect, "amount", "1234", "7", True, False) == True
  assert run(effect, "other", "1234", "7", True, False) == False
  assert run(effect, "amount", "1234", "8", True, False) == False
  assert run(effect, "amount", "1235", "7", True, False) == False
  assert run(effect, "amount", "1234", "7", False, False) == False
  assert run(effect, "amount", "1234", "7", True, True) == False
}

@external(javascript, "./auto_resize_input_test_ffi.mjs", "run")
fn run(
  effect: Effect(Nil),
  id: String,
  value: String,
  revision: String,
  focused: Bool,
  disabled: Bool,
) -> Bool

pub fn native_events_and_batched_selection_test() -> Promise(Nil) {
  dom.run("../ui/auto_resize_input_test.mjs", "native_amount_dom")
}

type Model {
  Model(
    disabled: Bool,
    selection: Option(auto_resize_input.Selection),
    event: String,
  )
}

type Msg {
  NativeEvent(String, InputEvent)
  Restore(auto_resize_input.Selection)
  Disable
}

fn init(_) -> #(Model, Effect(Msg)) {
  #(Model(False, None, ""), effect.none())
}

fn update(model: Model, msg: Msg) -> #(Model, Effect(Msg)) {
  case msg {
    NativeEvent(name, InputEvent(value, start, end)) -> #(
      Model(
        ..model,
        event: name
          <> ":"
          <> value
          <> ":"
          <> int.to_string(start)
          <> ":"
          <> int.to_string(end),
      ),
      effect.none(),
    )
    Restore(selection) -> #(
      Model(..model, selection: Some(selection)),
      auto_resize_input.restore_selection("amount", selection),
    )
    Disable -> #(Model(..model, disabled: True), effect.none())
  }
}

fn view(model: Model) -> Element(Msg) {
  html.div([], [
    auto_resize_input.view(
      auto_resize_input.AutoResizeInput(
        id: "amount",
        value: "1234",
        min_width: 184,
        disabled: model.disabled,
        border_color: Some("--color-success"),
        selection: model.selection,
        on_focus: NativeEvent("focus", _),
        on_change: NativeEvent("input", _),
        on_blur: NativeEvent("blur", _),
      ),
    ),
    html.span([attribute.id("observed-event")], [element.text(model.event)]),
  ])
}

pub fn native_amount_dom() -> Promise(Nil) {
  let assert Ok(runtime) =
    lustre.start(lustre.application(init, update, view), "#app", Nil)
  use _ <- promise.await(dom.flush())
  assert describe()
    == #(
      True,
      "1234",
      "184px",
      "var(--font-mono)",
      True,
      "var(--color-success)",
      False,
    )
  focus_with_selection(1, 3)
  use _ <- promise.await(dom.flush())
  assert observed_event() == "focus:1234:1:3"
  input_with_selection("12,34", 2, 4)
  use _ <- promise.await(dom.flush())
  assert observed_event() == "input:12,34:2:4"
  reset_and_record_selection()
  lustre.send(runtime, lustre.dispatch(Restore(Selection("1234", 0, 1, 1))))
  lustre.send(runtime, lustre.dispatch(Restore(Selection("1234", 2, 3, 2))))
  use _ <- promise.await(dom.flush())
  assert selection_revision() == "2"
  assert recorded_selections() == [#(2, 3)]
  blur()
  use _ <- promise.await(dom.flush())
  assert observed_event() == "blur:1234:2:3"
  lustre.send(runtime, lustre.dispatch(Disable))
  use _ <- promise.await(dom.flush())
  assert disabled_and_dimmed()
  input_with_selection("5678", 1, 1)
  use _ <- promise.map(dom.flush())
  assert observed_event() == "blur:1234:2:3"
}

@external(javascript, "./auto_resize_input_dom_test_ffi.mjs", "describe")
fn describe() -> #(Bool, String, String, String, Bool, String, Bool)

@external(javascript, "./auto_resize_input_dom_test_ffi.mjs", "focusWithSelection")
fn focus_with_selection(start: Int, end: Int) -> Nil

@external(javascript, "./auto_resize_input_dom_test_ffi.mjs", "inputWithSelection")
fn input_with_selection(value: String, start: Int, end: Int) -> Nil

@external(javascript, "./auto_resize_input_dom_test_ffi.mjs", "resetAndRecordSelection")
fn reset_and_record_selection() -> Nil

@external(javascript, "./auto_resize_input_dom_test_ffi.mjs", "recordedSelections")
fn recorded_selections() -> List(#(Int, Int))

@external(javascript, "./auto_resize_input_dom_test_ffi.mjs", "selectionRevision")
fn selection_revision() -> String

@external(javascript, "./auto_resize_input_dom_test_ffi.mjs", "observedEvent")
fn observed_event() -> String

@external(javascript, "./auto_resize_input_dom_test_ffi.mjs", "blur")
fn blur() -> Nil

@external(javascript, "./auto_resize_input_dom_test_ffi.mjs", "disabledAndDimmed")
fn disabled_and_dimmed() -> Bool
