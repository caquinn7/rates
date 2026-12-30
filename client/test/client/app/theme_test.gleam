//// Exercise the theme checkbox and application rerenders in a running client.

import client/support/app_fixture
import client/support/browser_fixture
import client/support/dom_fixture
import client/support/rate_fixture.{rate}
import gleam/javascript/promise.{type Promise}
import gleam/option.{Some}

const toggle = "input.theme-controller"

const amount = "#amount-input-converter-1-left"

const calculated = "#amount-input-converter-1-right"

pub fn theme_toggle_test() -> Promise(Nil) {
  dom_fixture.run("../app/theme_test.mjs", "theme_toggle")
}

pub fn theme_toggle() -> Promise(Nil) {
  use _ <- promise.await(dom_fixture.connect(app_fixture.page_data()))
  assert_theme(False, "Switch to light mode")
  assert dom_fixture.value(toggle) == "light"
  let writes = browser_fixture.url_write_count()
  let url = browser_fixture.page_url()
  let sent = browser_fixture.sent_messages()
  dom_fixture.click(toggle)
  use _ <- promise.await(dom_fixture.flush())
  assert_theme(True, "Switch to dark mode")
  use _ <- promise.await(dom_fixture.advance(1000))
  assert_theme(True, "Switch to dark mode")
  use _ <- promise.await(dom_fixture.receive(
    "converter-1",
    app_fixture.quote(1, 2781, Some(rate(2.0))),
  ))
  assert_theme(True, "Switch to dark mode")
  dom_fixture.click(".quote button")
  dom_fixture.focus(amount)
  dom_fixture.input(amount, "25.000")
  use _ <- promise.await(dom_fixture.flush())
  let previous = dom_fixture.value(calculated)
  assert dom_fixture.texts(".quote button") == ["1 USD ≈ 0.5 BTC"]
  dom_fixture.click(toggle)
  use _ <- promise.await(dom_fixture.flush())
  assert_theme(False, "Switch to light mode")
  assert dom_fixture.value(amount) == "25.000"
  assert dom_fixture.value(calculated) == previous
  assert dom_fixture.texts(".quote button") == ["1 USD ≈ 0.5 BTC"]
  assert browser_fixture.url_write_count() == writes
  assert browser_fixture.page_url() == url
  assert browser_fixture.sent_messages() == sent
  promise.resolve(Nil)
}

fn assert_theme(light: Bool, action: String) {
  assert dom_fixture.checked(toggle) == light
  assert dom_fixture.attribute(toggle, "aria-label") == action
  assert dom_fixture.attribute("label:has(.theme-controller)", "title")
    == action
}
