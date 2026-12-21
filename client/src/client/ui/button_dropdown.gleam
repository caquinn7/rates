import client/browser/document
import client/browser/element as browser_element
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
    /// The text displayed on the button.
    text: String,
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
    /// Creates a message from the key reported by a keydown event on the filter.
    on_keydown: fn(String) -> msg,
    /// Creates a message from the clicked option's value.
    on_option_click: fn(String) -> msg,
  )
}

/// A selectable option in the dropdown.
pub type DropdownOption(msg) {
  DropdownOption(
    /// The option's identifier, used as its rendering key and click value.
    value: String,
    /// The content displayed for the option.
    display: Element(msg),
    /// Whether the option is highlighted for keyboard navigation.
    is_focused: Bool,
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

/// Focuses the dropdown's filter input after rendering and before paint.
/// Does nothing if the dropdown or filter is missing or the dropdown is hidden.
pub fn focus_filter(id: String) -> Effect(msg) {
  with_visible_dropdown_element(id, "input", browser_element.focus)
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
  html.div([attribute.class("relative"), attribute.id(button_dropdown.id)], [
    button(button_dropdown.button),
    dropdown(button_dropdown.dropdown, button_dropdown.show_dropdown),
  ])
}

fn button(button: Button(msg)) -> Element(msg) {
  html.button(
    [
      attribute.class("inline-flex items-center px-3 py-3"),
      attribute.class(
        "w-full rounded-r-lg border-2 border-base-content cursor-pointer",
      ),
      attribute.class(
        "font-normal text-3xl text-left bg-base-content text-secondary-content",
      ),
      event.on_click(button.on_click),
    ],
    [
      html.text(button.text),
      svg.svg(
        [
          attribute.attribute("viewBox", "0 0 20 20"),
          attribute.attribute("xmlns", "http://www.w3.org/2000/svg"),
          attribute.class("ml-2 h-6 w-6 fill-current"),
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
      |> options_container(dropdown.on_option_click)

    Grouped ->
      dropdown.options
      |> list.filter(fn(group) { !list.is_empty(pair.second(group)) })
      |> list.map(option_group(_, dropdown.on_option_click))
      |> element.fragment
  }

  html.div(
    [
      attribute.class("dd-dropdown"),
      attribute.class(
        "absolute z-10 border rounded-lg shadow-lg bg-base-100 max-h-64 overflow-y-auto",
      ),
      attribute.class(
        "min-w-max left-1/2 transform -translate-x-1/2 w-auto translate-y-3",
      ),
      attribute.hidden(!visible),
    ],
    [filter_elem, options_elem],
  )
}

fn filter_input(
  value: String,
  on_input: fn(String) -> msg,
  on_keydown: fn(String) -> msg,
) -> Element(msg) {
  let search_icon =
    svg.svg(
      [
        attribute.class(
          "absolute left-2 top-1/2 -translate-y-1/2 h-4 w-4 pointer-events-none",
        ),
        attribute.attribute("xmlns", "http://www.w3.org/2000/svg"),
        attribute.attribute("fill", "none"),
        attribute.attribute("viewBox", "0 0 24 24"),
        attribute.attribute("stroke-width", "2"),
        attribute.attribute("stroke", "currentColor"),
      ],
      [
        svg.path([
          attribute.attribute("stroke-linecap", "round"),
          attribute.attribute("stroke-linejoin", "round"),
          attribute.attribute(
            "d",
            "M21 21l-4.35-4.35M11 18a7 7 0 1 1 0-14 7 7 0 0 1 0 14z",
          ),
        ]),
      ],
    )

  html.div([attribute.class("relative")], [
    html.input([
      attribute.type_("text"),
      attribute.class(
        "w-full p-2 pl-8 border-b focus:outline-none bg-base-100 text-base-content",
      ),
      attribute.value(value),
      event.on_input(on_input),
      event.on_keydown(on_keydown),
    ]),
    search_icon,
  ])
}

fn option_group(
  group: #(String, List(DropdownOption(msg))),
  on_option_click: fn(String) -> msg,
) -> Element(msg) {
  let #(title, options) = group

  let group_title_div =
    html.div([attribute.class("px-2 py-1 text-lg")], [
      html.text(title),
    ])

  html.div([], [group_title_div, options_container(options, on_option_click)])
}

fn options_container(
  options: List(DropdownOption(msg)),
  on_option_click: fn(String) -> msg,
) -> Element(msg) {
  keyed.div(
    [attribute.class("options-container")],
    list.map(options, fn(opt) {
      let child = option(opt, on_option_click)
      #(opt.value, child)
    }),
  )
}

fn option(
  option: DropdownOption(msg),
  on_click: fn(String) -> msg,
) -> Element(msg) {
  html.div(
    [
      attribute.class("dd-option px-6 py-1 cursor-pointer"),
      attribute.class("hover:bg-base-content hover:text-secondary-content"),
      case option.is_focused {
        True ->
          attribute.class(
            "dd-option-focused bg-base-content text-secondary-content",
          )
        False -> attribute.none()
      },
      event.on_click(on_click(option.value)),
    ],
    [option.display],
  )
}
