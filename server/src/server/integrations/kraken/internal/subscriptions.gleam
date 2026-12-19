//// Pure state machine for Kraken ticker subscriptions, reference counting,
//// instrument membership tracking, one-in-flight request batching, and
//// rate-limit cooldown backoff.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
import gleam/string
import server/integrations/kraken/internal/request.{type Method}
import server/integrations/kraken/internal/response.{
  type InstrumentPair, type Rejection, AlreadyUnsubscribed, OtherRejection,
  RateLimited,
}

const ticker_send_interval_ms = 100

const ticker_ack_timeout_ms = 5000

const ticker_cooldown_base_ms = 1000

const ticker_cooldown_max_ms = 30_000

/// Pure state for Kraken ticker subscriptions and single-batch request pacing.
pub opaque type Subscriptions {
  Subscriptions(
    /// Eligible symbols from the latest instrument data, kept across reconnects.
    /// `None` until the first instrument snapshot.
    supported_symbols: Option(Set(String)),
    /// Client interest and upstream status, keyed by symbol.
    entries: Dict(String, TickerSubscription),
    /// ID for the next ticker request. The sequence spans reconnects.
    next_request_id: Int,
    /// Current state of the single-batch ticker request state machine.
    request_state: RequestState,
    /// Duration in milliseconds to use when the next rate-limit cooldown starts.
    next_cooldown_ms: Int,
  )
}

/// Client interest and the current upstream status for one ticker.
type TickerSubscription {
  TickerSubscription(
    /// Number of clients interested in this symbol. Upstream state can outlive
    /// the final reference until the ticker is removed.
    reference_count: Int,
    status: TickerStatus,
  )
}

/// The upstream subscription state for a ticker on the current connection.
type TickerStatus {
  /// The symbol has no upstream subscription or outstanding request.
  Idle
  /// The subscribe request awaits a reply. If the pair relisted after the
  /// request was sent, a rejection lets the session try again.
  Subscribing(relisted: Bool)
  /// Kraken has acknowledged the subscription.
  Confirmed
  /// The ticker still exists upstream while its removal awaits a reply.
  Unsubscribing
  /// Kraken rejected the subscribe. Retry after interest or eligibility changes.
  Declined
}

/// Cumulative outcome of replies received for the active ticker batch.
type BatchOutcome {
  BatchSucceeded
  BatchRejected
  BatchRateLimited(affected: Int)
}

/// Lifecycle of the single ticker subscribe or unsubscribe batch allowed at a
/// time on the current connection.
type RequestState {
  /// Allows the next eligible ticker batch to be sent immediately.
  TickerIdle
  /// One ticker batch is awaiting replies and guarded by an acknowledgment
  /// deadline.
  TickerInFlight(
    request_id: Int,
    method: Method,
    awaiting: Set(String),
    outcome: BatchOutcome,
  )
  /// Pauses the next ticker batch for the normal send interval or a rate-limit
  /// cooldown after the previous batch settled.
  TickerWaiting
}

/// Pair membership additions and removals derived from instrument messages.
pub type PairChanges {
  PairChanges(added: Set(String), removed: Set(String))
}

/// A single ticker subscribe or unsubscribe batch ready to be sent upstream.
pub type BatchRequest {
  BatchRequest(
    request_id: Int,
    method: Method,
    symbols: List(String),
    ack_timeout_ms: Int,
  )
}

/// Structured details for logging a rejected ticker request.
pub type RejectionLog {
  RejectionLog(
    method: Method,
    request_id: Int,
    affected_symbols: Int,
    reason: String,
  )
}

/// Structured details for logging a rate-limited ticker batch cooldown.
pub type RateLimitLog {
  RateLimitLog(
    method: Method,
    request_id: Int,
    affected_symbols: Int,
    retry_delay_ms: Int,
  )
}

/// Next side effect requested after settling a ticker reply.
pub type ReplyAction {
  NoAction
  WaitToSend(delay_ms: Int, rate_limited: Option(RateLimitLog))
  Disconnect(reason: String)
}

/// Result of settling a ticker reply against the active batch.
pub type ReplyResult {
  ReplyResult(
    subscriptions: Subscriptions,
    rejected: Option(RejectionLog),
    action: ReplyAction,
  )
}

/// Creates an empty subscription state before the first instrument snapshot.
pub fn new() -> Subscriptions {
  Subscriptions(
    supported_symbols: None,
    entries: dict.new(),
    next_request_id: 0,
    request_state: TickerIdle,
    next_cooldown_ms: ticker_cooldown_base_ms,
  )
}

/// Applies symbol additions and removals from a single owner's interest update.
pub fn apply_interest_changes(
  subscriptions: Subscriptions,
  added added: Set(String),
  removed removed: Set(String),
) -> Subscriptions {
  let subscriptions = set.fold(added, subscriptions, add_interest)
  set.fold(removed, subscriptions, remove_interest)
}

/// Replaces the supported pair registry from a full instrument snapshot.
/// Returns `None` when membership did not change.
pub fn apply_instrument_snapshot(
  subscriptions: Subscriptions,
  instruments: List(InstrumentPair),
) -> #(Subscriptions, Option(PairChanges)) {
  let symbols = list.fold(instruments, set.new(), apply_instrument)
  replace_pairs(subscriptions, symbols)
}

/// Updates the supported pair registry from incremental instrument changes.
/// Returns `None` when membership did not change.
pub fn apply_instrument_update(
  subscriptions: Subscriptions,
  instruments: List(InstrumentPair),
) -> #(Subscriptions, Option(PairChanges)) {
  let current = option.unwrap(subscriptions.supported_symbols, set.new())
  let symbols = list.fold(instruments, current, apply_instrument)
  replace_pairs(subscriptions, symbols)
}

/// Returns whether incoming prices for `symbol` should be stored.
pub fn accepts_price(subscriptions: Subscriptions, symbol: String) -> Bool {
  case
    supports(subscriptions, symbol),
    dict.get(subscriptions.entries, symbol)
  {
    True, Ok(TickerSubscription(count, Confirmed)) if count > 0 -> True
    _, _ -> False
  }
}

/// Returns the number of supported, wanted symbols currently waiting to be
/// subscribed.
pub fn pending_subscribe_count(subscriptions: Subscriptions) -> Int {
  let #(adds, _) = ticker_changes(subscriptions)
  list.length(adds)
}

/// Produces the next subscribe or unsubscribe batch when the request state
/// machine is idle and changes are pending. Subscribes take precedence over
/// unsubscribes, and symbols are sorted lexicographically.
pub fn next_batch(
  subscriptions: Subscriptions,
) -> #(Subscriptions, Option(BatchRequest)) {
  case subscriptions.request_state {
    TickerIdle ->
      case ticker_changes(subscriptions) {
        #([], []) -> #(subscriptions, None)
        #([], removes) ->
          start_batch(subscriptions, request.Unsubscribe, removes)
        #(adds, _) -> start_batch(subscriptions, request.Subscribe, adds)
      }
    TickerInFlight(..) | TickerWaiting -> #(subscriptions, None)
  }
}

/// Resolves only the matching members of the active batch. A failure without a
/// symbol applies to the portion that has not yet received a reply.
pub fn settle_reply(
  subscriptions: Subscriptions,
  method: Method,
  request_id: Int,
  symbol: Option(String),
  reply: Result(Nil, Rejection),
) -> ReplyResult {
  case subscriptions.request_state {
    TickerInFlight(current_req_id, current_method, awaiting, outcome)
      if current_req_id == request_id && current_method == method
    -> {
      let affected = case symbol {
        Some(symbol) -> set.intersection(awaiting, set.from_list([symbol]))
        None -> awaiting
      }
      use <- bool.guard(
        set.is_empty(affected),
        ReplyResult(subscriptions:, rejected: None, action: NoAction),
      )

      let subscriptions =
        update_ticker_status(subscriptions, affected, fn(status) {
          case method, reply, status {
            request.Subscribe, Ok(Nil), _ -> Confirmed

            request.Subscribe, Error(RateLimited), _
            | request.Subscribe, Error(_), Subscribing(relisted: True)
            -> Idle

            request.Subscribe, Error(_), _ -> Declined

            request.Unsubscribe, Ok(Nil), _
            | request.Unsubscribe, Error(AlreadyUnsubscribed), _
            -> Idle

            request.Unsubscribe, Error(_), _ -> Confirmed
          }
        })

      let #(rejected, disconnect_reason) = case reply {
        Error(OtherRejection(reason)) -> {
          let rejection_log =
            RejectionLog(
              method:,
              request_id: request_id,
              affected_symbols: set.size(affected),
              reason:,
            )
          let #(_, removals) = ticker_changes(subscriptions)
          let affected_ticker_needs_removal =
            list.any(removals, set.contains(affected, _))

          let disconnect_reason = case
            method == request.Unsubscribe && affected_ticker_needs_removal
          {
            True ->
              Some("Kraken rejected a required ticker unsubscribe: " <> reason)
            False -> None
          }
          #(Some(rejection_log), disconnect_reason)
        }
        _ -> #(None, None)
      }

      case disconnect_reason {
        Some(reason) ->
          ReplyResult(subscriptions:, rejected:, action: Disconnect(reason))
        None -> {
          let outcome = merge_batch_outcome(outcome, reply, set.size(affected))
          let remaining = set.difference(awaiting, affected)

          case set.is_empty(remaining) {
            True -> {
              let #(subscriptions, action) =
                finish_batch(subscriptions, method, request_id, outcome)
              ReplyResult(subscriptions:, rejected:, action:)
            }
            False ->
              ReplyResult(
                subscriptions: Subscriptions(
                  ..subscriptions,
                  request_state: TickerInFlight(
                    request_id: request_id,
                    method:,
                    awaiting: remaining,
                    outcome:,
                  ),
                ),
                rejected:,
                action: NoAction,
              )
          }
        }
      }
    }
    _ -> ReplyResult(subscriptions:, rejected: None, action: NoAction)
  }
}

/// Transitions from `TickerWaiting` back to `TickerIdle` when the send pacing
/// or rate-limit cooldown timer elapses. Returns `None` if not waiting.
pub fn send_ready(subscriptions: Subscriptions) -> Option(Subscriptions) {
  case subscriptions.request_state {
    TickerWaiting ->
      Some(Subscriptions(..subscriptions, request_state: TickerIdle))
    TickerIdle | TickerInFlight(..) -> None
  }
}

/// Returns a disconnect reason when the acknowledgment deadline expires for the
/// currently in-flight request ID, or `None` for stale deadlines.
pub fn ack_deadline_expired(
  subscriptions: Subscriptions,
  request_id: Int,
) -> Option(String) {
  case subscriptions.request_state {
    TickerInFlight(current_req_id, ..) if current_req_id == request_id ->
      Some(
        "Kraken ticker acknowledgment deadline exceeded for request "
        <> int.to_string(request_id),
      )
    _ -> None
  }
}

/// Resets per-connection subscription and request state on disconnect while
/// preserving client reference counts, supported symbols, and `next_request_id`.
pub fn reset_connection(subscriptions: Subscriptions) -> Subscriptions {
  let entries =
    subscriptions.entries
    |> dict.filter(fn(_, subscription) { subscription.reference_count > 0 })
    |> dict.map_values(fn(_, subscription) {
      TickerSubscription(..subscription, status: Idle)
    })

  Subscriptions(
    ..subscriptions,
    entries:,
    request_state: TickerIdle,
    next_cooldown_ms: ticker_cooldown_base_ms,
  )
}

fn replace_pairs(
  subscriptions: Subscriptions,
  symbols: Set(String),
) -> #(Subscriptions, Option(PairChanges)) {
  // Metadata-only updates leave membership alone.
  use <- bool.guard(subscriptions.supported_symbols == Some(symbols), #(
    subscriptions,
    None,
  ))

  let previous = option.unwrap(subscriptions.supported_symbols, set.new())
  let added = set.difference(symbols, previous)
  let removed = set.difference(previous, symbols)

  let subscriptions =
    update_ticker_status(subscriptions, added, fn(status) {
      case status {
        Declined -> Idle
        Subscribing(_) -> Subscribing(relisted: True)
        _ -> status
      }
    })

  #(
    Subscriptions(..subscriptions, supported_symbols: Some(symbols)),
    Some(PairChanges(added:, removed:)),
  )
}

fn apply_instrument(symbols: Set(String), pair: InstrumentPair) -> Set(String) {
  case pair.status {
    "delisted" -> set.delete(symbols, pair.symbol)
    _ -> set.insert(symbols, pair.symbol)
  }
}

fn supports(subscriptions: Subscriptions, symbol: String) -> Bool {
  case subscriptions.supported_symbols {
    Some(symbols) -> set.contains(symbols, symbol)
    None -> False
  }
}

/// Counts an owner's interest even if the pair was delisted between lookup
/// and `ReplaceTickerInterests`, so removing that interest later decrements
/// the same count.
fn add_interest(subscriptions: Subscriptions, symbol: String) -> Subscriptions {
  let entries =
    dict.upsert(subscriptions.entries, symbol, fn(subscription) {
      case subscription {
        Some(TickerSubscription(count, status)) ->
          TickerSubscription(count + 1, status)
        None -> TickerSubscription(1, Idle)
      }
    })

  Subscriptions(..subscriptions, entries:)
}

fn remove_interest(
  subscriptions: Subscriptions,
  symbol: String,
) -> Subscriptions {
  case dict.get(subscriptions.entries, symbol) {
    Ok(TickerSubscription(count, status)) if count > 0 ->
      put_subscription(
        subscriptions,
        symbol,
        TickerSubscription(count - 1, status),
      )
    _ -> subscriptions
  }
}

fn put_subscription(
  subscriptions: Subscriptions,
  symbol: String,
  subscription: TickerSubscription,
) -> Subscriptions {
  let entries = case subscription {
    TickerSubscription(0, Idle) | TickerSubscription(0, Declined) ->
      dict.delete(subscriptions.entries, symbol)
    _ -> dict.insert(subscriptions.entries, symbol, subscription)
  }
  Subscriptions(..subscriptions, entries:)
}

/// Compares current eligible interest with Kraken's last confirmed state.
/// An in-flight operation settles before another can be sent for that symbol.
fn ticker_changes(
  subscriptions: Subscriptions,
) -> #(List(String), List(String)) {
  dict.fold(subscriptions.entries, #([], []), fn(changes, symbol, subscription) {
    let #(adds, removes) = changes
    let wanted =
      subscription.reference_count > 0 && supports(subscriptions, symbol)
    case subscription.status, wanted {
      Idle, True -> #([symbol, ..adds], removes)
      Confirmed, False -> #(adds, [symbol, ..removes])
      _, _ -> changes
    }
  })
}

fn start_batch(
  subscriptions: Subscriptions,
  method: Method,
  symbols: List(String),
) -> #(Subscriptions, Option(BatchRequest)) {
  let request_id = subscriptions.next_request_id
  let symbols = list.sort(symbols, string.compare)
  let status = case method {
    request.Subscribe -> Subscribing(relisted: False)
    request.Unsubscribe -> Unsubscribing
  }
  let awaiting = set.from_list(symbols)
  let subscriptions =
    update_ticker_status(subscriptions, awaiting, fn(_) { status })

  #(
    Subscriptions(
      ..subscriptions,
      next_request_id: request_id + 1,
      request_state: TickerInFlight(
        request_id: request_id,
        method:,
        awaiting:,
        outcome: BatchSucceeded,
      ),
    ),
    Some(BatchRequest(
      request_id: request_id,
      method:,
      symbols:,
      ack_timeout_ms: ticker_ack_timeout_ms,
    )),
  )
}

fn update_ticker_status(
  subscriptions: Subscriptions,
  symbols: Set(String),
  update: fn(TickerStatus) -> TickerStatus,
) -> Subscriptions {
  set.fold(symbols, subscriptions, fn(subscriptions, symbol) {
    case dict.get(subscriptions.entries, symbol) {
      Ok(subscription) ->
        put_subscription(
          subscriptions,
          symbol,
          TickerSubscription(
            ..subscription,
            status: update(subscription.status),
          ),
        )
      Error(Nil) -> subscriptions
    }
  })
}

fn merge_batch_outcome(
  outcome: BatchOutcome,
  reply: Result(Nil, Rejection),
  affected_count: Int,
) -> BatchOutcome {
  case outcome, reply {
    BatchRateLimited(previous), Error(RateLimited) ->
      BatchRateLimited(previous + affected_count)
    _, Error(RateLimited) -> BatchRateLimited(affected_count)
    BatchRateLimited(_), _ -> outcome
    _, Error(OtherRejection(_)) -> BatchRejected
    BatchRejected, _ -> BatchRejected
    BatchSucceeded, Ok(Nil) | BatchSucceeded, Error(AlreadyUnsubscribed) ->
      BatchSucceeded
  }
}

fn finish_batch(
  subscriptions: Subscriptions,
  method: Method,
  request_id: Int,
  outcome: BatchOutcome,
) -> #(Subscriptions, ReplyAction) {
  let #(delay_ms, next_cooldown_ms, rate_limited) = case outcome {
    BatchSucceeded -> #(ticker_send_interval_ms, ticker_cooldown_base_ms, None)
    BatchRejected -> #(
      ticker_send_interval_ms,
      subscriptions.next_cooldown_ms,
      None,
    )
    BatchRateLimited(affected) -> {
      let delay = subscriptions.next_cooldown_ms
      let log =
        RateLimitLog(
          method:,
          request_id: request_id,
          affected_symbols: affected,
          retry_delay_ms: delay,
        )
      #(delay, int.min(delay * 2, ticker_cooldown_max_ms), Some(log))
    }
  }

  #(
    Subscriptions(
      ..subscriptions,
      request_state: TickerWaiting,
      next_cooldown_ms:,
    ),
    WaitToSend(delay_ms:, rate_limited:),
  )
}
