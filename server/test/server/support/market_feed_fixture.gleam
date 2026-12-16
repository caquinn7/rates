//// Catalog entries matching the market feed conformance fixtures.

import gleam/int
import gleam/list
import gleam/option.{None, Some}
import server/market_feed/entry.{type Entry, Entry, Quote}
import server/market_feed/wire.{type Message, Delta}
import shared/currency.{Crypto}
import shared/numbers/positive_float
import shared/rates/rate_response.{CoinMarketCap, Kraken}

pub fn snapshot_entries() -> List(Entry) {
  let filler =
    int.range(2, 100, [], fn(entries, rank) {
      let name = int.to_string(rank)
      [
        Entry(
          Crypto(
            900_000 + rank,
            "Fixture Asset " <> name,
            "F" <> name,
            Some(rank),
          ),
          None,
        ),
        ..entries
      ]
    })
  let dogecoin = Entry(Crypto(74, "Dogecoin", "DOGE", Some(100)), None)
  [bitcoin(), ..list.append(list.reverse(filler), [dogecoin])]
}

pub fn membership_delta() -> Message {
  let cleared = Entry(..bitcoin(), quote: None)
  let litecoin =
    Entry(
      Crypto(2, "Litecoin", "LTC", Some(100)),
      Some(Quote(
        positive_float.from_float_unsafe(82.15),
        CoinMarketCap,
        1_795_880_010_000,
      )),
    )
  Delta(2, [cleared, litecoin], [74])
}

fn bitcoin() -> Entry {
  Entry(
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Some(Quote(
      positive_float.from_float_unsafe(68_421.25),
      Kraken,
      1_795_880_000_000,
    )),
  )
}
