//// Appearance preference and keyboard-accessible theme menu.

import client/browser/document
import client/browser/element as browser_element
import client/browser/window
import client/ui/icons
import gleam/dynamic/decode
import gleam/string
import lustre/attribute
import lustre/effect.{type Effect}
import lustre/element.{type Element}
import lustre/element/html
import lustre/event

/// How the page chooses its palette.
pub type Preference {
  /// Follow the device appearance, including live changes.
  System
  /// Always use Business Light.
  Light
  /// Always use Business Dark.
  Dark
}

/// State of the header theme selector.
pub type State {
  /// The current selection and menu visibility.
  State(
    /// The user's choice, independent of the effective system colors.
    preference: Preference,
    /// Whether the options are visible.
    is_open: Bool,
  )
}

/// Interactions with the appearance menu.
pub type Msg {
  /// Activate the trigger.
  Toggle
  /// Move keyboard focus without selecting an option.
  Focus(Preference)
  /// Apply a preference and return focus to the trigger.
  Select(Preference)
  /// Close the menu with Escape.
  Escape
  /// Keep focus inside the open menu until the click is delivered.
  KeepFocus
  /// Close without stealing focus from another control.
  Dismiss
}

/// Restores the saved choice with the menu closed.
pub fn new() -> State {
  State(parse_preference(window.read_theme()), False)
}

/// Unknown values follow the system appearance.
pub fn parse_preference(value: String) -> Preference {
  case value {
    "dark" -> Dark
    "light" -> Light
    _ -> System
  }
}

/// Returns the browser preference identifier.
pub fn preference_to_string(preference: Preference) -> String {
  case preference {
    System -> "system"
    Light -> "light"
    Dark -> "dark"
  }
}

/// Tests whether a click belongs to either the trigger or its menu.
pub fn contains(target: browser_element.Element) -> Bool {
  case document.get_element_by_id("theme-picker") {
    Ok(root) -> browser_element.contains(root, target)
    Error(_) -> False
  }
}

/// Updates the menu and moves focus after the DOM has been patched.
pub fn update(state: State, msg: Msg) -> #(State, Effect(Msg)) {
  let closed = State(..state, is_open: False)
  case msg {
    Toggle if state.is_open -> #(closed, focus("theme-trigger"))
    Toggle -> update(state, Focus(state.preference))
    Focus(option) -> #(
      State(..state, is_open: True),
      focus("theme-" <> preference_to_string(option)),
    )
    KeepFocus -> #(state, effect.none())
    Dismiss -> #(closed, effect.none())
    Escape -> #(closed, focus("theme-trigger"))
    Select(option) -> {
      case option != state.preference {
        True -> window.apply_theme(preference_to_string(option))
        False -> Nil
      }
      #(State(option, False), focus("theme-trigger"))
    }
  }
}

fn focus(id: String) -> Effect(Msg) {
  effect.before_paint(fn(_, _) {
    case document.get_element_by_id(id) {
      Ok(target) -> browser_element.focus(target)
      Error(_) -> Nil
    }
  })
}

/// Displays the selected preference and a menu of mutually exclusive choices.
pub fn view(state: State) -> Element(Msg) {
  let selected = state.preference
  let label = "Theme: " <> string.capitalise(preference_to_string(selected))
  html.div(
    [
      attribute.id("theme-picker"),
      // Some browsers blur a focused item before delivering a button click.
      case state.is_open {
        True -> event.on_mouse_down(KeepFocus) |> event.prevent_default
        False -> attribute.none()
      },
      event.on("focusout", {
        use target <- decode.field("relatedTarget", decode.dynamic)
        case browser_element.cast(target) {
          Ok(node) ->
            case contains(node) {
              True -> decode.failure(Dismiss, "external focus target")
              False -> decode.success(Dismiss)
            }
          Error(_) -> decode.success(Dismiss)
        }
      }),
    ],
    [
      html.button(
        [
          attribute.type_("button"),
          attribute.id("theme-trigger"),
          attribute.title(label),
          attribute.aria_label(label),
          attribute.aria_haspopup("menu"),
          attribute.aria_controls("theme-menu"),
          attribute.aria_expanded(state.is_open),
          event.on_click(Toggle),
          navigation(selected, selected),
        ],
        [icon(selected)],
      ),
      html.div(
        [
          attribute.id("theme-menu"),
          attribute.role("menu"),
          attribute.aria_label("Theme"),
          attribute.hidden(!state.is_open),
        ],
        [
          item(selected, System, Dark, Light),
          item(selected, Light, System, Dark),
          item(selected, Dark, Light, System),
        ],
      ),
    ],
  )
}

fn icon(option: Preference) {
  case option {
    System -> icons.monitor()
    Light -> icons.sun()
    Dark -> icons.moon()
  }
}

fn item(
  selected: Preference,
  option: Preference,
  previous: Preference,
  next: Preference,
) {
  let checked = selected == option
  html.button(
    [
      attribute.id("theme-" <> preference_to_string(option)),
      attribute.type_("button"),
      attribute.role("menuitemradio"),
      attribute.aria_checked(case checked {
        True -> "true"
        False -> "false"
      }),
      attribute.tabindex(-1),
      event.on_click(Select(option)),
      navigation(previous, next),
    ],
    [
      icon(option),
      html.text(string.capitalise(preference_to_string(option))),
      case checked {
        True -> icons.check()
        False -> element.none()
      },
    ],
  )
}

fn navigation(previous: Preference, next: Preference) {
  event.advanced("keydown", {
    use key <- decode.field("key", decode.string)
    let handled = fn(msg) { decode.success(event.handler(msg, True, False)) }
    case key {
      "ArrowDown" | "ArrowRight" -> handled(Focus(next))
      "ArrowUp" | "ArrowLeft" -> handled(Focus(previous))
      "Home" -> handled(Focus(System))
      "End" -> handled(Focus(Dark))
      "Escape" -> handled(Escape)
      // Native buttons handle Enter and Space. Leave Tab to the browser.
      _ ->
        decode.failure(event.handler(Dismiss, False, False), "navigation key")
    }
  })
}
