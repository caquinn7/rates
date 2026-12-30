import client/currency/formatting
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/string
import lustre/attribute
import lustre/element.{type Element}
import lustre/element/html
import lustre/element/keyed
import lustre/event
import shared/currency.{type Currency}
import shared/numbers/non_negative_float
import shared/numbers/positive_float.{type PositiveFloat}
import shared/rates/source.{type RateSource}

/// Time the movement arrow stays fully visible after a rate change.
pub const movement_hold_ms = 5000

/// Time the arrow takes to fade before its removal.
pub const movement_fade_ms = 500

/// Direction of a change in the left-to-right rate.
pub type Movement {
  /// One unit of the left currency buys more of the right currency.
  Increased
  /// One unit of the left currency buys less of the right currency.
  Decreased
}

/// Display state for a currency pair. The converter holds the rate itself.
pub type Quote {
  Quote(
    /// The source and its quote timestamp in Unix milliseconds, when known.
    provider: Option(#(RateSource, Int)),
    /// Whether to display the value of one unit of the right currency.
    inverse: Bool,
    /// The change to indicate until the movement timer expires.
    movement: Option(Movement),
    /// Identifies the latest movement so an earlier timer cannot clear it.
    revision: Int,
  )
}

/// A left-to-right display with no provider details or movement.
pub const initial = Quote(None, False, None, 0)

/// Compares consecutive left-to-right rates. A change advances the revision
/// so the caller can schedule a new timer. An equal rate preserves any
/// active movement without extending its duration.
///
/// The first rate establishes a baseline. A missing rate clears both the
/// movement and the provider details.
pub fn update(
  quote: Quote,
  previous: Option(PositiveFloat),
  rate: Option(PositiveFloat),
) -> Quote {
  case previous, rate {
    _, None -> Quote(..quote, provider: None, movement: None)
    None, _ -> Quote(..quote, movement: None)
    Some(a), Some(b) if a == b -> quote
    Some(a), Some(b) -> {
      let movement = case positive_float.is_less_than(a, b) {
        True -> Increased
        False -> Decreased
      }
      Quote(..quote, movement: Some(movement), revision: quote.revision + 1)
    }
  }
}

/// Formats the elapsed time between two Unix timestamps in milliseconds.
/// Uses whole seconds, minutes, hours or days. Quotes less than a second
/// old and timestamps ahead of `now` display as `"just now"`.
pub fn age(now: Int, timestamp: Int) -> String {
  case { now - timestamp } / 1000 {
    seconds if seconds <= 0 -> "just now"
    seconds if seconds < 60 -> int.to_string(seconds) <> "s ago"
    seconds if seconds < 3600 -> int.to_string(seconds / 60) <> "m ago"
    seconds if seconds < 86_400 -> int.to_string(seconds / 3600) <> "h ago"
    seconds -> int.to_string(seconds / 86_400) <> "d ago"
  }
}

/// Uses the target currency's precision unless it would round a positive
/// rate to zero, in which case the full rate is shown.
fn format(rate: PositiveFloat, currency: Currency) {
  let assert Ok(amount) =
    rate
    |> positive_float.unwrap
    |> non_negative_float.new

  case formatting.format_currency_amount(currency, amount) {
    "0" -> positive_float.to_string(rate)
    text -> text
  }
}

/// Renders the unit rate and movement in the selected direction, along with
/// the source and age when available. `now` is the current Unix time in
/// milliseconds.
///
/// Clicking the rate dispatches `toggle`. If the reciprocal cannot be
/// represented, the button shows the left-to-right rate and is disabled.
pub fn view(
  quote: Quote,
  rate: PositiveFloat,
  left: Currency,
  right: Currency,
  now: Int,
  toggle: msg,
) -> Element(msg) {
  let reciprocal = positive_float.divide(positive_float.one, rate)
  let #(from, to, value, inverse) = case quote.inverse, reciprocal {
    True, Ok(inverted) -> #(right, left, inverted, True)
    _, _ -> #(left, right, rate, False)
  }
  let direction = case quote.movement, inverse {
    Some(Increased), False | Some(Decreased), True ->
      html.span(
        [
          attribute.class("text-base font-bold text-success"),
          attribute.attribute("aria-label", "Increased"),
        ],
        [html.text("↑")],
      )
    Some(Decreased), False | Some(Increased), True ->
      html.span(
        [
          attribute.class("text-base font-bold text-error"),
          attribute.attribute("aria-label", "Decreased"),
        ],
        [html.text("↓")],
      )
    None, _ -> element.none()
  }
  let text =
    string.concat(["1 ", from.symbol, " ≈ ", format(value, to), " ", to.symbol])

  html.div([attribute.class("quote")], [
    html.button(
      [
        attribute.attribute("title", "Invert unit rate"),
        attribute.disabled(reciprocal == Error(Nil)),
        event.on_click(toggle),
      ],
      [
        // Restart the fade even when consecutive changes have the same direction.
        keyed.element(
          "span",
          [
            attribute.class("direction"),
            attribute.style("--hold", int.to_string(movement_hold_ms) <> "ms"),
            attribute.style("--fade", int.to_string(movement_fade_ms) <> "ms"),
          ],
          [#(int.to_string(quote.revision), direction)],
        ),
        html.text(text),
      ],
    ),
    case quote.provider {
      Some(#(provider, timestamp)) ->
        html.span([attribute.class("provider")], [
          html.text(source.to_string(provider) <> " · " <> age(now, timestamp)),
        ])
      None -> element.none()
    },
  ])
}
