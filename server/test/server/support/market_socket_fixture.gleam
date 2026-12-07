//// Reads WebSocket control frames from a loopback TCP connection.
//// Stratus consumes Pong frames before delivering messages to its handler.

import exception
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}

const socket_timeout_ms = 1000

type Socket

/// Returns the response headers for a market WebSocket upgrade request.
pub fn upgrade_headers(port: Int) -> String {
  use _, headers <- with_upgrade(port)
  headers
}

/// Upgrades to the market feed and reads all post-header bytes until the
/// server closes the socket.
pub fn upgrade_and_read_until_eof(port: Int) -> #(String, BitArray) {
  use socket, headers <- with_upgrade(port)
  #(headers, read_until_eof(socket, <<>>))
}

/// Upgrades to the market feed, reads its initial frame, and sends a Ping.
/// Returns the upgrade headers, both frame opcodes, and the reply payload.
pub fn ping_reply(port: Int) -> #(String, Int, Int, BitArray) {
  use socket, headers <- with_upgrade(port)
  let #(initial_opcode, _) = read_frame(socket)

  // A masked Ping with payload `x`. Its first mask byte transforms `x` to `y`.
  send(socket, <<0x89, 0x81, 1, 2, 3, 4, "y":utf8>>)
  let #(reply_opcode, payload) = read_frame(socket)
  #(headers, initial_opcode, reply_opcode, payload)
}

fn with_upgrade(port: Int, run: fn(Socket, String) -> a) -> a {
  let options = [
    #(atom.create("mode"), atom.create("binary")),
    #(atom.create("active"), atom.create("false")),
  ]
  let assert Ok(socket) =
    connect(#(127, 0, 0, 1), port, options, socket_timeout_ms)
  use <- exception.defer(fn() { close(socket) })

  let upgrade =
    "GET /ws/market HTTP/1.1\r\n"
    <> "Host: localhost\r\n"
    <> "Connection: Upgrade\r\n"
    <> "Upgrade: websocket\r\n"
    <> "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
    <> "Sec-WebSocket-Version: 13\r\n\r\n"
  send(socket, bit_array.from_string(upgrade))
  let assert Ok(headers) = bit_array.to_string(read_headers(socket, <<>>))
  run(socket, headers)
}

fn read_headers(socket: Socket, headers: BitArray) -> BitArray {
  let headers = bit_array.append(headers, read_bytes(socket, 1))
  let end = bit_array.byte_size(headers) - 4
  case bit_array.slice(headers, end, 4) {
    Ok(<<"\r\n\r\n":utf8>>) -> headers
    _ -> read_headers(socket, headers)
  }
}

/// Reads a single final, unmasked frame from the server.
fn read_frame(socket: Socket) -> #(Int, BitArray) {
  let assert <<1:1, 0:3, opcode:4, 0:1, short_size:7>> = read_bytes(socket, 2)
  let size = case short_size {
    126 -> {
      let assert <<size:16>> = read_bytes(socket, 2)
      size
    }
    127 -> {
      let assert <<size:64>> = read_bytes(socket, 8)
      size
    }
    size -> size
  }
  let payload = case size {
    0 -> <<>>
    size -> read_bytes(socket, size)
  }
  #(opcode, payload)
}

fn read_bytes(socket: Socket, length: Int) -> BitArray {
  let assert Ok(bytes) = receive(socket, length, socket_timeout_ms)
  bytes
}

fn read_until_eof(socket: Socket, acc: BitArray) -> BitArray {
  case receive(socket, 0, socket_timeout_ms) {
    Ok(chunk) -> read_until_eof(socket, bit_array.append(acc, chunk))
    Error(reason) -> {
      assert reason == atom.create("closed")
      acc
    }
  }
}

fn send(socket: Socket, bytes: BitArray) -> Nil {
  assert send_raw(socket, bytes) == atom.to_dynamic(atom.create("ok"))
}

@external(erlang, "gen_tcp", "connect")
fn connect(
  address: #(Int, Int, Int, Int),
  port: Int,
  options: List(#(Atom, Atom)),
  timeout: Int,
) -> Result(Socket, Atom)

@external(erlang, "gen_tcp", "recv")
fn receive(socket: Socket, length: Int, timeout: Int) -> Result(BitArray, Atom)

@external(erlang, "gen_tcp", "send")
fn send_raw(socket: Socket, bytes: BitArray) -> Dynamic

@external(erlang, "gen_tcp", "close")
fn close(socket: Socket) -> Atom
