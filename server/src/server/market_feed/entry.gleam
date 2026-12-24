import gleam/option.{type Option}
import shared/currency.{type Currency}
import shared/numbers/positive_float.{type PositiveFloat}
import shared/rates/source.{type RateSource}

/// Ranked crypto metadata with a quote when either provider has a usable price.
pub type Entry {
  Entry(currency: Currency, quote: Option(Quote))
}

/// USD price per unit of the asset, with the provider's original Unix
/// millisecond timestamp.
pub type Quote {
  Quote(price: PositiveFloat, source: RateSource, timestamp: Int)
}
