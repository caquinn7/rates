import gleam/dynamic/decode.{type Decoder}
import gleam/list
import gleam/option.{type Option, None, Some}
import server/integrations/kraken/internal/request.{type Method}
import server/utils/time
import shared/numbers/positive_float.{type PositiveFloat}

/// Messages decoded from Kraken's WebSocket API for instrument discovery,
/// subscription tracking and price updates.
pub type KrakenResponse {
  /// Trading pairs from an instrument snapshot, used to populate the registry
  /// of supported symbols and enable ticker subscriptions.
  InstrumentSnapshot(List(InstrumentPair))

  /// Changes to individual pairs on the instrument channel.
  InstrumentUpdate(List(InstrumentPair))

  /// Confirms one symbol in a ticker subscribe or unsubscribe request.
  TickerAcknowledged(method: Method, symbol: String, req_id: Int)

  /// Rejects a subscription request or a single symbol within it.
  SubscriptionRejected(
    method: Method,
    req_id: Option(Int),
    symbol: Option(String),
    reason: Rejection,
  )

  /// A symbol, its positive last traded price, and the provider's ticker timestamp
  /// in Unix milliseconds. The decoder uses the first data entry in the message.
  TickerResponse(symbol: String, price: PositiveFloat, timestamp: Int)
}

/// Describes why Kraken rejected a subscription operation.
pub type Rejection {
  /// Kraken has reached the WebSocket message rate for this connection.
  RateLimited
  /// The requested ticker is already absent from the connection.
  AlreadyUnsubscribed
  /// The provider's error message for any other rejection.
  OtherRejection(String)
}

/// The instrument fields used to decide whether a pair is eligible for prices.
pub type InstrumentPair {
  InstrumentPair(
    /// Kraken's subscription symbol for the pair, such as `BTC/USD`.
    symbol: String,
    /// Kraken's trading status for the pair, such as `online` or `delisted`.
    status: String,
  )
}

/// Selects a response decoder using the message's method, channel, and type.
/// Returns `None` for message kinds the session does not consume, including
/// heartbeats, status messages, instrument confirmations, and zero-price tickers.
/// Supported messages with invalid fields retain their specific decoding errors.
pub fn decoder() -> Decoder(Option(KrakenResponse)) {
  use method <- decode.optional_field("method", "", decode.string)

  case method {
    "subscribe" -> subscription_decoder(request.Subscribe)
    "unsubscribe" -> subscription_decoder(request.Unsubscribe)
    "" -> channel_decoder()

    _ -> decode.success(None)
  }
}

fn subscription_decoder(method: Method) -> Decoder(Option(KrakenResponse)) {
  use success <- decode.field("success", decode.bool)
  case success {
    True -> successful_subscription_decoder(method)
    False -> unsuccessful_subscription_decoder(method)
  }
}

fn successful_subscription_decoder(
  method: Method,
) -> Decoder(Option(KrakenResponse)) {
  use channel <- decode.subfield(["result", "channel"], decode.string)
  case channel {
    "ticker" -> {
      use symbol <- decode.subfield(["result", "symbol"], decode.string)
      use req_id <- decode.field("req_id", decode.int)
      decode.success(Some(TickerAcknowledged(method:, symbol:, req_id:)))
    }
    _ -> decode.success(None)
  }
}

fn unsuccessful_subscription_decoder(
  method: Method,
) -> Decoder(Option(KrakenResponse)) {
  use error <- decode.field("error", decode.string)
  use req_id <- decode.optional_field(
    "req_id",
    None,
    decode.optional(decode.int),
  )
  use symbol <- decode.then(rejected_symbol_decoder())
  let reason = case method, error, symbol {
    _, "Exceeded msg rate", _ -> RateLimited
    request.Unsubscribe, "Subscription Not Found", Some(_) ->
      AlreadyUnsubscribed
    _, _, _ -> OtherRejection(error)
  }
  decode.success(Some(SubscriptionRejected(method:, req_id:, symbol:, reason:)))
}

fn rejected_symbol_decoder() -> Decoder(Option(String)) {
  let symbol_decoder =
    decode.optional_field(
      "symbol",
      None,
      decode.optional(decode.string),
      decode.success,
    )

  use symbol <- decode.then(symbol_decoder)
  case symbol {
    Some(_) -> decode.success(symbol)
    None ->
      decode.optional_field(
        "result",
        None,
        symbol_decoder
          |> decode.optional
          |> decode.map(option.flatten),
        decode.success,
      )
  }
}

fn channel_decoder() -> Decoder(Option(KrakenResponse)) {
  use channel <- decode.optional_field("channel", "", decode.string)
  case channel {
    "instrument" | "ticker" -> {
      use type_ <- decode.field("type", decode.string)

      case channel, type_ {
        "instrument", "snapshot" ->
          decode.map(instrument_snapshot_decoder(), Some)
        "instrument", "update" -> decode.map(instrument_update_decoder(), Some)
        "ticker", "snapshot" | "ticker", "update" -> ticker_data_decoder()
        _, _ -> decode.success(None)
      }
    }

    _ -> decode.success(None)
  }
}

fn instrument_snapshot_decoder() -> Decoder(KrakenResponse) {
  use pairs <- decode.subfield(["data", "pairs"], decode.list(pair_decoder()))
  decode.success(InstrumentSnapshot(pairs))
}

fn instrument_update_decoder() -> Decoder(KrakenResponse) {
  let data_decoder = {
    use pairs <- decode.optional_field("pairs", [], decode.list(pair_decoder()))
    decode.success(InstrumentUpdate(pairs))
  }

  use update <- decode.field("data", data_decoder)
  decode.success(update)
}

fn pair_decoder() -> Decoder(InstrumentPair) {
  use symbol <- decode.field("symbol", decode.string)
  use status <- decode.field("status", decode.string)
  decode.success(InstrumentPair(symbol:, status:))
}

fn ticker_data_decoder() -> Decoder(Option(KrakenResponse)) {
  let zero_price_decoder = {
    use is_zero <- decode.then(
      decode.float
      |> decode.map(fn(price) { price == 0.0 })
      |> decode.one_of(or: [
        decode.map(decode.int, fn(price) { price == 0 }),
      ]),
    )
    case is_zero {
      True -> decode.success(None)
      False -> decode.failure(None, "Option of PositiveFloat")
    }
  }

  let ticker_decoder = fn() {
    use symbol <- decode.field("symbol", decode.string)
    use last <- decode.field(
      "last",
      decode.one_of(decode.map(positive_float.decoder(), Some), or: [
        zero_price_decoder,
      ]),
    )
    use timestamp <- decode.field("timestamp", time.rfc3339_ms_decoder())
    // Kraken can send a snapshot with zero as the last price before any trade.
    decode.success(option.map(last, TickerResponse(symbol, _, timestamp)))
  }

  use data <- decode.field("data", decode.list(ticker_decoder()))
  case list.first(data) {
    Ok(ticker) -> decode.success(ticker)
    Error(_) -> decode.failure(None, "TickerResponse")
  }
}
