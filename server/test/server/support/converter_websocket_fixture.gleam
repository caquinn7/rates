//// Rate subscribers and converter messages shared by WebSocket route tests.

import gleam/erlang/process.{type Pid, type Subject}
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/otp/actor
import gleam/set
import server/converter/rate_subscriber.{
  type RateSubscriber, type SubscriptionResult,
}
import server/converter/rate_subscriber/config as rate_subscriber_config
import server/converter/rate_subscriber/factory.{
  type RateSubscriberFactory, RateSubscriberFactory,
}
import server/converter/rate_subscriber/kraken_interface.{
  type KrakenInterface, KrakenInterface,
}
import server/integrations/kraken/client/session as kraken_session
import server/integrations/kraken/pair_store
import server/integrations/kraken/price_store
import server/integrations/kraken/symbol as kraken_symbol
import server/support/websocket_fixture.{type Browser}
import server/utils/logger
import server/utils/retry
import shared/currency.{Crypto, Fiat}
import shared/rates/rate_request.{RateRequest}
import shared/subscriptions/subscription_id.{type SubscriptionId}
import shared/subscriptions/subscription_request.{SubscriptionRequest}
import shared/subscriptions/websocket_request
import shared/subscriptions/websocket_response.{type WebsocketResponse}

pub const bitcoin_id = 1

pub const ethereum_id = 1027

pub const usd_id = 2781

/// Uses a fixture Kraken session and reports each subscriber PID on subscribe.
pub fn kraken_subscriber_factory(
  kraken: kraken_session.SessionHandle,
  subscribers: Subject(Pid),
) -> RateSubscriberFactory {
  let kraken_interface = kraken_fixture_interface(kraken, subscribers)
  RateSubscriberFactory(start: fn(id, reply_to) {
    create_rate_subscriber(id, reply_to, kraken_interface)
  })
}

fn kraken_fixture_interface(
  kraken: kraken_session.SessionHandle,
  subscribers: Subject(Pid),
) -> KrakenInterface {
  KrakenInterface(
    get_kraken_symbol: kraken_symbol.new(_, pair_store.exists(
      kraken.pair_store,
      _,
    )),
    subscribe: fn(symbol) {
      process.send(subscribers, process.self())
      process.send(
        kraken.subject,
        kraken_session.ReplaceTickerInterests(
          process.self(),
          set.from_list([kraken_symbol.to_string(symbol)]),
        ),
      )
    },
    unsubscribe: fn(_symbol) {
      process.send(
        kraken.subject,
        kraken_session.ReplaceTickerInterests(process.self(), set.new()),
      )
    },
    check_for_price: fn(symbol) {
      retry.attempt(
        fn() {
          price_store.get_price(
            kraken.price_store,
            kraken_symbol.to_string(symbol),
          )
        },
        5,
        50,
      )
    },
  )
}

pub fn create_rate_subscriber(
  id: SubscriptionId,
  reply_to: Subject(SubscriptionResult),
  kraken_interface: KrakenInterface,
) -> actor.StartResult(RateSubscriber) {
  let config = fixture_subscriber_config(kraken_interface)
  rate_subscriber.start(id, reply_to, config)
}

fn fixture_subscriber_config(
  kraken_interface: KrakenInterface,
) -> rate_subscriber_config.RateSubscriberConfig {
  let currencies = [
    Crypto(bitcoin_id, "Bitcoin", "BTC", Some(1)),
    Crypto(ethereum_id, "Ethereum", "ETH", Some(2)),
    Fiat(usd_id, "United States Dollar", "USD", "$"),
  ]
  let assert Ok(config) =
    rate_subscriber_config.new(
      fn(id) { list.find(currencies, fn(currency) { currency.id == id }) },
      kraken_interface,
      fn(_) { panic as "Kraken fixture must supply the price" },
      1000,
      logger.noop(),
    )
  config
}

/// Subscribes to USD conversions for the supplied subscription and currency IDs.
pub fn subscribe(browser: Browser, subscriptions: List(#(String, Int))) -> Nil {
  subscriptions
  |> list.map(fn(item) {
    let #(id, currency_id) = item
    SubscriptionRequest(
      subscription_id.from_string_unsafe(id),
      RateRequest(currency_id, usd_id),
    )
  })
  |> websocket_request.Subscribe
  |> websocket_request.encode
  |> json.to_string
  |> websocket_fixture.send(browser, _)
}

pub fn decode_response(text: String) -> WebsocketResponse {
  let assert Ok(response) = json.parse(text, websocket_response.decoder())
  response
}
