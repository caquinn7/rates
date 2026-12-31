//// Renders decorative currency icons alongside currency codes and names.

import gleam/option.{None, Some}
import gleam/string
import lustre/attribute
import lustre/element.{type Element}
import lustre/element/html
import shared/currency.{type Currency, Crypto, Fiat}

/// Returns the local Web3Icons filename without the `.svg` extension, or
/// `None` if the cryptocurrency has no mapped icon. The lookup uses the
/// CoinMarketCap ID because unrelated projects can share a ticker symbol.
pub fn asset(id: Int) {
  case id {
    1 -> Some("BTC")
    2 -> Some("LTC")
    52 -> Some("XRP")
    74 -> Some("DOGE")
    131 -> Some("DASH")
    328 -> Some("XMR")
    512 -> Some("XLM")
    825 -> Some("USDT")
    1027 -> Some("ETH")
    1321 -> Some("ETC")
    1437 -> Some("ZEC")
    1518 -> Some("MKR")
    1659 -> Some("GNO")
    1697 -> Some("BAT")
    1831 -> Some("BCH")
    1839 -> Some("BNB")
    1958 -> Some("TRX")
    1966 -> Some("MANA")
    1975 -> Some("LINK")
    2010 -> Some("ADA")
    2011 -> Some("XTZ")
    2087 -> Some("KCS")
    2280 -> Some("FIL")
    2469 -> Some("ZIL")
    2563 -> Some("TUSD")
    2586 -> Some("SNX")
    2634 -> Some("XDC")
    2694 -> Some("NEXO")
    3077 -> Some("VET")
    3155 -> Some("QNT")
    3408 -> Some("USDC")
    3602 -> Some("BSV")
    3635 -> Some("CRO")
    3717 -> Some("WBTC")
    3773 -> Some("FET")
    3794 -> Some("ATOM")
    3957 -> Some("LEO")
    4030 -> Some("ALGO")
    4269 -> Some("GT")
    4642 -> Some("HBAR")
    4705 -> Some("PAXG")
    4847 -> Some("STX")
    4943 -> Some("DAI")
    5176 -> Some("XAUT")
    5426 -> Some("SOL")
    5488 -> Some("JST")
    5690 -> Some("RNDR")
    5692 -> Some("COMP")
    5805 -> Some("AVAX")
    5994 -> Some("SHIB")
    6210 -> Some("SAND")
    6535 -> Some("NEAR")
    6538 -> Some("CRV")
    6636 -> Some("DOT")
    6719 -> Some("GRT")
    6758 -> Some("SUSHI")
    6783 -> Some("AXS")
    6892 -> Some("EGLD")
    7083 -> Some("UNI")
    7186 -> Some("CAKE")
    7226 -> Some("injective")
    7278 -> Some("AAVE")
    7950 -> Some("FLR")
    8000 -> Some("LDO")
    8104 -> Some("1INCH")
    8526 -> Some("RAY")
    8916 -> Some("ICP")
    10_529 -> Some("SUN")
    11_419 -> Some("ton")
    11_840 -> Some("OP")
    11_841 -> Some("ARB")
    19_891 -> Some("USDD")
    20_396 -> Some("KAS")
    20_641 -> Some("EURC")
    20_947 -> Some("SUI")
    21_794 -> Some("APT")
    22_691 -> Some("STRK")
    22_861 -> Some("TIA")
    22_974 -> Some("TAO")
    23_149 -> Some("SEI")
    24_478 -> Some("PEPE")
    26_081 -> Some("FDUSD")
    27_075 -> Some("MNT")
    27_772 -> Some("PYUSD")
    28_081 -> Some("SPX")
    28_177 -> Some("PYTH")
    28_321 -> Some("POL")
    29_470 -> Some("USDE")
    30_495 -> Some("monad")
    32_196 -> Some("hyper-evm")
    37_263 -> Some("canton")
    _ -> None
  }
}

/// Renders a fiat sign or a cryptocurrency icon. A generic coin remains
/// visible when the icon is unmapped or the SVG fails to load.
///
/// The icon is hidden from assistive technology. Provide the currency code
/// or name in the surrounding content.
pub fn view(currency: Currency) -> Element(msg) {
  let attrs = [
    attribute.class("currency-icon"),
    attribute.attribute("aria-hidden", "true"),
  ]

  case currency {
    Fiat(symbol:, sign:, ..) ->
      html.span(
        [
          attribute.attribute("data-fiat", symbol),
          attribute.attribute("data-sign", sign),
          attribute.style("--sign-length", case string.length(sign) {
            0 | 1 -> "1"
            2 -> "2"
            _ -> "3"
          }),
          ..attrs
        ],
        [],
      )
    Crypto(id:, ..) ->
      html.span([attribute.class("coin"), ..attrs], [
        case asset(id) {
          Some(name) ->
            html.span(
              [
                attribute.style(
                  "background-image",
                  "url(/static/icons/" <> name <> ".svg)",
                ),
              ],
              [],
            )
          None -> element.none()
        },
      ])
  }
}
