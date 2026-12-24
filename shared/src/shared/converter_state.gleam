/// The saved configuration needed to recreate a converter.
pub type ConverterState {
  ConverterState(
    /// CoinMarketCap ID of the source (left-side) currency.
    from: Int,
    /// CoinMarketCap ID of the target (right-side) currency.
    to: Int,
    /// Left-side amount, expressed in the `from` currency.
    amount: Float,
  )
}

/// The initial state for fallback and newly added converters: 1 BTC to USD.
pub const default_converter: ConverterState =
  ConverterState(from: 1, to: 2781, amount: 1.0)
