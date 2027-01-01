import gleam/dynamic.{type Dynamic}

pub type Element

/// Returns the value as a DOM element, or `Error(Nil)` if it is not one.
@external(javascript, "./element_ffi.mjs", "cast")
pub fn cast(element: Dynamic) -> Result(Element, Nil)

/// Returns `True` if `element2` is `element1` itself or one of its descendants.
@external(javascript, "./element_ffi.mjs", "contains")
pub fn contains(element1: Element, element2: Element) -> Bool

/// Returns the combined text of all descendant text nodes, including hidden text.
@external(javascript, "./element_ffi.mjs", "textContent")
pub fn text_content(element: Element) -> String

/// Gives the element keyboard focus if it can receive focus.
@external(javascript, "./element_ffi.mjs", "focus")
pub fn focus(element: Element) -> Nil

/// Selects text from `start` up to but excluding `end`. Equal offsets place
/// the caret. Does nothing unless the input is focused, enabled, and still
/// contains `expected_value`.
@external(javascript, "./element_ffi.mjs", "setSelectionRange")
pub fn set_selection_range(
  element: Element,
  expected_value: String,
  start: Int,
  end: Int,
) -> Nil

/// Scrolls immediately to center the element vertically in its scroll container.
@external(javascript, "./element_ffi.mjs", "scrollIntoView")
pub fn scroll_into_view(element: Element) -> Nil

/// Returns the attribute's value, including an empty string if present,
/// or `Error(Nil)` if the attribute is absent.
@external(javascript, "./element_ffi.mjs", "getAttribute")
pub fn get_attribute(element: Element, name: String) -> Result(String, Nil)

/// Reveals and focuses the mounted filter synchronously.
/// Follow with `focus_filter` after rendering to reconcile visibility.
@external(javascript, "./element_ffi.mjs", "revealAndFocusFilter")
pub fn reveal_and_focus_filter(input: Element) -> Nil

/// Positions the dropdown above or below its trigger, scrolls it to the top,
/// and focuses the filter input. Adjusts the dropdown's position and maximum
/// height when the visual viewport resizes until the input loses focus.
@external(javascript, "./element_ffi.mjs", "focusFilter")
pub fn focus_filter(input: Element) -> Nil
