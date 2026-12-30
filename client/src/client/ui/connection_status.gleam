//// Displays the connection status of the live rate feed.

import client/network/rates
import gleam/int
import lustre/attribute
import lustre/element.{type Element}
import lustre/element/html

/// Renders an animated status dot and label, including the attempt count
/// while reconnecting.
pub fn indicator(status: rates.ConnectionStatus) -> Element(msg) {
  let #(color_class, text) = case status {
    rates.Connected -> #("status-success", "Connected")
    rates.Connecting -> #("status-warning", "Connecting")
    rates.Reconnecting(attempts) -> #(
      "status-error",
      "Reconnecting (" <> int.to_string(attempts) <> ")",
    )
  }

  html.div([attribute.class("connection"), attribute.role("status")], [
    html.div([attribute.class("inline-grid *:[grid-area:1/1]")], [
      html.div([attribute.class("status animate-ping " <> color_class)], []),
      html.div([attribute.class("status " <> color_class)], []),
    ]),
    html.text(text),
  ])
}
