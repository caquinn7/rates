//// An actor responsible for managing a live WebSocket connection to the Kraken
//// exchange and distributing real-time price updates to interested processes.
////
//// This module handles:
//// - Connecting to Kraken's WebSocket v2 API
//// - Subscribing to and unsubscribing from ticker channels
//// - Tracking which symbols are actively subscribed and by how many clients
//// - Writing the latest prices to the session's `PriceStore`
//// - Keeping the session's supported pairs current
////
//// Callers can read cached prices and supported pairs directly through the
//// client. The session requests an instrument snapshot on each connection and
//// stays subscribed to apply pair changes as they arrive.
////
//// Use `start` to start the linked WebSocket session actor (suitable for OTP
//// supervision). Use `replace_ticker_interests` to manage process-monitored
//// interest in specific symbols.
////
//// Initial handshake failures are returned to the caller. After startup, socket
//// failures reconnect automatically and restore remaining subscription interest.
//// Cached prices retain their original timestamps until fresh data arrives
//// or discovery and instrument updates remove the pair.

import gleam/erlang/process
import gleam/otp/actor
import gleam/result
import gleam/set.{type Set}
import server/integrations/kraken/internal/session.{type SessionHandle}
import server/integrations/kraken/pair_store
import server/integrations/kraken/price_store.{type PriceEntry, type PriceStore}
import server/utils/logger.{type Logger}

/// Handle to a live Kraken session and its price and pair tables. A socket
/// reconnect preserves the handle. The session's exit invalidates both tables.
pub opaque type KrakenClient {
  KrakenClient(SessionHandle)
}

/// Starts a linked Kraken session actor connected to Kraken's public WebSocket
/// v2 endpoint, returning both the session PID and client handle (suitable for
/// OTP supervision).
///
/// Waits for the initial handshake and returns an error if startup fails.
/// Calls `create_price_store` in the session process after the handshake and
/// returns a startup error if store creation fails. Instrument discovery
/// continues asynchronously. Later socket failures reconnect automatically,
/// preserving interest and cached prices for listed pairs.
pub fn start(
  logger: Logger,
  create_price_store: fn() -> Result(PriceStore, String),
) -> actor.StartResult(KrakenClient) {
  start_with_url(logger, create_price_store, "https://ws.kraken.com/v2")
}

/// Starts a linked Kraken session actor using an alternative WebSocket
/// endpoint, returning both the session PID and client handle. Primarily for
/// integration tests that use a local server in place of Kraken; application
/// code should use `start`.
///
/// Initial handshake and store creation failures return an error. Later socket
/// failures reconnect automatically, preserving interest and cached prices.
@internal
pub fn start_with_url(
  logger: Logger,
  create_price_store: fn() -> Result(PriceStore, String),
  websocket_url: String,
) -> actor.StartResult(KrakenClient) {
  start_with_config(
    logger,
    create_price_store,
    websocket_url,
    session.default_config(),
  )
}

/// Starts a linked Kraken session actor with explicit timing and transport
/// configuration, returning both the session PID and client handle.
@internal
pub fn start_with_config(
  logger: Logger,
  create_price_store: fn() -> Result(PriceStore, String),
  websocket_url: String,
  config: session.Config,
) -> actor.StartResult(KrakenClient) {
  session.start(logger, create_price_store, websocket_url, config)
  |> result.map(fn(started) {
    actor.Started(pid: started.pid, data: KrakenClient(started.data))
  })
}

/// Reads the latest cached price and its provider timestamp for a symbol.
pub fn get_price(
  client: KrakenClient,
  symbol: String,
) -> Result(PriceEntry, Nil) {
  let KrakenClient(handle) = client
  price_store.get_price(handle.price_store, symbol)
}

/// Checks membership in this session's latest published instrument data.
pub fn supports_symbol(client: KrakenClient, symbol: String) -> Bool {
  let KrakenClient(handle) = client
  pair_store.exists(handle.pair_store, symbol)
}

/// Checks whether this session currently has at least one eligible symbol.
pub fn has_supported_pairs(client: KrakenClient) -> Bool {
  let KrakenClient(handle) = client
  pair_store.count(handle.pair_store) > 0
}

/// Replaces the calling process's ticker interests asynchronously. Each symbol
/// contributes one reference shared with other consumers of the session. An
/// empty set releases the references, as does the calling process's exit.
pub fn replace_ticker_interests(
  client: KrakenClient,
  symbols: Set(String),
) -> Nil {
  let KrakenClient(handle) = client
  actor.send(
    handle.subject,
    session.ReplaceTickerInterests(process.self(), symbols),
  )
}
