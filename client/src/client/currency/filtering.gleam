import client/currency/collection.{type CurrencyCollection}
import gleam/list
import gleam/string
import shared/currency.{type Currency, Crypto, Fiat}

const usd_id = 2781

/// Excludes the selected ID before choosing the first five cryptocurrencies
/// and USD for an empty search, or matching names and symbols ignoring case.
pub fn filter(
  currencies: List(Currency),
  excluded_id: Int,
  text: String,
) -> CurrencyCollection {
  let available_currencies =
    list.filter(currencies, fn(currency) { currency.id != excluded_id })

  case text {
    "" ->
      available_currencies
      |> list.filter(fn(currency) {
        case currency {
          Crypto(..) -> True
          Fiat(..) -> currency.id == usd_id
        }
      })
      |> collection.from_list
      |> collection.take_cryptos(5)

    _ -> {
      let query = string.lowercase(text)

      available_currencies
      |> list.filter(fn(currency) {
        string.contains(string.lowercase(currency.name), query)
        || string.contains(string.lowercase(currency.symbol), query)
      })
      |> collection.from_list
    }
  }
}
