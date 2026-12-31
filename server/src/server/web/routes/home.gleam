import gleam/json
import gleam/list
import gleam/string
import lustre/attribute
import lustre/element.{type Element}
import lustre/element/html
import shared/client_log_level.{type Level}
import shared/converter_state.{type ConverterState}
import shared/currency.{type Currency}
import shared/page_data.{type PageData, PageData}
import wisp.{type Response}

pub fn get(
  currencies: List(Currency),
  saved_converters: List(ConverterState),
  client_log_level: Level,
) -> Response {
  resolve_page_data(currencies, saved_converters, client_log_level)
  |> page_data.encode
  |> json.to_string
  |> page_scaffold
  |> element.to_document_string
  |> wisp.html_body(wisp.response(200), _)
}

pub fn resolve_page_data(
  currencies: List(Currency),
  saved_converters: List(ConverterState),
  client_log_level: Level,
) -> PageData {
  let converters = case filter_valid_converters(saved_converters, currencies) {
    [] -> [converter_state.default_converter]
    valid -> valid
  }
  PageData(currencies:, converters:, client_log_level:)
}

fn filter_valid_converters(
  converters: List(ConverterState),
  currencies: List(Currency),
) {
  let currency_exists = fn(id) {
    list.any(currencies, fn(currency) { currency.id == id })
  }

  list.filter(converters, fn(converter) {
    currency_exists(converter.from) && currency_exists(converter.to)
  })
}

fn page_scaffold(seed_json: String) -> Element(a) {
  html.html([attribute.attribute("lang", "en")], [
    html.head([], [
      html.meta([attribute.attribute("charset", "UTF-8")]),
      html.meta([
        attribute.attribute("content", "width=device-width, initial-scale=1.0"),
        attribute.name("viewport"),
      ]),
      html.title([], "rates"),
      // Apply saved overrides before the stylesheet can paint the system theme.
      html.script(
        [],
        "try {
          const theme = localStorage.getItem('rates.theme');
          if (theme === 'light' || theme === 'dark') {
            document.documentElement.dataset.theme = theme === 'dark' ? 'business' : 'light';
          }
        } catch {}",
      ),
      html.link([
        attribute.rel("icon"),
        attribute.type_("image/svg+xml"),
        attribute.href("/static/icons/exchange.svg"),
      ]),
      html.link([
        attribute.rel("stylesheet"),
        attribute.type_("text/css"),
        attribute.href("/static/client.css"),
      ]),
      html.script(
        [attribute.src("/static/client.js"), attribute.type_("module")],
        "",
      ),
      html.script(
        [attribute.type_("application/json"), attribute.id("model")],
        // Escape '<' for the HTML script context; JSON decoding restores it.
        string.replace(seed_json, "<", "\\u003c"),
      ),
    ]),
    html.body([attribute.class("flex flex-col min-h-screen")], [
      html.div([attribute.id("app")], []),
    ]),
  ])
}
