import shared/numbers/positive_float.{type PositiveFloat}

pub fn rate(value: Float) -> PositiveFloat {
  let assert Ok(rate) = positive_float.new(value)
  rate
}
