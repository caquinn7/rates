import gleam/option.{type Option}
import server/converter/subscriber_factory.{type SubscriberFactory}
import server/currencies/currency_repository.{type CurrencyRepository}
import server/currencies/currency_symbol_cache.{type CurrencySymbolCache}
import server/market_feed.{type MarketFeed}
import server/utils/logger.{type LoggerFactory}

/// Application services assembled at startup and shared by HTTP and WebSocket
/// handlers.
pub type Services {
  Services(
    currency_repository: CurrencyRepository,
    currency_symbol_cache: CurrencySymbolCache,
    create_rate_subscriber: SubscriberFactory,
    market_feed: Option(MarketFeed),
    logger_factory: LoggerFactory,
  )
}
