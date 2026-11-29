import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import server/market_feed/wire.{type Message, Snapshot}
import server/support/market_feed_fixture

pub fn snapshot_matches_the_v1_wire_fixture_test() {
  let snapshot = Snapshot(1, market_feed_fixture.snapshot_entries())
  assert_matches_fixture(snapshot, "valid-initial-snapshot.json")
}

pub fn delta_matches_the_v1_wire_fixture_test() {
  assert_matches_fixture(
    market_feed_fixture.membership_delta(),
    "valid-delta-replaces-asset-and-clears-quote.json",
  )
}

fn assert_matches_fixture(message: Message, name: String) -> Nil {
  let assert Ok(expected) = read_file("test/fixtures/market_feed/" <> name)
  let assert Ok(expected) = json.parse(expected, decode.dynamic)
  let actual =
    message
    |> wire.encode
    |> json.to_string
  assert json.parse(actual, decode.dynamic) == Ok(expected)
}

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(String, Dynamic)
