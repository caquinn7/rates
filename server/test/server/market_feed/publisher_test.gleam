import exception
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/json
import gleam/list
import gleam/option.{Some}
import server/market_feed/entry.{type Entry, Entry, Quote}
import server/market_feed/publisher.{type Delivery, Deliver, Frame}
import server/market_feed/wire.{Delta, Snapshot}
import server/support/market_feed_fixture

pub fn encodes_a_snapshot_and_delta_once_for_each_changed_revision_test() {
  use feed, encodes <- with_publisher
  let initial = market_feed_fixture.snapshot_entries()
  let snapshot = Snapshot(1, initial)
  let socket = process.new_subject()
  assert !publisher.is_ready(feed)
  publisher.publish(feed, initial)
  assert receive(encodes) == snapshot

  publisher.attach(feed, socket)
  let first = expect_frame(socket, 1)
  assert first == json.to_string(wire.encode(snapshot))
  assert publisher.is_ready(feed)
  publisher.sent(feed, 1)
  publisher.publish(feed, initial)

  let assert Delta(2, [cleared, litecoin], _) as expected_delta =
    market_feed_fixture.membership_delta()
  let changed = [cleared, ..list.drop(initial, 1)]
  let changed = list.append(list.take(changed, 99), [litecoin])
  publisher.publish(feed, changed)
  assert receive(encodes) == expected_delta
  assert receive(encodes) == Snapshot(2, changed)
  let delta = expect_frame(socket, 2)
  assert delta == json.to_string(wire.encode(expected_delta))

  let second = connecting_socket(feed)
  assert decode_revision(receive(second)) == 2
  let third = connecting_socket(feed)
  let expected =
    Snapshot(2, changed)
    |> wire.encode
    |> json.to_string
  assert receive(third) == expected
  assert process.receive(encodes, 0) == Error(Nil)
}

pub fn a_delayed_confirmation_keeps_two_consecutive_deltas_in_order_test() {
  use feed, encodes <- with_publisher
  let initial = market_feed_fixture.snapshot_entries()
  let socket = process.new_subject()
  publisher.publish(feed, initial)
  let _ = receive(encodes)
  publisher.attach(feed, socket)
  let _ = expect_frame(socket, 1)
  publisher.sent(feed, 1)

  let second = with_bitcoin_timestamp(initial, 2)
  publisher.publish(feed, second)
  let _ = expect_frame(socket, 2)
  publisher.publish(feed, with_bitcoin_timestamp(second, 3))
  let _ = list.repeat(Nil, 4) |> list.map(fn(_) { receive(encodes) })

  // This new socket receives a current snapshot after the older socket's
  // delta has been queued. Only the publisher holds that queued frame.
  assert decode_revision(receive(connecting_socket(feed))) == 3
  assert process.receive(socket, 0) == Error(Nil)
  publisher.sent(feed, 2)
  let _ = expect_frame(socket, 3)
}

pub fn a_third_unconfirmed_delta_terminates_the_socket_test() {
  use feed, encodes <- with_publisher
  let initial = market_feed_fixture.snapshot_entries()
  publisher.publish(feed, initial)
  let _ = receive(encodes)

  let confirmed_snapshot = process.new_subject()
  let received_delta = process.new_subject()
  let socket =
    process.spawn_unlinked(fn() {
      let delivery = process.new_subject()
      publisher.attach(feed, delivery)
      let _ = expect_frame(delivery, 1)
      publisher.sent(feed, 1)
      process.send(confirmed_snapshot, Nil)
      let _ = expect_frame(delivery, 2)
      process.send(received_delta, Nil)
      process.sleep_forever()
    })
  use <- exception.defer(fn() { process.kill(socket) })
  let monitor = process.monitor(socket)
  let _ = receive(confirmed_snapshot)

  publisher.publish(feed, with_bitcoin_timestamp(initial, 2))
  let _ = receive(received_delta)
  publisher.publish(feed, with_bitcoin_timestamp(initial, 3))
  publisher.publish(feed, with_bitcoin_timestamp(initial, 4))
  let assert Ok(process.ProcessDown(_, _, process.Killed)) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(1000)

  publisher.publish(feed, with_bitcoin_timestamp(initial, 5))
  let _ = list.repeat(Nil, 8) |> list.map(fn(_) { receive(encodes) })
  assert decode_revision(receive(connecting_socket(feed))) == 5
}

fn with_publisher(run) {
  let encodes = process.new_subject()
  let assert Ok(started) =
    publisher.start_with_encoder(fn(message) {
      process.send(encodes, message)
      wire.encode(message)
    })
  use <- exception.defer(fn() { stop_process(started.pid) })
  run(started.data, encodes)
}

fn stop_process(pid: Pid) -> Nil {
  process.unlink(pid)
  let monitor = process.monitor(pid)
  process.kill(pid)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(1000)
  Nil
}

fn connecting_socket(feed: publisher.Publisher) -> Subject(String) {
  let connected = process.new_subject()
  process.spawn(fn() {
    let socket = process.new_subject()
    publisher.attach(feed, socket)
    let assert Deliver(frame) = receive(socket)
    process.send(connected, frame.text)
  })
  connected
}

fn expect_frame(socket: Subject(Delivery), revision: Int) -> String {
  let assert Deliver(Frame(actual, text)) = receive(socket)
  assert revision == actual
  text
}

fn receive(subject: Subject(a)) -> a {
  let assert Ok(value) = process.receive(subject, 1000)
  value
}

fn decode_revision(text: String) -> Int {
  let assert Ok(revision) =
    json.parse(text, decode.at(["revision"], decode.int))
  revision
}

fn with_bitcoin_timestamp(entries: List(Entry), timestamp: Int) -> List(Entry) {
  let assert [Entry(currency, Some(quote)), ..rest] = entries
  [Entry(currency, Some(Quote(..quote, timestamp:))), ..rest]
}
