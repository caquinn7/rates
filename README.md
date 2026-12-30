# rates 💹

A cryptocurrency and fiat currency converter with periodic WebSocket quotes, built with [Gleam](https://gleam.run/).
Check it out at [rates.fly.dev](https://rates.fly.dev/?state=v1%3A1-2781%3B1027-2781%3B2010-2781).

![Gleam](https://img.shields.io/badge/gleam-%23ffaff3.svg?style=flat&logo=gleam&logoColor=black)
![Erlang](https://img.shields.io/badge/Erlang-white.svg?style=flat&logo=erlang&logoColor=a90533)
![JavaScript](https://img.shields.io/badge/javascript-%23323330.svg?style=flat&logo=javascript&logoColor=%23F7DF1E)

## Features

- **Inline conversion** lets you edit either amount in a pair to calculate the other. Add more pairs to compare currencies on the same page.
- **Rate updates** use Kraken prices when available and fall back to CoinMarketCap.
- **Unit rates** show the quote source and age when available. Arrows indicate whether the rate rose or fell. Select the rate to invert it without changing the amounts.
- **Copy and share** individual amounts with their copy buttons. **Copy link** saves each currency pair and its left-side amount in the URL’s `state` query parameter. When you open the link, the converter recalculates each right-side amount using the current rate.
- **Theme preferences** in the header follow your system appearance by default. Choose Light or Dark to remember an override in this browser, or System to follow your device again.
- **Market feed** (currently feature-toggled) streams a shared catalog of the top 100 cryptocurrencies with available USD quotes.

## Local development

Requires Gleam, Erlang/OTP, rebar3, Git, Node.js, and npm. CI toolchain versions
are recorded in the repository. [Test workflow](.github/workflows/run-tests.yml)

Install the client npm dependencies from the repo root and rerun this command when they change.

```sh
npm ci --prefix client
```

Set the required variables in `server/.env` using shell assignments, or export
them in your shell.

| Variable | Default | Purpose |
| --- | --- | --- |
| `SECRET_KEY_BASE` | Required | Secret used by Wisp's HTTP handler. |
| `COIN_MARKET_CAP_API_KEY` | Required | API key for the startup catalog, symbol lookups, fallback conversions, and market feed listings. |
| `CRYPTO_LIMIT` | `100` | Maximum results requested per CoinMarketCap cryptocurrency map lookup, including startup and symbol searches. |
| `SUPPORTED_FIAT_SYMBOLS` | `USD` | Comma-separated fiat symbols to include in the catalog. Include `USD` (for example, `USD,EUR,GBP`) because the client requires both BTC and USD to start. |
| `LOG_LEVEL` | `info` | Minimum log level. Values are `error`, `warn`, `info`, and `debug`. |
| `CLIENT_LOG_LEVEL` | `warning` | Minimum browser console log level. Values are `debug`, `info`, `warning` (or `warn`), `error`, and `off`. Unrecognized values use `warning`. |
| `MARKET_FEED_ENABLED` | `false` | Set to `true` to start the shared USD catalog and serve `/ws/market`. |
| `MARKET_CATALOG_CMC_REFRESH_INTERVAL_MS` | `300000` | Positive delay in milliseconds from the end of one market listings fetch attempt to the start of the next. |

Run from the repo root.

```sh
./dev
```

This builds the client assets into `server/priv/static`, loads `server/.env` if
present, and starts the server on port 8080. Open the app once startup completes.
Stop with Ctrl+C and rerun after making changes. [Local app](http://localhost:8080)

The server writes logs to the console and `server/server.log`. Structured
application logs include the component `source` and emitting process `pid`.
Use `LOG_LEVEL=debug` for detailed WebSocket and subscription logs.

## Tests

Run all test suites from the repo root.

```sh
./test
```

This runs `shared` on Erlang and JavaScript, `client` on JavaScript, and `server`
on Erlang. It stops at the first failing suite. Provider calls in the server
tests use fixtures, including local WebSocket servers.

## Architecture

```text
rates/
├── client/    # Lustre browser app compiled to JavaScript
├── server/    # HTTP, WebSocket, and data provider integrations on Erlang/OTP
└── shared/    # Currency types, URL state, and WebSocket message formats
```

### Startup and currency lookup

The currency service loads the initial crypto and fiat catalog from CoinMarketCap
into an ETS-backed repository and starts a symbol cache backed by that repository.
The server connects to Kraken's WebSocket v2 API and starts Mist after the
initial handshake. Discovery of supported Kraken pairs continues asynchronously.

`GET /` serves the converter page as HTML, with the currency catalog and initial
converter settings embedded as JSON for the Lustre app. It restores converters
whose currency IDs exist in the repository and uses the default converter when
none can be restored.

`GET /api/currencies?symbol=BTC` looks up currencies by symbol. On a cache miss,
it fetches matching cryptocurrencies from CoinMarketCap and stores them in the
same repository that rate subscribers use to look up currency IDs. These entries
remain in memory for the lifetime of the currency store.

### Rate flow

```mermaid
flowchart LR
    Browser[Browser converter] -->|Subscribe over /ws/converter| Subscriber[Rate subscriber]
    Kraken[Kraken WebSocket] -->|Ticker updates| Session[Kraken session]
    Session -->|Cache prices from confirmed tickers| Prices[Shared ETS price cache]
    Subscriber -->|Read latest cached quote| Prices
    Subscriber -->|Request fallback quote| CMC[CoinMarketCap]
    Subscriber -->|Send initial and scheduled results over /ws/converter| Browser
```

- Each converter WebSocket (`/ws/converter`) has one subscriber actor per
  subscription ID. The Kraken session shares upstream ticker subscriptions
  among rate subscribers and, when enabled, the market catalog. It releases a
  ticker when no process needs it.
- A subscriber tries the first quote immediately. It uses CoinMarketCap when
  the Kraken pair or a usable cached quote is unavailable. It schedules the next
  refresh after 10 seconds for Kraken or 30 seconds for CoinMarketCap and checks
  for a return to Kraken on each CoinMarketCap refresh.
- After a Kraken disconnect, the session rediscovers supported pairs and replays
  remaining interest. Cached quotes retain their provider timestamps across the
  outage. Delisting removes the cached quote. The browser reconnects to
  `/ws/converter` independently and resubscribes its converters.

### Market feed

When `MARKET_FEED_ENABLED=true`, the server runs a shared market catalog for the
top 100 cryptocurrencies by market capitalization, ordered by CoinMarketCap
rank. It loads listings with USD quotes from CoinMarketCap every five minutes
by default and rebuilds the catalog using cached Kraken prices every ten
seconds and after each accepted listings update. Failed listings refreshes keep
the last accepted catalog.

The catalog uses an available Kraken quote unless it is older than 60 seconds
and the CoinMarketCap quote is newer. Each entry carries a USD price, source,
and provider timestamp in Unix milliseconds, or a `null` quote when neither
provider supplies a usable price.

Clients connect to `/ws/market` to receive JSON text frames with `type`,
`version` (1), and `revision` fields.

- A `snapshot` contains the full catalog in `entries` and establishes the
  connection's starting revision.
- A `delta` contains `upserts` and `removed_ids` for the next revision. Apply
  changes by CoinMarketCap ID and reconnect for a fresh snapshot if a revision
  is missed.

The publisher encodes each snapshot and delta once and shares the frames across
connections. Connecting clients receive the current snapshot without triggering
additional provider requests. Slow consumers are disconnected when their
bounded delivery queue overflows. The endpoint returns HTTP 503 while the market
feed is disabled, starting, or unavailable.

### Supervision and recovery

An OTP `RestForOne` root supervisor starts the service registry, currency
service, Kraken session, and runtime supervisor in dependency order. A currency
store or Kraken session failure rebuilds downstream services with fresh handles.
The currency symbol cache can restart independently.

Within the runtime supervisor, Mist and the market feed are isolated
from each other. A market catalog or publisher failure closes the affected
market sockets and retries the pair with exponential backoff from one to 30
seconds. Converter sockets can continue receiving rates during feed recovery.
If the market feed supervisor exhausts its restart budget, the market endpoint
remains unavailable until the application restarts or the runtime supervisor
is rebuilt.

On `SIGTERM`, the application stops Mist before draining the market feed and
then stops Kraken and the currency services. If the root supervisor exits
unexpectedly, the application exits with an error status.

## Tech stack

- Browser UI uses [Lustre](https://github.com/lustre-labs/lustre), JavaScript FFI, [Tailwind CSS](https://tailwindcss.com/), and [daisyUI](https://daisyui.com/).
- The server uses [Wisp](https://github.com/gleam-wisp/wisp), [Mist](https://github.com/rawhat/mist), [Gleam OTP](https://github.com/gleam-lang/otp), and glight for structured logging.
- Market data comes from the [Kraken WebSocket API](https://docs.kraken.com/api/) and the [CoinMarketCap API](https://coinmarketcap.com/api/).
- The [Dockerfile](Dockerfile) packages the compiled server and browser assets for deployment on [Fly.io](https://fly.io/).
