import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import server/integrations/coin_market_cap/cmc_crypto_currency_listing.{
  CmcCryptoCurrencyListing, CmcListingQuote,
}

pub fn decode_crypto_currency_listing_test() {
  let payload =
    "{
      \"id\": 1,
      \"name\": \"Bitcoin\",
      \"symbol\": \"BTC\",
      \"slug\": \"bitcoin\",
      \"infinite_supply\": false,
      \"cmc_rank\": 1,
      \"last_updated\": \"2026-11-28T18:23:18.031Z\",
      \"tvl_ratio\": null,
      \"self_reported_circulating_supply\": null,
      \"self_reported_market_cap\": null,
      \"minted_market_cap\": 1194873873998.15,
      \"quote\": [{
        \"id\": 2781,
        \"symbol\": \"USD\",
        \"price\": 59393.49480615674,
        \"volume_24h\": 14012144314,
        \"volume_change_24h\": -55.99322010474,
        \"cex_volume_24h\": 13980716718.487843,
        \"dex_volume_24h\": 31427596.223676007,
        \"percent_change_1h\": -0.233594519107,
        \"percent_change_24h\": -0.645736920173,
        \"percent_change_7d\": -1.076358462395,
        \"percent_change_30d\": -26.469521535129,
        \"percent_change_60d\": -28.859236239048,
        \"percent_change_90d\": -24.700974082207,
        \"market_cap\": 1194873873998.151,
        \"market_cap_dominance\": 58.6031,
        \"fully_diluted_market_cap\": 1247263390929.29,
        \"minted_market_cap\": 1194873873998.15,
        \"tvl\": null,
        \"last_updated\": \"2026-11-28T18:23:18.032Z\"
      }]
    }"

  let expected =
    CmcCryptoCurrencyListing(
      id: 1,
      name: "Bitcoin",
      symbol: "BTC",
      slug: "bitcoin",
      cmc_rank: 1,
      last_updated: 1_795_890_198_031,
      quote: [
        CmcListingQuote(
          id: 2781,
          symbol: "USD",
          price: Some(59_393.49480615674),
          last_updated: 1_795_890_198_032,
        ),
      ],
    )

  assert json.parse(payload, cmc_crypto_currency_listing.decoder())
    == Ok(expected)
}

pub fn decode_crypto_currency_listing_requires_rank_test() {
  // The client sends `aux=cmc_rank`, so every listing must include a rank.
  let listing_fields =
    "{
      \"id\": 1,
      \"name\": \"Bitcoin\",
      \"symbol\": \"BTC\",
      \"slug\": \"bitcoin\",
      \"last_updated\": \"2026-11-28T18:23:18.031Z\",
      \"quote\": []"

  ["", ",\n      \"cmc_rank\": null"]
  |> list.each(fn(rank_field) {
    let payload = listing_fields <> rank_field <> "\n    }"
    let assert Error(json.UnableToDecode([error])) =
      json.parse(payload, cmc_crypto_currency_listing.decoder())
    assert error.path == ["cmc_rank"]
  })
}

pub fn decode_integer_prices_within_or_outside_float_range_test() {
  [#("42", Some(42.0)), #("1" <> string.repeat("0", 400), None)]
  |> list.each(fn(example) {
    let #(number, price) = example
    let payload = "{
        \"id\": 1,
        \"name\": \"Bitcoin\",
        \"symbol\": \"BTC\",
        \"slug\": \"bitcoin\",
        \"cmc_rank\": 1,
        \"last_updated\": \"2026-11-28T18:23:18.031Z\",
        \"quote\": [{
          \"id\": 2781,
          \"symbol\": \"USD\",
          \"price\": " <> number <> ",
          \"last_updated\": \"2026-11-28T18:23:18.032Z\"
        }]
      }"
    let assert Ok(listing) =
      json.parse(payload, cmc_crypto_currency_listing.decoder())
    assert listing.quote
      == [CmcListingQuote(2781, "USD", price, 1_795_890_198_032)]
  })
}
