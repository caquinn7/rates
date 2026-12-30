//// Drive the clock installed by client.main through the simulated browser.

import client/support/app_fixture
import client/support/browser_fixture
import client/support/dom_fixture
import client/support/rate_fixture.{rate}
import gleam/javascript/promise.{type Promise}
import gleam/option.{Some}
import shared/rates/rate_response.{RateResponse}
import shared/rates/source.{CoinMarketCap, Kraken}

const path = "../app/quote_clock_test.mjs"

const left = "#amount-input-converter-1-left"

const right = "#amount-input-converter-1-right"

fn start() -> Promise(Nil) {
  browser_fixture.advance_time(60_000)
  use _ <- promise.await(dom_fixture.connect(app_fixture.page_data()))
  dom_fixture.receive(
    "converter-1",
    RateResponse(1, 2781, Some(rate(2.0)), Kraken, 60_000),
  )
}

pub fn ticks_preserve_edits_test() -> Promise(Nil) {
  dom_fixture.run(path, "ticks_preserve_edits")
}

pub fn ticks_preserve_edits() -> Promise(Nil) {
  use _ <- promise.await(start())
  use _ <- promise.await(dom_fixture.receive(
    "converter-2",
    RateResponse(1027, 2781, Some(rate(3.0)), CoinMarketCap, 1000),
  ))
  dom_fixture.click(".quote button")
  use _ <- promise.await(dom_fixture.flush())
  let writes = browser_fixture.url_write_count()
  let sent = browser_fixture.sent_messages()
  let calculated = dom_fixture.value(right)
  use _ <- promise.await(dom_fixture.advance(999))
  assert dom_fixture.texts(".provider")
    == ["Kraken · just now", "CoinMarketCap · 59s ago"]
  dom_fixture.focus(left)
  dom_fixture.input(left, "1.2300")
  use _ <- promise.await(dom_fixture.flush())
  use _ <- promise.await(dom_fixture.advance(1))
  assert dom_fixture.texts(".provider")
    == ["Kraken · 1s ago", "CoinMarketCap · 1m ago"]
  assert dom_fixture.matches(left, ":focus")
  assert dom_fixture.value(left) == "1.2300"
  assert dom_fixture.value(right) == calculated
  assert dom_fixture.texts(".quote button")
    == ["1 USD ≈ 0.5 BTC", "1 ETH ≈ 3 USD"]
  assert browser_fixture.url_write_count() == writes
  assert browser_fixture.sent_messages() == sent
  use _ <- promise.await(dom_fixture.advance(1000))
  assert dom_fixture.texts(".provider")
    == ["Kraken · 2s ago", "CoinMarketCap · 1m ago"]
  promise.resolve(Nil)
}

pub fn equal_price_refresh_test() -> Promise(Nil) {
  dom_fixture.run(path, "equal_price_refresh")
}

pub fn equal_price_refresh() -> Promise(Nil) {
  use _ <- promise.await(start())
  use _ <- promise.await(dom_fixture.receive(
    "converter-1",
    RateResponse(1, 2781, Some(rate(4.0)), Kraken, 60_000),
  ))
  use _ <- promise.await(dom_fixture.advance(4000))
  assert dom_fixture.texts(".provider") == ["Kraken · 4s ago"]
  use _ <- promise.await(dom_fixture.receive(
    "converter-1",
    RateResponse(1, 2781, Some(rate(4.0)), Kraken, 64_000),
  ))
  assert dom_fixture.texts(".provider") == ["Kraken · just now"]
  use _ <- promise.await(dom_fixture.advance(1499))
  assert dom_fixture.texts(".direction") == ["↑"]
  use _ <- promise.await(dom_fixture.advance(1))
  assert dom_fixture.texts(".direction") == [""]
  use _ <- promise.await(dom_fixture.receive(
    "converter-1",
    RateResponse(1, 2781, Some(rate(4.0)), CoinMarketCap, 62_000),
  ))
  assert dom_fixture.texts(".provider") == ["CoinMarketCap · 3s ago"]
  promise.resolve(Nil)
}
