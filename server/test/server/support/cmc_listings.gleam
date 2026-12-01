//// CoinMarketCap listing fixtures shared by server tests.

import gleam/int
import gleam/list
import server/integrations/coin_market_cap/cmc_crypto_currency_listing.{
  type CmcCryptoCurrencyListing, type CmcListingQuote, CmcCryptoCurrencyListing,
}

/// Pads the supplied listings to the 100 entries required by the catalog.
pub fn complete_listings(
  first: List(CmcCryptoCurrencyListing),
) -> List(CmcCryptoCurrencyListing) {
  let count = list.length(first)
  let filler =
    int.range(count + 1, 101, [], fn(rows, rank) {
      [listing(900_000 + rank, rank, []), ..rows]
    })
  list.append(first, filler)
}

pub fn listing(
  id: Int,
  rank: Int,
  quotes: List(CmcListingQuote),
) -> CmcCryptoCurrencyListing {
  let name = int.to_string(id)
  CmcCryptoCurrencyListing(id, name, name, name, rank, 121_000, quotes)
}
