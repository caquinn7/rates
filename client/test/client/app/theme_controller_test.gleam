//// Exercise the theme menu and application rerenders in a running client.

import client/support/app_fixture
import client/support/browser_fixture
import client/support/dom_fixture
import client/support/rate_fixture.{rate}
import gleam/javascript/promise.{type Promise}
import gleam/option.{Some}

const trigger = "#theme-trigger"

const amount = "#amount-input-converter-1-left"

const calculated = "#amount-input-converter-1-right"

pub fn theme_selection_test() -> Promise(Nil) {
  dom_fixture.run("../app/theme_controller_test.mjs", "theme_selection")
}

pub fn theme_selection() -> Promise(Nil) {
  use _ <- promise.await(dom_fixture.connect(app_fixture.page_data()))
  assert_theme("System", "")
  assert dom_fixture.texts("#theme-menu button") == ["System", "Light", "Dark"]
  let writes = browser_fixture.url_write_count()
  let url = browser_fixture.page_url()
  let sent = browser_fixture.sent_messages()
  use _ <- promise.await(choose("light"))
  assert_theme("Light", "light")
  use _ <- promise.await(dom_fixture.advance(1000))
  assert_theme("Light", "light")
  use _ <- promise.await(dom_fixture.receive(
    "converter-1",
    app_fixture.quote(1, 2781, Some(rate(2.0))),
  ))
  assert_theme("Light", "light")
  dom_fixture.click(".quote button")
  dom_fixture.focus(amount)
  dom_fixture.input(amount, "25.000")
  use _ <- promise.await(dom_fixture.flush())
  // Commit the draft before comparing values across menu focus changes.
  dom_fixture.blur(amount)
  use _ <- promise.await(dom_fixture.flush())
  let previous = dom_fixture.value(calculated)
  assert previous == "50"
  assert dom_fixture.texts(".quote button") == ["1 USD ≈ 0.5 BTC"]
  assert stored_theme() == "light"
  use _ <- promise.await(choose("dark"))
  assert_theme("Dark", "business")
  assert stored_theme() == "dark"
  use _ <- promise.await(choose("system"))
  assert_theme("System", "")
  assert stored_theme() == ""
  assert dom_fixture.value(amount) == "25.000"
  assert dom_fixture.value(calculated) == previous
  assert dom_fixture.texts(".quote button") == ["1 USD ≈ 0.5 BTC"]
  assert browser_fixture.url_write_count() == writes
  assert browser_fixture.page_url() == url
  assert browser_fixture.sent_messages() == sent
  promise.resolve(Nil)
}

pub fn theme_navigation_test() {
  dom_fixture.run("../app/theme_controller_test.mjs", "theme_navigation")
}

pub fn theme_navigation() {
  use _ <- promise.await(dom_fixture.start(app_fixture.page_data()))
  let currency = "#currency-selector-converter-1-left > button"
  use _ <- promise.await(click(currency))
  assert dom_fixture.visible_selectors() != []
  use _ <- promise.await(click(trigger))
  assert dom_fixture.visible_selectors() == []
  assert dom_fixture.attribute(trigger, "aria-expanded") == "true"
  assert dom_fixture.matches("#theme-system", ":focus")
  use _ <- promise.await(press("ArrowUp", "#theme-dark"))
  use _ <- promise.await(press("ArrowDown", "#theme-system"))
  use _ <- promise.await(press("End", "#theme-dark"))
  use _ <- promise.await(press("Home", "#theme-system"))
  use _ <- promise.await(press("ArrowDown", "#theme-light"))
  use _ <- promise.await(press("Escape", trigger))
  assert_theme("System", "")
  use _ <- promise.await(click(trigger))
  use _ <- promise.await(click("#outside"))
  assert_theme("System", "")
  use _ <- promise.await(click(trigger))
  dom_fixture.focus(currency)
  use _ <- promise.await(dom_fixture.flush())
  assert_theme("System", "")
  assert dom_fixture.matches(currency, ":focus")
  use _ <- promise.await(click(trigger))
  use _ <- promise.await(click(currency))
  assert_theme("System", "")
  assert dom_fixture.visible_selectors() != []
  promise.resolve(Nil)
}

fn press(key: String, destination: String) {
  dom_fixture.keydown(":focus", key)
  use _ <- promise.await(dom_fixture.flush())
  assert dom_fixture.matches(destination, ":focus")
  promise.resolve(Nil)
}

pub fn invalid_theme_test() {
  dom_fixture.run("../app/theme_controller_test.mjs", "invalid_theme")
}

pub fn invalid_theme() {
  set_initial_theme("unknown")
  use _ <- promise.await(dom_fixture.start(app_fixture.page_data()))
  assert dom_fixture.attribute(trigger, "aria-label") == "Theme: System"
  promise.resolve(Nil)
}

pub fn restored_theme_test() {
  dom_fixture.run("../app/theme_controller_test.mjs", "restored_theme")
}

pub fn restored_theme() {
  set_initial_theme("business")
  use _ <- promise.await(dom_fixture.start(app_fixture.page_data()))
  assert_theme("Dark", "business")
  use _ <- promise.await(choose("dark"))
  assert_theme("Dark", "business")
  promise.resolve(Nil)
}

pub fn unavailable_storage_test() {
  dom_fixture.run("../app/theme_controller_test.mjs", "unavailable_storage")
}

pub fn unavailable_storage() {
  block_storage()
  use _ <- promise.await(dom_fixture.start(app_fixture.page_data()))
  assert_theme("System", "")
  use _ <- promise.await(choose("light"))
  assert_theme("Light", "light")
  use _ <- promise.await(choose("system"))
  assert_theme("System", "")
  promise.resolve(Nil)
}

fn assert_theme(name: String, palette: String) {
  assert dom_fixture.attribute("html", "data-theme") == palette
  assert dom_fixture.attribute(trigger, "aria-label") == "Theme: " <> name
  assert dom_fixture.attribute(trigger, "title") == "Theme: " <> name
  assert dom_fixture.attribute(trigger, "aria-expanded") == "false"
  assert dom_fixture.matches("#theme-menu", "[hidden]")
  let selected = "#theme-menu [role=menuitemradio][aria-checked=true]"
  assert dom_fixture.texts(selected) == [name]
  assert dom_fixture.matches(selected, ":has(svg + svg)")
  assert dom_fixture.attribute(trigger <> " path", "d")
    == dom_fixture.attribute(selected <> " path", "d")
}

fn click(selector: String) {
  dom_fixture.click(selector)
  dom_fixture.flush()
}

fn choose(option: String) {
  use _ <- promise.await(click(trigger))
  assert dom_fixture.matches("#theme-menu [aria-checked=true]", ":focus")
  use _ <- promise.await(click("#theme-" <> option))
  assert dom_fixture.matches(trigger, ":focus")
  promise.resolve(Nil)
}

@external(javascript, "./theme_controller_test_ffi.mjs", "storedTheme")
fn stored_theme() -> String

@external(javascript, "./theme_controller_test_ffi.mjs", "setInitialTheme")
fn set_initial_theme(palette: String) -> Nil

@external(javascript, "./theme_controller_test_ffi.mjs", "blockStorage")
fn block_storage() -> Nil
