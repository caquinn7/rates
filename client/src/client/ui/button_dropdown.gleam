import client/browser/document
import client/browser/element as browser_element
import client/browser/window
import client/ui/icons
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/pair
import gleam/result
import lustre/attribute
import lustre/effect.{type Effect}
import lustre/element.{type Element}
import lustre/element/html
import lustre/element/keyed
import lustre/element/svg
import lustre/event

/// Configuration for a button with a filterable dropdown of options.
pub type ButtonDropdown(msg) {
  ButtonDropdown(
    /// The DOM ID of the wrapper containing the button and dropdown.
    id: String,
    /// The trigger button's configuration.
    button: Button(msg),
    /// The dropdown's content and event handlers.
    dropdown: Dropdown(msg),
    /// Whether the dropdown is visible.
    show_dropdown: Bool,
  )
}

/// Configuration for the button that triggers the dropdown.
pub type Button(msg) {
  Button(
    /// The content displayed on the button.
    content: Element(msg),
    /// The message dispatched when the button is clicked.
    on_click: msg,
  )
}

/// Configuration for the dropdown's filter input and selectable options.
pub type Dropdown(msg) {
  Dropdown(
    /// The current text in the filter input.
    filter: String,
    /// Ordered pairs of group titles and their option lists.
    options: List(#(String, List(DropdownOption(msg)))),
    /// How the option groups are displayed.
    mode: DropdownMode,
    /// Creates a message from the updated filter text.
    on_filter: fn(String) -> msg,
    /// Creates a message from a navigation key pressed in the filter.
    on_keydown: fn(NavKey) -> msg,
  )
}

/// A selectable option in the dropdown.
pub type DropdownOption(msg) {
  DropdownOption(
    /// The option's identifier, used as its rendering key.
    key: String,
    /// The content displayed for the option.
    display: Element(msg),
    /// Whether the option is highlighted for keyboard navigation.
    is_focused: Bool,
    /// The message dispatched when the option is clicked.
    on_click: msg,
  )
}

/// Determines how the dropdown renders its option groups.
pub type DropdownMode {
  /// Displays non-empty groups with their headings.
  Grouped
  /// Displays all options in a single list without group headings.
  Flat
}

/// Keyboard inputs relevant to navigating and selecting dropdown options.
pub type NavKey {
  /// The up arrow key, used to move focus to the previous option.
  ArrowUp
  /// The down arrow key, used to move focus to the next option.
  ArrowDown
  /// The Enter key, used to confirm the focused option.
  Enter
  /// The Escape key, used to close the dropdown and return focus to its button.
  Escape
  /// Any other key.
  Other
}

/// Calculates the next zero-based focused option index for a navigation key.
/// Arrow keys wrap at either end. When no option is focused, `ArrowDown` moves
/// to the first option and `ArrowUp` moves to the last. Other keys preserve
/// the current focus.
///
/// Returns `None` when there are no options.
pub fn calculate_next_focused_index(
  current_index: Option(Int),
  key: NavKey,
  option_count: Int,
) -> Option(Int) {
  use <- bool.guard(option_count == 0, None)

  current_index
  |> option.map(fn(index) {
    case key {
      ArrowDown -> { index + 1 } % option_count
      ArrowUp -> { index - 1 + option_count } % option_count
      _ -> index
    }
  })
  |> option.or(case key {
    ArrowDown -> Some(0)
    ArrowUp -> Some(option_count - 1)
    _ -> None
  })
}

/// Focuses the dropdown's trigger button after rendering and before paint.
/// Does nothing if the wrapper with the given ID or its button is missing.
pub fn focus_button(id: String) -> Effect(msg) {
  effect.before_paint(fn(_, _) {
    case document.query_selector("#" <> id <> " > button") {
      Ok(trigger) -> browser_element.focus(trigger)
      Error(_) -> Nil
    }
  })
}

/// Focuses the filter during the opening gesture on touch devices and
/// after rendering on other devices.
pub fn focus_filter(id: String) -> Effect(msg) {
  let focus_effect =
    effect.from(fn(_) {
      use <- bool.guard(!window.supports_touch(), Nil)
      case document.query_selector("#" <> id <> " .dd-dropdown input") {
        Ok(input) -> browser_element.reveal_and_focus_filter(input)
        Error(Nil) -> Nil
      }
    })
  effect.batch([
    focus_effect,
    with_visible_dropdown_element(id, "input", browser_element.focus_filter),
  ])
}

/// Scrolls to the option that is focused after rendering and before paint.
/// Does nothing if the dropdown is hidden or there is no focused option.
pub fn scroll_to_focused_option(id: String) -> Effect(msg) {
  with_visible_dropdown_element(
    id,
    ".dd-option-focused",
    browser_element.scroll_into_view,
  )
}

fn with_visible_dropdown_element(
  id: String,
  selector: String,
  action: fn(browser_element.Element) -> Nil,
) -> Effect(msg) {
  effect.before_paint(fn(_, _) {
    case
      document.query_selector(
        "#" <> id <> " .dd-dropdown:not([hidden]) " <> selector,
      )
    {
      Ok(element) -> action(element)
      Error(Nil) -> Nil
    }
  })
}

/// Returns whether the element is the dropdown root or a descendant of it.
/// Returns `Error(Nil)` if the dropdown cannot be found in the DOM.
pub fn contains(
  id: String,
  element: browser_element.Element,
) -> Result(Bool, Nil) {
  id
  |> document.get_element_by_id
  |> result.map(browser_element.contains(_, element))
}

/// Renders the button and filterable dropdown using the supplied configuration
/// and event handlers. The dropdown stays in the DOM and is hidden when
/// `show_dropdown` is `False`.
pub fn view(button_dropdown: ButtonDropdown(msg)) -> Element(msg) {
  html.div([attribute.class("selector"), attribute.id(button_dropdown.id)], [
    button(button_dropdown.button, button_dropdown.show_dropdown),
    dropdown(button_dropdown.dropdown, button_dropdown.show_dropdown),
  ])
}

fn button(button: Button(msg), visible: Bool) -> Element(msg) {
  html.button(
    [
      attribute.class("picker"),
      attribute.attribute("aria-expanded", case visible {
        True -> "true"
        False -> "false"
      }),
      event.on_click(button.on_click),
    ],
    [
      button.content,
      svg.svg(
        [
          attribute.attribute("viewBox", "0 0 20 20"),
          attribute.attribute("xmlns", "http://www.w3.org/2000/svg"),
          attribute.class("size-4 shrink-0 fill-current"),
        ],
        [
          svg.path([
            attribute.attribute(
              "d",
              "M5.293 7.293a1 1 0 011.414 0L10 10.586l3.293-3.293a1 1 0 111.414 1.414l-4 4a1 1 0 01-1.414 0l-4-4a1 1 0 010-1.414z",
            ),
          ]),
        ],
      ),
    ],
  )
}

fn dropdown(dropdown: Dropdown(msg), visible: Bool) -> Element(msg) {
  let filter_elem =
    filter_input(dropdown.filter, dropdown.on_filter, dropdown.on_keydown)

  let options_elem = case dropdown.mode {
    Flat ->
      dropdown.options
      |> list.flat_map(pair.second)
      |> options_container

    Grouped ->
      dropdown.options
      |> list.filter(fn(group) { !list.is_empty(pair.second(group)) })
      |> list.map(option_group)
      |> element.fragment
  }

  html.div(
    [
      attribute.class("dd-dropdown"),
      attribute.hidden(!visible),
    ],
    [filter_elem, options_elem],
  )
}

fn filter_input(
  value: String,
  on_input: fn(String) -> msg,
  on_keydown: fn(NavKey) -> msg,
) -> Element(msg) {
  html.div([attribute.class("relative")], [
    html.input([
      attribute.type_("text"),
      attribute.attribute("aria-label", "Search currencies"),
      attribute.placeholder("Search currencies"),
      attribute.class(
        "w-full p-2 pl-8 border-b focus:outline-none bg-base-100 text-base-content",
      ),
      attribute.value(value),
      event.on_input(on_input),
      event.on_keydown(fn(key) { on_keydown(parse_nav_key(key)) }),
    ]),
    icons.search_icon(),
  ])
}

fn parse_nav_key(key: String) -> NavKey {
  case key {
    "ArrowUp" -> ArrowUp
    "ArrowDown" -> ArrowDown
    "Enter" -> Enter
    "Escape" -> Escape
    _ -> Other
  }
}

fn option_group(group: #(String, List(DropdownOption(msg)))) -> Element(msg) {
  let #(title, options) = group

  let group_title_div =
    html.div([attribute.class("px-3 py-1 text-xs")], [
      html.text(title),
    ])

  html.div([], [group_title_div, options_container(options)])
}

fn options_container(options: List(DropdownOption(msg))) -> Element(msg) {
  keyed.div(
    [attribute.class("options-container")],
    list.map(options, fn(opt) { #(opt.key, option(opt)) }),
  )
}

fn option(option: DropdownOption(msg)) -> Element(msg) {
  html.div(
    [
      attribute.attribute("data-option-id", option.key),
      attribute.class("dd-option"),
      case option.is_focused {
        True -> attribute.class("dd-option-focused")
        False -> attribute.none()
      },
      event.on_click(option.on_click),
    ],
    [option.display],
  )
}
