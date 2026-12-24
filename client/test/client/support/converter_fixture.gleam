import client/converter
import gleam/option.{Some}
import shared/currency.{Crypto}

pub fn empty_converter() {
  let assert Ok(target) =
    converter.new(
      "test",
      [
        Crypto(1, "Bitcoin", "BTC", Some(1)),
        Crypto(2, "Ethereum", "ETH", Some(2)),
        Crypto(3, "Litecoin", "LTC", Some(3)),
      ],
      #(3, 2),
      "",
    )
  target
}
