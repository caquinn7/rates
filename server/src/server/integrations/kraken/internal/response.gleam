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

  /// A ticker with a zero last price. Kraken can send this before any trade.
  TickerWithoutPrice(symbol: String, timestamp: Int)

  /// A message without a payload decoder, such as a heartbeat, status message,
  /// or successful instrument subscription reply.
  OtherMessage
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
/// Returns `OtherMessage` for message kinds without a payload decoder.
/// Supported messages with invalid fields retain their specific decoding errors.
pub fn decoder() -> Decoder(KrakenResponse) {
  use method <- decode.optional_field("method", "", decode.string)
  case method {
    "subscribe" -> subscription_decoder(request.Subscribe)
    "unsubscribe" -> subscription_decoder(request.Unsubscribe)
    "" -> channel_decoder()
    _ -> decode.success(OtherMessage)
  }
}

fn subscription_decoder(method: Method) -> Decoder(KrakenResponse) {
  use success <- decode.field("success", decode.bool)
  case success {
    True -> successful_subscription_decoder(method)
    False -> unsuccessful_subscription_decoder(method)
  }
}

fn successful_subscription_decoder(method: Method) -> Decoder(KrakenResponse) {
  use channel <- decode.subfield(["result", "channel"], decode.string)
  case channel {
    "ticker" -> {
      use symbol <- decode.subfield(["result", "symbol"], decode.string)
      use req_id <- decode.field("req_id", decode.int)
      decode.success(TickerAcknowledged(method:, symbol:, req_id:))
    }
    _ -> decode.success(OtherMessage)
  }
}

fn unsuccessful_subscription_decoder(
  method: Method,
) -> Decoder(KrakenResponse) {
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
  decode.success(SubscriptionRejected(method:, req_id:, symbol:, reason:))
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

fn channel_decoder() -> Decoder(KrakenResponse) {
  use channel <- decode.optional_field("channel", "", decode.string)
  case channel {
    "instrument" | "ticker" -> {
      use type_ <- decode.field("type", decode.string)

      case channel, type_ {
        "instrument", "snapshot" -> instrument_snapshot_decoder()
        "instrument", "update" -> instrument_update_decoder()
        "ticker", "snapshot" | "ticker", "update" -> ticker_data_decoder()
        _, _ -> decode.success(OtherMessage)
      }
    }

    _ -> decode.success(OtherMessage)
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

fn ticker_data_decoder() -> Decoder(KrakenResponse) {
  use data <- decode.field("data", decode.list(ticker_decoder()))
  case list.first(data) {
    Ok(ticker) -> decode.success(ticker)
    Error(_) -> decode.failure(OtherMessage, "TickerResponse")
  }
}

fn ticker_decoder() -> Decoder(KrakenResponse) {
  use symbol <- decode.field("symbol", decode.string)
  use last <- decode.field("last", price_decoder())
  use timestamp <- decode.field("timestamp", time.rfc3339_ms_decoder())
  case last {
    Some(price) -> decode.success(TickerResponse(symbol:, price:, timestamp:))
    None -> decode.success(TickerWithoutPrice(symbol:, timestamp:))
  }
}

fn price_decoder() -> Decoder(Option(PositiveFloat)) {
  positive_float.decoder()
  |> decode.map(Some)
  |> decode.one_of(or: [
    {
      use is_zero <- decode.then(
        decode.float
        |> decode.map(fn(price) { price == 0.0 })
        |> decode.one_of(or: [
          decode.map(decode.int, fn(price) { price == 0 }),
        ]),
      )
      case is_zero {
        True -> decode.success(None)
        False -> decode.failure(None, "Option(PositiveFloat)")
      }
    },
  ])
}
