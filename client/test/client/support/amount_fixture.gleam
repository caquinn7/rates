import shared/numbers/non_negative_float.{type NonNegativeFloat}

pub fn amount(value: Float) -> NonNegativeFloat {
  let assert Ok(amount) = non_negative_float.new(value)
  amount
}
