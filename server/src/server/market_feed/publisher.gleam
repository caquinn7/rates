//// Publishes one revision stream for all market sockets. A single actor owns
//// registration, revision changes, and the bounded queue for each socket.

import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import server/market_catalog.{type Entry}
import server/market_feed/wire
import server/utils/single_value_store.{type SingleValueStore, Protected}

/// A shareable handle to one market feed publisher. Callers use it to publish
/// catalog updates, manage socket subscriptions, and check feed readiness.
pub opaque type Publisher {
  Publisher(
    pid: Pid,
    subject: Subject(Message),
    readiness_store: SingleValueStore(Nil),
  )
}

/// An already encoded frame shared by sockets on the same revision.
pub type Frame {
  Frame(revision: Int, text: String)
}

/// A message for a socket's Mist handler.
pub type Delivery {
  Deliver(Frame)
  Close
}

/// Message the publisher handles to update the feed and manage socket delivery.
type Message {
  /// Carries the complete entry list after a catalog write. The publisher
  /// compares it with the previous publication to determine what changed.
  Publish(List(Entry))

  /// Registers a socket by PID and delivery subject. Its first delivery is
  /// the current snapshot, or a close request if the feed is warming up.
  Attach(Pid, Subject(Delivery))

  /// Confirms that the socket's local transport accepted a frame. A matching
  /// PID and revision allow the publisher to send the queued delta, if any.
  FrameSent(Pid, Int)

  /// Removes the subscription and monitor for a socket that has closed.
  Detach(Pid)

  /// Reports a monitored process exit. The publisher removes the subscription
  /// when the PID and monitor match the registered socket.
  SocketExited(process.Down)

  /// Stops the publisher, deleting its readiness table on process exit.
  Stop
}

type State {
  State(
    readiness_store: SingleValueStore(Nil),
    publication: Option(Publication),
    sockets: Dict(Pid, Socket),
  )
}

/// The latest catalog revision published by the market feed.
type Publication {
  Publication(
    /// Encoded full snapshot sent to newly attached sockets. Its revision
    /// identifies the current publication.
    snapshot: Frame,
    /// Entries keyed by CoinMarketCap ID for detecting upserts and removals
    /// when the next catalog snapshot arrives.
    entries: Dict(Int, Entry),
  )
}

type Socket {
  Socket(subject: Subject(Delivery), monitor: Monitor, outgoing: Outgoing)
}

/// Only the in-flight frame is sent to the socket process. While it writes
/// that frame, the publisher can hold one additional delta.
type Outgoing {
  Idle
  Sending(revision: Int, queued: Option(Frame))
}

/// Starts a publisher linked to the caller with the market feed's JSON encoder.
/// The publisher becomes ready after encoding its first catalog snapshot.
pub fn start() -> actor.StartResult(Publisher) {
  start_with_encoder(wire.encode)
}

/// Starts a publisher with a JSON encoder that tests can observe. The actor
/// encodes and serializes each snapshot or delta once, then shares the text
/// with every socket that receives the frame.
@internal
pub fn start_with_encoder(
  encode: fn(wire.Message) -> Json,
) -> actor.StartResult(Publisher) {
  let encode_text = fn(message) {
    message
    |> encode
    |> json.to_string
  }
  actor.new_with_initialiser(1000, fn(subject) {
    use readiness_store <- result.try(single_value_store.new(Protected))
    let publisher = Publisher(process.self(), subject, readiness_store)
    let selector =
      process.new_selector()
      |> process.select(subject)
      |> process.select_monitors(SocketExited)

    State(readiness_store:, publication: None, sockets: dict.new())
    |> actor.initialised
    |> actor.selecting(selector)
    |> actor.returning(publisher)
    |> Ok
  })
  |> actor.on_message(fn(state, msg) { handle_msg(state, msg, encode_text) })
  |> actor.start
}

/// True after the first encoded snapshot is available and while the publisher
/// owns its ETS table. The check reads directly from ETS.
pub fn is_ready(publisher: Publisher) -> Bool {
  single_value_store.read(publisher.readiness_store) == Ok(Some(Nil))
}

/// Returns the publisher actor's PID so sockets can monitor its lifetime.
pub fn process_id(publisher: Publisher) -> Pid {
  publisher.pid
}

/// Queues a complete catalog snapshot ordered by rank, then CoinMarketCap ID.
/// The first publication makes the feed ready. Later changes produce a delta.
pub fn publish(publisher: Publisher, entries: List(Entry)) -> Nil {
  process.send(publisher.subject, Publish(entries))
}

/// Attach from the Mist socket process that owns the delivery subject.
pub fn attach(publisher: Publisher, socket: Subject(Delivery)) -> Nil {
  process.send(publisher.subject, Attach(process.self(), socket))
}

/// Confirm that the local socket transport accepted this frame.
pub fn sent(publisher: Publisher, revision: Int) -> Nil {
  process.send(publisher.subject, FrameSent(process.self(), revision))
}

/// Queues removal of the calling socket's registration and process monitor.
pub fn detach(publisher: Publisher) -> Nil {
  process.send(publisher.subject, Detach(process.self()))
}

/// Requests shutdown and waits for the publisher to exit. Its readiness table
/// is deleted on exit, and monitoring sockets receive an exit notification.
pub fn stop(publisher: Publisher) -> Nil {
  let monitor = process.monitor(publisher.pid)
  process.send(publisher.subject, Stop)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive_forever
}

fn handle_msg(
  state: State,
  message: Message,
  encode_text: fn(wire.Message) -> String,
) -> actor.Next(State, Message) {
  case message {
    Publish(entries) ->
      actor.continue(publish_entries(state, entries, encode_text))
    Attach(pid, subject) -> actor.continue(attach_socket(state, pid, subject))
    FrameSent(pid, revision) ->
      actor.continue(advance_socket(state, pid, revision))
    Detach(pid) -> actor.continue(remove_socket(state, pid))
    SocketExited(process.ProcessDown(monitor, pid, _)) -> {
      let state = case dict.get(state.sockets, pid) {
        Ok(socket) if socket.monitor == monitor -> remove_socket(state, pid)
        _ -> state
      }
      actor.continue(state)
    }
    SocketExited(_) -> actor.continue(state)
    Stop -> actor.stop()
  }
}

/// Publishes a complete catalog. The first snapshot starts at revision 1.
/// Each later change advances the revision, caches a full snapshot for new
/// sockets, and broadcasts a delta. Identical entries keep the same revision.
fn publish_entries(
  state: State,
  entries: List(Entry),
  encode_text: fn(wire.Message) -> String,
) -> State {
  let by_id =
    dict.from_list(list.map(entries, fn(entry) { #(entry.currency.id, entry) }))
  case state.publication {
    None -> {
      let snapshot = Frame(1, encode_text(wire.Snapshot(1, entries)))
      single_value_store.write(state.readiness_store, Nil)
      State(..state, publication: Some(Publication(snapshot, by_id)))
    }
    Some(previous) if previous.entries == by_id -> state
    Some(previous) -> {
      let revision = previous.snapshot.revision + 1
      // The catalog already orders entries by rank then ID.
      let upserts =
        list.filter(entries, fn(entry) {
          dict.get(previous.entries, entry.currency.id) != Ok(entry)
        })
      let removed_ids =
        previous.entries
        |> dict.keys
        |> list.filter(fn(id) { !dict.has_key(by_id, id) })
        |> list.sort(int.compare)
      let delta =
        Frame(revision, encode_text(wire.Delta(revision, upserts, removed_ids)))
      let snapshot =
        Frame(revision, encode_text(wire.Snapshot(revision, entries)))
      let sockets = broadcast(state.sockets, delta)
      State(..state, sockets:, publication: Some(Publication(snapshot, by_id)))
    }
  }
}

/// Monitors a new socket and queues the current snapshot as its first frame.
/// Duplicate attaches are ignored. During warm-up, a new socket is told to close.
fn attach_socket(state: State, pid: Pid, subject: Subject(Delivery)) -> State {
  case state.publication, dict.has_key(state.sockets, pid) {
    _, True -> state
    None, False -> {
      process.send(subject, Close)
      state
    }
    Some(publication), False -> {
      let socket = Socket(subject, process.monitor(pid), Idle)
      let socket = send_frame(socket, publication.snapshot)
      State(..state, sockets: dict.insert(state.sockets, pid, socket))
    }
  }
}

/// Sends a shared delta to idle sockets and queues it for sockets with one
/// frame in flight. If both slots are occupied, terminates the socket
/// process and drops it from the returned registrations.
fn broadcast(sockets: Dict(Pid, Socket), delta: Frame) -> Dict(Pid, Socket) {
  dict.fold(sockets, dict.new(), fn(next, pid, socket) {
    case socket.outgoing {
      Idle -> dict.insert(next, pid, send_frame(socket, delta))
      Sending(revision, None) ->
        dict.insert(
          next,
          pid,
          Socket(..socket, outgoing: Sending(revision, Some(delta))),
        )
      Sending(_, Some(_)) -> {
        process.demonitor_process(socket.monitor)
        // Mist writes synchronously, so a stalled writer cannot handle a
        // close message. Its TCP connection closes when the owner exits.
        process.kill(pid)
        next
      }
    }
  })
}

/// Handles a confirmation for the socket's in-flight revision. A matching
/// confirmation sends the queued delta or returns the socket to idle.
fn advance_socket(state: State, pid: Pid, revision: Int) -> State {
  case dict.get(state.sockets, pid) {
    Ok(Socket(outgoing: Sending(pending, queued), ..) as socket)
      if pending == revision
    -> {
      let socket = case queued {
        Some(frame) -> send_frame(socket, frame)
        None -> Socket(..socket, outgoing: Idle)
      }
      State(..state, sockets: dict.insert(state.sockets, pid, socket))
    }
    _ -> state
  }
}

/// Queues an encoded frame on the socket process and records its revision
/// as in flight until the local transport confirms the write.
fn send_frame(socket: Socket, frame: Frame) -> Socket {
  process.send(socket.subject, Deliver(frame))
  Socket(..socket, outgoing: Sending(frame.revision, None))
}

/// Drops a socket registration and releases its process monitor. Safe to call
/// after another close or exit notification has already removed the socket.
fn remove_socket(state: State, pid: Pid) -> State {
  case dict.get(state.sockets, pid) {
    Ok(socket) -> {
      process.demonitor_process(socket.monitor)
      State(..state, sockets: dict.delete(state.sockets, pid))
    }
    Error(Nil) -> state
  }
}
