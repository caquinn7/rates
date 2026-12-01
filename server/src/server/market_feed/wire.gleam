//// JSON messages sent to the desktop market feed helper.

import gleam/json.{type Json}
import gleam/option.{Some}
import server/market_catalog.{type Entry, Entry, Quote}
import shared/currency.{Crypto}
import shared/numbers/positive_float
import shared/rates/rate_response

/// A revisioned market feed message encoded as a v1 WebSocket text frame.
pub type Message {
  /// The full ranked catalog at this revision. Every connection starts with
  /// a snapshot that establishes its revision baseline.
  Snapshot(revision: Int, entries: List(Entry))

  /// The changes for the next consecutive revision. Apply the full upsert
  /// entries and removals together, keyed by CoinMarketCap ID. A revision gap
  /// requires reconnecting for a fresh snapshot.
  Delta(
    /// The catalog revision after applying this delta.
    revision: Int,
    /// Full entries to insert or replace, sorted by rank then CoinMarketCap ID.
    /// Each ID is unique. An absent quote clears the entry's previous quote.
    upserts: List(Entry),
    /// Distinct CoinMarketCap IDs to remove, sorted in ascending order.
    /// These IDs are disjoint from the IDs in `upserts`.
    removed_ids: List(Int),
  )
}

/// Encodes a market feed message as a v1 JSON object.
pub fn encode(message: Message) -> Json {
  case message {
    Snapshot(revision, entries) ->
      envelope("snapshot", revision, [#("entries", json.array(entries, entry))])
    Delta(revision, upserts, removed_ids) ->
      envelope("delta", revision, [
        #("upserts", json.array(upserts, entry)),
        #("removed_ids", json.array(removed_ids, json.int)),
      ])
  }
}

fn envelope(
  kind: String,
  revision: Int,
  fields: List(#(String, Json)),
) -> Json {
  json.object([
    #("type", json.string(kind)),
    #("version", json.int(1)),
    #("revision", json.int(revision)),
    ..fields
  ])
}

fn entry(entry: Entry) -> Json {
  let Entry(currency:, quote:) = entry
  // The catalog only publishes ranked crypto entries after validation.
  let assert Crypto(id:, name:, symbol:, rank: Some(rank)) = currency
  json.object([
    #("id", json.int(id)),
    #("name", json.string(name)),
    #("symbol", json.string(symbol)),
    #("rank", json.int(rank)),
    #("quote", json.nullable(quote, encode_quote)),
  ])
}

fn encode_quote(quote: market_catalog.Quote) -> Json {
  let Quote(price:, source:, timestamp:) = quote
  json.object([
    #("price", positive_float.encode(price)),
    #("source", json.string(rate_response.source_to_string(source))),
    #("timestamp", json.int(timestamp)),
  ])
}
