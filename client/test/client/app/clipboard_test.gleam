//// Exercise rendered copy controls through the browser clipboard and timers.

import client/support/app_fixture
import client/support/browser_fixture
import client/support/dom_fixture
import client/support/rate_fixture.{rate}
import gleam/javascript/promise.{type Promise}
import gleam/option.{None, Some}
import shared/converter_state.{ConverterState}
import shared/page_data.{PageData}

const left = "#amount-input-converter-1-left"

const right = "#amount-input-converter-1-right"

const copy_left =
  ".amount-field:has(#amount-input-converter-1-left) .copy-amount"

const copy_right =
  ".amount-field:has(#amount-input-converter-1-right) .copy-amount"

const second_right =
  ".amount-field:has(#amount-input-converter-2-right) .copy-amount"

const link = ".copy-link"

const path = "../app/clipboard_test.mjs"

fn start() -> Promise(Nil) {
  use _ <- promise.await(dom_fixture.connect(
    PageData(..app_fixture.page_data(), converters: [
      ConverterState(1, 2781, 10.0),
      ConverterState(1027, 2781, 20.0),
    ]),
  ))
  use _ <- promise.await(dom_fixture.receive(
    "converter-1",
    app_fixture.quote(1, 2781, Some(rate(0.5))),
  ))
  dom_fixture.receive(
    "converter-2",
    app_fixture.quote(1027, 2781, Some(rate(3.0))),
  )
}

fn click(selector: String) {
  dom_fixture.click(selector)
  dom_fixture.flush()
}

fn feedback(selector: String) {
  dom_fixture.texts(selector <> " [role=status]")
}

pub fn copy_values_test() -> Promise(Nil) {
  dom_fixture.run(path, "copy_values")
}

pub fn copy_values() -> Promise(Nil) {
  use _ <- promise.await(start())
  dom_fixture.focus(left)
  dom_fixture.input(left, "12345.6700")
  use _ <- promise.await(dom_fixture.flush())
  assert dom_fixture.value(right) == "5"
  use _ <- promise.await(click(copy_left))
  assert browser_fixture.copied_text() == "12345.6700"
  dom_fixture.blur(left)
  use _ <- promise.await(dom_fixture.flush())
  assert dom_fixture.value(left) == "12,345.6700"
  assert dom_fixture.value(right) == "6,172.84"
  use _ <- promise.await(click(copy_left))
  use _ <- promise.await(click(copy_right))
  use _ <- promise.await(click(second_right))
  assert browser_fixture.clipboard_writes()
    == [
      #(1, "12345.6700"),
      #(2, "12345.6700"),
      #(3, "6172.84"),
      #(4, "60"),
    ]
  promise.resolve(Nil)
}

pub fn unavailable_values_test() -> Promise(Nil) {
  dom_fixture.run(path, "unavailable_values")
}

pub fn unavailable_values() -> Promise(Nil) {
  use _ <- promise.await(start())
  dom_fixture.focus(right)
  dom_fixture.input(right, "")
  use _ <- promise.await(dom_fixture.flush())
  assert_disabled(copy_right)
  dom_fixture.input(right, "oops")
  use _ <- promise.await(dom_fixture.flush())
  assert_disabled(copy_right)
  dom_fixture.input(right, "1.0e308")
  dom_fixture.blur(right)
  use _ <- promise.await(dom_fixture.flush())
  assert dom_fixture.value(left) == "amount too large"
  assert_disabled(copy_left)
  assert_disabled(link)
  use _ <- promise.await(dom_fixture.receive(
    "converter-1",
    app_fixture.quote(1, 2781, None),
  ))
  assert dom_fixture.value(left) == "price not tracked"
  assert_disabled(copy_left)
  use _ <- promise.await(dom_fixture.flush())
  assert browser_fixture.clipboard_writes() == []
  promise.resolve(Nil)
}

fn assert_disabled(selector: String) {
  assert dom_fixture.disabled(selector)
  dom_fixture.click(selector)
}

pub fn copy_link_and_feedback_test() -> Promise(Nil) {
  dom_fixture.run(path, "copy_link_and_feedback")
}

pub fn copy_link_and_feedback() -> Promise(Nil) {
  use _ <- promise.await(start())
  let url = browser_fixture.page_url()
  let writes = browser_fixture.url_write_count()
  let state = browser_fixture.history_state()
  dom_fixture.focus(right)
  dom_fixture.input(right, "25")
  use _ <- promise.await(dom_fixture.flush())
  use _ <- promise.await(click(link))
  assert browser_fixture.copied_text()
    == "https://rates.test/?state=v1%3A1-2781-50%3B1027-2781-20"
  assert browser_fixture.page_url() == url
  assert browser_fixture.history_state() == state
  assert browser_fixture.url_write_count() == writes
  use _ <- promise.await(click(second_right))
  assert feedback(link) == [""]
  browser_fixture.finish_copy(1, True)
  browser_fixture.finish_copy(2, False)
  use _ <- promise.await(dom_fixture.flush())
  assert feedback(link) == ["Copied"]
  assert feedback(second_right) == ["Copy failed"]
  assert feedback(copy_right) == [""]
  use _ <- promise.await(dom_fixture.advance(1499))
  assert feedback(link) == ["Copied"]
  assert feedback(second_right) == ["Copy failed"]
  use _ <- promise.await(dom_fixture.advance(1))
  assert feedback(link) == [""]
  assert feedback(second_right) == [""]
  promise.resolve(Nil)
}

pub fn overlapping_writes_test() -> Promise(Nil) {
  dom_fixture.run(path, "overlapping_writes")
}

pub fn overlapping_writes() -> Promise(Nil) {
  use _ <- promise.await(start())
  use _ <- promise.await(click(copy_left))
  browser_fixture.finish_copy(1, False)
  use _ <- promise.await(dom_fixture.flush())
  assert feedback(copy_left) == ["Copy failed"]
  use _ <- promise.await(dom_fixture.advance(500))
  use _ <- promise.await(click(copy_left))
  use _ <- promise.await(click(copy_left))
  browser_fixture.finish_copy(3, True)
  use _ <- promise.await(dom_fixture.flush())
  browser_fixture.finish_copy(2, False)
  use _ <- promise.await(dom_fixture.flush())
  assert feedback(copy_left) == ["Copied"]
  assert feedback(copy_right) == [""]
  use _ <- promise.await(dom_fixture.advance(1000))
  assert feedback(copy_left) == ["Copied"]
  use _ <- promise.await(dom_fixture.advance(500))
  assert feedback(copy_left) == [""]
  promise.resolve(Nil)
}
