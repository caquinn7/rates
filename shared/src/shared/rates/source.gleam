import gleam/dynamic/decode.{type Decoder}

pub type RateSource {
  CoinMarketCap
  Kraken
}

pub fn to_string(source: RateSource) {
  case source {
    CoinMarketCap -> "CoinMarketCap"
    Kraken -> "Kraken"
  }
}

pub fn decoder() -> Decoder(RateSource) {
  use source <- decode.then(decode.string)
  case source {
    "CoinMarketCap" -> decode.success(CoinMarketCap)
    "Kraken" -> decode.success(Kraken)
    _ -> decode.failure(CoinMarketCap, "RateSource")
  }
}
