import client/network/currencies
import client/support/browser_fixture
import gleam/dynamic
import gleam/javascript/promise.{type Promise}
import gleam/option.{None, Some}
import gleam/uri
import lustre/effect
import rsvp
import shared/currency.{type Currency, Crypto, Fiat}

pub fn reserved_query_round_trip_test() -> Promise(Nil) {
  use <- browser_fixture.with_browser_async
  let symbol = "# & + % 雪"
  let response = dispatch(symbol)
  let assert [#(id, "GET", url)] = browser_fixture.requests()
  let assert Ok(parsed) = uri.parse(url)
  assert parsed.path == "/api/currencies"
  assert parsed.fragment == None
  let assert Some(query) = parsed.query
  assert uri.parse_query(query) == Ok([#("symbol", symbol)])
  browser_fixture.complete_request(id, 200, "application/json", "[]")
  use result <- promise.map(response)
  assert result == Ok([])
}

pub fn mixed_currency_response_test() -> Promise(Nil) {
  use <- browser_fixture.with_browser_async
  let response = dispatch("BTC")
  let assert [#(id, "GET", url)] = browser_fixture.requests()
  let assert Ok(parsed) = uri.parse(url)
  assert parsed.path == "/api/currencies"
  let assert Some(query) = parsed.query
  assert uri.parse_query(query) == Ok([#("symbol", "BTC")])
  browser_fixture.complete_request(
    id,
    200,
    "application/json; charset=utf-8",
    "[{\"type\":\"crypto\",\"id\":1,\"name\":\"Bitcoin\",\"symbol\":\"BTC\",\"rank\":1},{\"type\":\"fiat\",\"id\":2,\"name\":\"Dollar\",\"symbol\":\"USD\",\"sign\":\"$\"}]",
  )
  use result <- promise.map(response)
  assert result
    == Ok([Crypto(1, "Bitcoin", "BTC", Some(1)), Fiat(2, "Dollar", "USD", "$")])
}

pub fn http_error_test() -> Promise(Nil) {
  use <- browser_fixture.with_browser_async
  let response = dispatch("x")
  browser_fixture.complete_request(1, 503, "application/json", "{}")
  use result <- promise.map(response)
  let assert Error(rsvp.HttpError(response)) = result
  assert response.status == 503
}

pub fn network_error_test() -> Promise(Nil) {
  use <- browser_fixture.with_browser_async
  let response = dispatch("x")
  browser_fixture.reject_request(1)
  use result <- promise.map(response)
  assert result == Error(rsvp.NetworkError)
}

pub fn malformed_json_test() -> Promise(Nil) {
  use <- browser_fixture.with_browser_async
  let response = dispatch("x")
  browser_fixture.complete_request(1, 200, "application/json", "{")
  use result <- promise.map(response)
  let assert Error(rsvp.JsonError(_)) = result
  Nil
}

pub fn invalid_shape_test() -> Promise(Nil) {
  use <- browser_fixture.with_browser_async
  let response = dispatch("x")
  browser_fixture.complete_request(1, 200, "application/json", "[{}]")
  use result <- promise.map(response)
  let assert Error(rsvp.JsonError(_)) = result
  Nil
}

pub fn invalid_content_type_test() -> Promise(Nil) {
  use <- browser_fixture.with_browser_async
  let response = dispatch("x")
  browser_fixture.complete_request(1, 200, "text/plain", "[]")
  use result <- promise.map(response)
  let assert Error(rsvp.UnhandledResponse(_)) = result
  Nil
}

fn dispatch(
  symbol: String,
) -> Promise(Result(List(Currency), rsvp.Error(String))) {
  let #(response, resolve) = promise.start()
  effect.perform(
    currencies.get_currencies(symbol, fn(result) { result }),
    resolve,
    fn(_, _) { Nil },
    fn(_) { Nil },
    dynamic.nil,
    fn(_, _) { Nil },
    fn(_, _) { Nil },
    fn(_) { Nil },
  )
  response
}
