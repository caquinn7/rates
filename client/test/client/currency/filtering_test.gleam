import client/currency/collection
import client/currency/filtering
import gleam/option.{None, Some}
import shared/currency.{type Currency, Crypto, Fiat}

pub fn filter_matches_symbols_ignoring_case_test() {
  let bitcoin = Crypto(1, "Bitcoin", "BTC", None)
  assert options([bitcoin], 0, "BTC") == [bitcoin]
  assert options([bitcoin], 0, "btc") == [bitcoin]
  assert options([bitcoin], 0, "TC") == [bitcoin]
}

pub fn filter_matches_names_ignoring_case_test() {
  let bitcoin = Crypto(1, "Bitcoin", "BTC", None)
  assert options([bitcoin], 0, "Bitcoin") == [bitcoin]
  assert options([bitcoin], 0, "bitcoin") == [bitcoin]
  assert options([bitcoin], 0, "coin") == [bitcoin]
}

pub fn filter_returns_empty_when_nothing_matches_test() {
  let bitcoin = Crypto(1, "Bitcoin", "BTC", None)
  assert options([bitcoin], 0, "ETH") == []
  assert options([bitcoin], 0, "Ethereum") == []
  assert options([bitcoin], 0, "xyz") == []
}

pub fn filter_matches_fiat_test() {
  let usd = Fiat(2781, "US Dollar", "USD", "$")
  assert options([usd], 0, "USD") == [usd]
  assert options([usd], 0, "Dollar") == [usd]
  assert options([usd], 0, "us") == [usd]
  assert options([usd], 0, "EUR") == []
}

pub fn filter_excludes_selected_id_and_sorts_matching_groups_test() {
  let usd = Fiat(2781, "US Dollar", "USD", "$")
  let tether = Crypto(3, "Tether", "USDT", Some(3))
  let coin = Crypto(6, "USD Coin", "USDC", Some(6))
  let currencies = [usd, coin, tether]
  assert options(currencies, coin.id, "uSd") == [tether, usd]
  assert options(currencies, usd.id, "uSd") == [tether, coin]
}

pub fn filter_excludes_selected_currency_before_limiting_defaults_test() {
  let first = Crypto(1, "Bitcoin", "BTC", Some(1))
  let second = Crypto(2, "Ethereum", "ETH", Some(2))
  let third = Crypto(3, "Tether", "USDT", Some(3))
  let fourth = Crypto(4, "BNB", "BNB", Some(4))
  let fifth = Crypto(5, "Solana", "SOL", Some(5))
  let sixth = Crypto(6, "USD Coin", "USDC", Some(6))
  let seventh = Crypto(7, "XRP", "XRP", Some(7))
  let usd = Fiat(2781, "US Dollar", "USD", "$")
  let eur = Fiat(2782, "Euro", "EUR", "€")
  let currencies = [
    seventh,
    sixth,
    fifth,
    fourth,
    third,
    second,
    first,
    usd,
    eur,
  ]

  assert options(currencies, first.id, "")
    == [second, third, fourth, fifth, sixth, usd]
  assert options(currencies, usd.id, "")
    == [first, second, third, fourth, fifth]
}

pub fn filter_defaults_handle_fewer_than_5_cryptos_test() {
  let currencies = [
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Crypto(2, "Ethereum", "ETH", Some(2)),
    Fiat(2781, "US Dollar", "USD", "$"),
  ]

  let expected = [
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Crypto(2, "Ethereum", "ETH", Some(2)),
    Fiat(2781, "US Dollar", "USD", "$"),
  ]

  assert options(currencies, 0, "") == expected
}

pub fn filter_defaults_handle_no_usd_test() {
  let currencies = [
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Crypto(2, "Ethereum", "ETH", Some(2)),
    Fiat(2782, "Euro", "EUR", "€"),
  ]

  let expected = [
    Crypto(1, "Bitcoin", "BTC", Some(1)),
    Crypto(2, "Ethereum", "ETH", Some(2)),
  ]

  assert options(currencies, 0, "") == expected
}

pub fn filter_defaults_handle_empty_list_test() {
  assert options([], 0, "") == []
}

fn options(currencies: List(Currency), excluded_id: Int, text: String) {
  filtering.filter(currencies, excluded_id, text) |> collection.flatten
}
