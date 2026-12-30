import gleam/dict
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import server/integrations/coin_market_cap/cmc_conversion.{
  CmcConversion, QuoteItem,
}
import server/support/rate_fixture

pub fn decode_conversion_with_integer_amount_and_multiple_quotes_test() {
  let json =
    "{
      \"id\": 1,
      \"symbol\": \"BTC\",
      \"name\": \"Bitcoin\",
      \"amount\": 1,
      \"last_updated\": \"2024-09-27T20:57:00.000Z\",
      \"quote\": {
        \"2\": {
          \"price\": 100000,
          \"last_updated\": \"2024-09-27T20:57:00.000Z\"
        },
        \"2781\": {
          \"price\": 100000.1,
          \"last_updated\": \"2024-09-27T20:57:00.001Z\"
        },
        \"2010\": {
          \"price\": null,
          \"last_updated\": \"2024-09-27T20:57:00.002Z\"
        }
      }
  }"

  let expected =
    CmcConversion(
      id: 1,
      symbol: "BTC",
      name: "Bitcoin",
      amount: rate_fixture.rate(1.0),
      last_updated: 1_727_470_620_000,
      quote: dict.from_list([
        #(
          "2",
          QuoteItem(
            price: Some(rate_fixture.rate(100_000.0)),
            last_updated: 1_727_470_620_000,
          ),
        ),
        #(
          "2781",
          QuoteItem(
            price: Some(rate_fixture.rate(100_000.1)),
            last_updated: 1_727_470_620_001,
          ),
        ),
        #("2010", QuoteItem(price: None, last_updated: 1_727_470_620_002)),
      ]),
    )

  assert json.parse(json, cmc_conversion.decoder()) == Ok(expected)
}

pub fn decode_conversion_with_float_amount_test() {
  let json =
    "{
      \"id\": 1,
      \"symbol\": \"BTC\",
      \"name\": \"Bitcoin\",
      \"amount\": 1.1,
      \"last_updated\": \"2024-09-27T20:57:00.000Z\",
      \"quote\": {
          \"2\": {
              \"price\": 100000,
              \"last_updated\": \"2024-09-27T20:57:00.000Z\"
          }
      }
  }"

  let result = json.parse(json, cmc_conversion.decoder())

  let assert Ok(CmcConversion(1, "BTC", "Bitcoin", amount, _, _)) = result
  assert amount == rate_fixture.rate(1.1)
}

pub fn reject_missing_null_or_invalid_quote_timestamp_test() {
  let conversion_fields =
    "{
      \"id\": 1,
      \"symbol\": \"BTC\",
      \"name\": \"Bitcoin\",
      \"amount\": 1,
      \"last_updated\": \"2024-09-27T20:57:00.000Z\",
      \"quote\": {\"2\": "

  [
    "{\"price\":100}",
    "{\"price\":100,\"last_updated\":null}",
    "{\"price\":100,\"last_updated\":123}",
    "{\"price\":100,\"last_updated\":\"invalid\"}",
    "{\"price\":100,\"last_updated\":\"2026-02-30T00:00:00Z\"}",
    "{\"price\":null,\"last_updated\":null}",
  ]
  |> list.each(fn(quote) {
    let payload = conversion_fields <> quote <> "}\n    }"
    let assert Error(json.UnableToDecode([error, ..])) =
      json.parse(payload, cmc_conversion.decoder())
    assert error.path == ["quote", "2", "last_updated"]
  })
}
