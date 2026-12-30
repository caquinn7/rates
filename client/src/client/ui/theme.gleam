//// Defines the available color schemes and renders the theme toggle.

import client/ui/icons
import lustre/attribute
import lustre/element.{type Element}
import lustre/element/html
import lustre/event

/// The application's color scheme, independent of the CSS palette.
pub type Theme {
  /// The default dark appearance.
  Dark
  /// The light appearance.
  Light
}

/// Shows the icon and label for the destination theme and passes the
/// selected theme to `on_change` when the user toggles the control.
pub fn controller(theme: Theme, on_change: fn(Theme) -> msg) -> Element(msg) {
  let action = case theme {
    Dark -> "Switch to light mode"
    Light -> "Switch to dark mode"
  }
  html.label([attribute.class("swap swap-rotate"), attribute.title(action)], [
    html.input([
      attribute.type_("checkbox"),
      attribute.attribute("aria-label", action),
      attribute.class("theme-controller"),
      attribute.value("light"),
      attribute.checked(theme == Light),
      event.on_check(fn(checked) {
        case checked {
          True -> on_change(Light)
          False -> on_change(Dark)
        }
      }),
    ]),
    icons.sun(),
    icons.moon(),
  ])
}
