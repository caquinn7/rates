//// Tests that each copy button displays its own feedback and ignores
//// results and timers from earlier attempts.

import client/ui/clipboard.{Clear, Copy, Finished}
import gleam/option.{Some}
import gleam/string
import lustre/element

pub fn clipboard_feedback_is_independent_and_revision_checked_test() {
  let #(clipboard, _) = clipboard.update(clipboard.new(), Copy("left", "1"))
  let #(clipboard, _) = clipboard.update(clipboard, Finished("left", 1, True))
  let #(clipboard, _) = clipboard.update(clipboard, Copy("link", "url"))
  let #(clipboard, _) = clipboard.update(clipboard, Finished("link", 2, False))
  let render = fn(clipboard, key) {
    clipboard
    |> clipboard.button(key, "Copy", Some(Nil))
    |> element.to_string
  }
  assert string.contains(render(clipboard, "left"), "Copied")
  assert string.contains(render(clipboard, "link"), "Copy failed")
  let #(clipboard, _) = clipboard.update(clipboard, Copy("left", "2"))
  assert clipboard.update(clipboard, Clear("left", 1)).0 == clipboard
  assert clipboard.update(clipboard, Finished("left", 1, False)).0 == clipboard
  let #(clipboard, _) = clipboard.update(clipboard, Finished("left", 3, True))
  let #(clipboard, _) = clipboard.update(clipboard, Clear("left", 3))
  assert !string.contains(render(clipboard, "left"), "Copied")
  assert string.contains(render(clipboard, "link"), "Copy failed")
}
