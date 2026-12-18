import gleam/list
import gleam/option.{None, Some}
import gleam/set
import server/integrations/kraken/internal/request.{Subscribe, Unsubscribe}
import server/integrations/kraken/internal/response.{
  AlreadyUnsubscribed, InstrumentPair, OtherRejection, RateLimited,
}
import server/integrations/kraken/internal/subscriptions.{
  type Subscriptions, BatchRequest, Disconnect, NoAction, PairChanges,
  RateLimitLog, RejectionLog, ReplyResult, WaitToSend,
}

fn with_supported(symbols: List(String)) -> Subscriptions {
  let pairs =
    list.map(symbols, fn(symbol) { InstrumentPair(symbol:, status: "online") })
  let #(subs, _) =
    subscriptions.apply_instrument_snapshot(subscriptions.new(), pairs)
  subs
}

fn confirm_batch(subs: Subscriptions, req_id: Int, symbols: List(String)) {
  case symbols {
    [] -> subs
    [symbol] -> {
      let assert ReplyResult(
        subscriptions: subs,
        rejected: None,
        action: WaitToSend(delay_ms: 100, rate_limited: None),
      ) =
        subscriptions.settle_reply(
          subs,
          Subscribe,
          req_id,
          Some(symbol),
          Ok(Nil),
        )
      let assert Some(subs) = subscriptions.send_ready(subs)
      subs
    }
    [symbol, ..rest] -> {
      let assert ReplyResult(
        subscriptions: subs,
        rejected: None,
        action: NoAction,
      ) =
        subscriptions.settle_reply(
          subs,
          Subscribe,
          req_id,
          Some(symbol),
          Ok(Nil),
        )
      confirm_batch(subs, req_id, rest)
    }
  }
}

pub fn shared_reference_counts_and_accepts_price_gating_test() {
  let subs =
    subscriptions.new()
    |> subscriptions.apply_interest_changes(
      added: set.from_list(["BTC/USD"]),
      removed: set.new(),
    )

  assert !subscriptions.accepts_price(subs, "BTC/USD")
  assert subscriptions.pending_subscribe_count(subs) == 0

  let #(subs, changes) =
    subscriptions.apply_instrument_snapshot(subs, [
      InstrumentPair(symbol: "BTC/USD", status: "online"),
    ])
  assert changes
    == Some(PairChanges(added: set.from_list(["BTC/USD"]), removed: set.new()))
  assert subscriptions.pending_subscribe_count(subs) == 1

  // Second owner adds interest for the same symbol.
  let subs =
    subscriptions.apply_interest_changes(
      subs,
      added: set.from_list(["BTC/USD"]),
      removed: set.new(),
    )

  let #(subs, batch) = subscriptions.next_batch(subs)
  assert batch
    == Some(BatchRequest(
      request_id: 0,
      method: Subscribe,
      symbols: ["BTC/USD"],
      ack_timeout_ms: 5000,
    ))
  assert !subscriptions.accepts_price(subs, "BTC/USD")

  let subs = confirm_batch(subs, 0, ["BTC/USD"])
  assert subscriptions.accepts_price(subs, "BTC/USD")

  // Removing one of two owners keeps the subscription active.
  let subs =
    subscriptions.apply_interest_changes(
      subs,
      added: set.new(),
      removed: set.from_list(["BTC/USD"]),
    )
  assert subscriptions.accepts_price(subs, "BTC/USD")
  let #(subs, batch) = subscriptions.next_batch(subs)
  assert batch == None

  // Removing the last owner stops accepting prices and queues unsubscribe.
  let subs =
    subscriptions.apply_interest_changes(
      subs,
      added: set.new(),
      removed: set.from_list(["BTC/USD"]),
    )
  assert !subscriptions.accepts_price(subs, "BTC/USD")
  let #(_, batch) = subscriptions.next_batch(subs)
  assert batch
    == Some(BatchRequest(
      request_id: 1,
      method: Unsubscribe,
      symbols: ["BTC/USD"],
      ack_timeout_ms: 5000,
    ))
}

pub fn delisted_interest_retention_and_pair_changes_test() {
  let subs =
    with_supported(["BTC/USD", "ETH/USD"])
    |> subscriptions.apply_interest_changes(
      added: set.from_list(["BTC/USD"]),
      removed: set.new(),
    )

  // Metadata-only update reports no membership changes.
  let #(subs, changes) =
    subscriptions.apply_instrument_update(subs, [
      InstrumentPair(symbol: "BTC/USD", status: "reduce_only"),
    ])
  assert changes == None

  let #(subs, _) = subscriptions.next_batch(subs)
  let subs = confirm_batch(subs, 0, ["BTC/USD"])
  assert subscriptions.accepts_price(subs, "BTC/USD")

  // Delisting removes the pair, blocks prices, and queues unsubscribe.
  let #(subs, changes) =
    subscriptions.apply_instrument_update(subs, [
      InstrumentPair(symbol: "BTC/USD", status: "delisted"),
    ])
  assert changes
    == Some(PairChanges(added: set.new(), removed: set.from_list(["BTC/USD"])))
  assert !subscriptions.accepts_price(subs, "BTC/USD")

  let #(subs, batch) = subscriptions.next_batch(subs)
  assert batch
    == Some(BatchRequest(
      request_id: 1,
      method: Unsubscribe,
      symbols: ["BTC/USD"],
      ack_timeout_ms: 5000,
    ))

  let assert ReplyResult(
    subscriptions: subs,
    rejected: None,
    action: WaitToSend(delay_ms: 100, rate_limited: None),
  ) = subscriptions.settle_reply(subs, Unsubscribe, 1, Some("BTC/USD"), Ok(Nil))
  let assert Some(subs) = subscriptions.send_ready(subs)

  // Relisting restores subscription because owner interest was retained.
  let #(subs, changes) =
    subscriptions.apply_instrument_update(subs, [
      InstrumentPair(symbol: "BTC/USD", status: "online"),
    ])
  assert changes
    == Some(PairChanges(added: set.from_list(["BTC/USD"]), removed: set.new()))

  let #(_, batch) = subscriptions.next_batch(subs)
  assert batch
    == Some(BatchRequest(
      request_id: 2,
      method: Subscribe,
      symbols: ["BTC/USD"],
      ack_timeout_ms: 5000,
    ))
}

pub fn relisting_declined_and_subscribing_pairs_test() {
  let subs =
    with_supported(["BTC/USD", "ETH/USD"])
    |> subscriptions.apply_interest_changes(
      added: set.from_list(["BTC/USD"]),
      removed: set.new(),
    )

  // Declined subscribe is not retried until relisted.
  let #(subs, _) = subscriptions.next_batch(subs)
  let assert ReplyResult(
    subscriptions: subs,
    rejected: Some(RejectionLog(
      method: Subscribe,
      request_id: 0,
      affected_symbols: 1,
      reason: "Currency pair not supported",
    )),
    action: WaitToSend(delay_ms: 100, rate_limited: None),
  ) =
    subscriptions.settle_reply(
      subs,
      Subscribe,
      0,
      Some("BTC/USD"),
      Error(OtherRejection("Currency pair not supported")),
    )
  let assert Some(subs) = subscriptions.send_ready(subs)
  let #(subs, batch) = subscriptions.next_batch(subs)
  assert batch == None

  // Delist then relist clears Declined back to Idle.
  let #(subs, _) =
    subscriptions.apply_instrument_update(subs, [
      InstrumentPair(symbol: "BTC/USD", status: "delisted"),
    ])
  let #(subs, _) =
    subscriptions.apply_instrument_update(subs, [
      InstrumentPair(symbol: "BTC/USD", status: "online"),
    ])
  let #(subs, batch) = subscriptions.next_batch(subs)
  assert batch
    == Some(BatchRequest(
      request_id: 1,
      method: Subscribe,
      symbols: ["BTC/USD"],
      ack_timeout_ms: 5000,
    ))

  // Delist then relist while Subscribing marks relisted: True so rejection
  // returns to Idle instead of Declined.
  let #(subs, _) =
    subscriptions.apply_instrument_update(subs, [
      InstrumentPair(symbol: "BTC/USD", status: "delisted"),
    ])
  let #(subs, _) =
    subscriptions.apply_instrument_update(subs, [
      InstrumentPair(symbol: "BTC/USD", status: "online"),
    ])
  let assert ReplyResult(
    subscriptions: subs,
    rejected: Some(_),
    action: WaitToSend(delay_ms: 100, rate_limited: None),
  ) =
    subscriptions.settle_reply(
      subs,
      Subscribe,
      1,
      Some("BTC/USD"),
      Error(OtherRejection("Temporary error")),
    )
  let assert Some(subs) = subscriptions.send_ready(subs)
  let #(_, batch) = subscriptions.next_batch(subs)
  assert batch
    == Some(BatchRequest(
      request_id: 2,
      method: Subscribe,
      symbols: ["BTC/USD"],
      ack_timeout_ms: 5000,
    ))
}

pub fn zero_count_pruning_on_removal_and_reset_connection_test() {
  let subs =
    with_supported(["BTC/USD", "ETH/USD"])
    |> subscriptions.apply_interest_changes(
      added: set.from_list(["BTC/USD", "ETH/USD"]),
      removed: set.new(),
    )

  let #(subs, _) = subscriptions.next_batch(subs)
  let assert ReplyResult(
    subscriptions: subs,
    rejected: Some(_),
    action: NoAction,
  ) =
    subscriptions.settle_reply(
      subs,
      Subscribe,
      0,
      Some("BTC/USD"),
      Error(OtherRejection("rejected")),
    )
  let assert ReplyResult(
    subscriptions: subs,
    rejected: None,
    action: WaitToSend(delay_ms: 100, rate_limited: None),
  ) = subscriptions.settle_reply(subs, Subscribe, 0, Some("ETH/USD"), Ok(Nil))
  let assert Some(subs) = subscriptions.send_ready(subs)

  // Dropping the last reference to Declined BTC/USD prunes it; re-adding
  // interest starts fresh as Idle so it is retried.
  let subs =
    subscriptions.apply_interest_changes(
      subs,
      added: set.new(),
      removed: set.from_list(["BTC/USD"]),
    )
  let subs =
    subscriptions.apply_interest_changes(
      subs,
      added: set.from_list(["BTC/USD"]),
      removed: set.new(),
    )

  // Drop last reference to Confirmed ETH/USD, then disconnect before
  // unsubscribing. reset_connection should prune ETH/USD and keep BTC/USD.
  let subs =
    subscriptions.apply_interest_changes(
      subs,
      added: set.new(),
      removed: set.from_list(["ETH/USD"]),
    )
  let subs = subscriptions.reset_connection(subs)

  assert subscriptions.pending_subscribe_count(subs) == 1
  let #(_, batch) = subscriptions.next_batch(subs)
  assert batch
    == Some(BatchRequest(
      request_id: 1,
      method: Subscribe,
      symbols: ["BTC/USD"],
      ack_timeout_ms: 5000,
    ))
}

pub fn batch_ordering_coalescing_and_monotonic_req_id_test() {
  let subs =
    with_supported(["ADA/USD", "BTC/USD", "ETH/USD", "SOL/USD"])
    |> subscriptions.apply_interest_changes(
      added: set.from_list(["ETH/USD"]),
      removed: set.new(),
    )

  let #(subs, _) = subscriptions.next_batch(subs)
  let subs = confirm_batch(subs, 0, ["ETH/USD"])

  // Both adds and removes pending: adds win and are sorted lexicographically.
  let subs =
    subscriptions.apply_interest_changes(
      subs,
      added: set.from_list(["SOL/USD", "ADA/USD"]),
      removed: set.from_list(["ETH/USD"]),
    )
  let #(subs, batch) = subscriptions.next_batch(subs)
  assert batch
    == Some(BatchRequest(
      request_id: 1,
      method: Subscribe,
      symbols: ["ADA/USD", "SOL/USD"],
      ack_timeout_ms: 5000,
    ))

  // While in flight, next_batch returns None and new interest coalesces.
  let subs =
    subscriptions.apply_interest_changes(
      subs,
      added: set.from_list(["BTC/USD"]),
      removed: set.new(),
    )
  let #(subs, batch) = subscriptions.next_batch(subs)
  assert batch == None

  let assert ReplyResult(subscriptions: subs, rejected: None, action: NoAction) =
    subscriptions.settle_reply(subs, Subscribe, 1, Some("ADA/USD"), Ok(Nil))
  let assert ReplyResult(
    subscriptions: subs,
    rejected: None,
    action: WaitToSend(delay_ms: 100, rate_limited: None),
  ) = subscriptions.settle_reply(subs, Subscribe, 1, Some("SOL/USD"), Ok(Nil))

  // While waiting, next_batch still returns None.
  let #(subs, batch) = subscriptions.next_batch(subs)
  assert batch == None

  // After send_ready, coalesced subscribe runs before the pending unsubscribe.
  let assert Some(subs) = subscriptions.send_ready(subs)
  let #(subs, batch) = subscriptions.next_batch(subs)
  assert batch
    == Some(BatchRequest(
      request_id: 2,
      method: Subscribe,
      symbols: ["BTC/USD"],
      ack_timeout_ms: 5000,
    ))
  let subs = confirm_batch(subs, 2, ["BTC/USD"])

  // Now the pending unsubscribe runs.
  let #(subs, batch) = subscriptions.next_batch(subs)
  assert batch
    == Some(BatchRequest(
      request_id: 3,
      method: Unsubscribe,
      symbols: ["ETH/USD"],
      ack_timeout_ms: 5000,
    ))

  // Resetting connection keeps req_id monotonic.
  let subs = subscriptions.reset_connection(subs)
  let #(_, batch) = subscriptions.next_batch(subs)
  assert batch
    == Some(BatchRequest(
      request_id: 4,
      method: Subscribe,
      symbols: ["ADA/USD", "BTC/USD", "SOL/USD"],
      ack_timeout_ms: 5000,
    ))
}

pub fn partial_reply_precedence_and_rate_limit_summing_test() {
  let subs =
    with_supported(["ADA/USD", "BTC/USD", "ETH/USD", "SOL/USD"])
    |> subscriptions.apply_interest_changes(
      added: set.from_list(["ADA/USD", "BTC/USD", "ETH/USD", "SOL/USD"]),
      removed: set.new(),
    )

  let #(subs, _) = subscriptions.next_batch(subs)

  // 1) Ok(Nil) for ADA/USD
  let assert ReplyResult(subscriptions: subs, rejected: None, action: NoAction) =
    subscriptions.settle_reply(subs, Subscribe, 0, Some("ADA/USD"), Ok(Nil))

  // 2) OtherRejection for BTC/USD
  let assert ReplyResult(
    subscriptions: subs,
    rejected: Some(RejectionLog(
      method: Subscribe,
      request_id: 0,
      affected_symbols: 1,
      reason: "invalid pair",
    )),
    action: NoAction,
  ) =
    subscriptions.settle_reply(
      subs,
      Subscribe,
      0,
      Some("BTC/USD"),
      Error(OtherRejection("invalid pair")),
    )

  // 3) RateLimited for ETH/USD
  let assert ReplyResult(subscriptions: subs, rejected: None, action: NoAction) =
    subscriptions.settle_reply(
      subs,
      Subscribe,
      0,
      Some("ETH/USD"),
      Error(RateLimited),
    )

  // 4) Symbolless RateLimited settles remaining SOL/USD; total affected = 2.
  let assert ReplyResult(
    subscriptions: subs,
    rejected: None,
    action: WaitToSend(
      delay_ms: 1000,
      rate_limited: Some(RateLimitLog(
        method: Subscribe,
        request_id: 0,
        affected_symbols: 2,
        retry_delay_ms: 1000,
      )),
    ),
  ) = subscriptions.settle_reply(subs, Subscribe, 0, None, Error(RateLimited))

  assert subscriptions.accepts_price(subs, "ADA/USD")
  assert !subscriptions.accepts_price(subs, "BTC/USD")

  // After cooldown, only the rate-limited symbols are retried.
  let assert Some(subs) = subscriptions.send_ready(subs)
  let #(_, batch) = subscriptions.next_batch(subs)
  assert batch
    == Some(BatchRequest(
      request_id: 1,
      method: Subscribe,
      symbols: ["ETH/USD", "SOL/USD"],
      ack_timeout_ms: 5000,
    ))
}

pub fn cooldown_doubling_capping_and_reset_on_clean_batch_test() {
  let subs =
    with_supported(["BTC/USD"])
    |> subscriptions.apply_interest_changes(
      added: set.from_list(["BTC/USD"]),
      removed: set.new(),
    )

  // Helper loop over expected rate-limit delays: 1000 -> 2000 -> 4000 -> 8000 -> 16000 -> 30000 -> 30000
  let subs =
    expect_rate_limited_delays(subs, 0, [
      1000, 2000, 4000, 8000, 16_000, 30_000, 30_000,
    ])

  // A rejected batch uses normal 100ms pacing and does NOT reset next_cooldown_ms.
  let subs =
    subscriptions.apply_interest_changes(
      subs,
      added: set.from_list(["ETH/USD"]),
      removed: set.new(),
    )
  let #(subs, _) =
    subscriptions.apply_instrument_update(subs, [
      InstrumentPair(symbol: "ETH/USD", status: "online"),
    ])
  let #(subs, batch) = subscriptions.next_batch(subs)
  let assert Some(BatchRequest(request_id: req_id, ..)) = batch
  let assert ReplyResult(
    subscriptions: subs,
    rejected: Some(_),
    action: NoAction,
  ) =
    subscriptions.settle_reply(
      subs,
      Subscribe,
      req_id,
      Some("ETH/USD"),
      Error(OtherRejection("bad")),
    )
  let assert ReplyResult(
    subscriptions: subs,
    rejected: None,
    action: WaitToSend(delay_ms: 100, rate_limited: None),
  ) =
    subscriptions.settle_reply(
      subs,
      Subscribe,
      req_id,
      Some("BTC/USD"),
      Ok(Nil),
    )
  let assert Some(subs) = subscriptions.send_ready(subs)

  // Next rate-limited batch still starts at the capped 30_000ms.
  let subs =
    subscriptions.apply_interest_changes(
      subs,
      added: set.new(),
      removed: set.from_list(["BTC/USD"]),
    )
  let #(subs, batch) = subscriptions.next_batch(subs)
  let assert Some(BatchRequest(request_id: req_id, method: Unsubscribe, ..)) =
    batch
  let assert ReplyResult(
    subscriptions: subs,
    rejected: None,
    action: WaitToSend(
      delay_ms: 30_000,
      rate_limited: Some(RateLimitLog(retry_delay_ms: 30_000, ..)),
    ),
  ) =
    subscriptions.settle_reply(
      subs,
      Unsubscribe,
      req_id,
      Some("BTC/USD"),
      Error(RateLimited),
    )
  let assert Some(subs) = subscriptions.send_ready(subs)

  // A clean batch (AlreadyUnsubscribed) resets cooldown back to 1000ms.
  let #(subs, batch) = subscriptions.next_batch(subs)
  let assert Some(BatchRequest(request_id: req_id, method: Unsubscribe, ..)) =
    batch
  let assert ReplyResult(
    subscriptions: subs,
    rejected: None,
    action: WaitToSend(delay_ms: 100, rate_limited: None),
  ) =
    subscriptions.settle_reply(
      subs,
      Unsubscribe,
      req_id,
      Some("BTC/USD"),
      Error(AlreadyUnsubscribed),
    )
  let assert Some(subs) = subscriptions.send_ready(subs)

  // Re-subscribing and getting rate-limited now uses 1000ms again.
  let subs =
    subscriptions.apply_interest_changes(
      subs,
      added: set.from_list(["BTC/USD"]),
      removed: set.new(),
    )
  let #(subs, batch) = subscriptions.next_batch(subs)
  let assert Some(BatchRequest(request_id: req_id, method: Subscribe, ..)) =
    batch
  let assert ReplyResult(
    rejected: None,
    action: WaitToSend(
      delay_ms: 1000,
      rate_limited: Some(RateLimitLog(retry_delay_ms: 1000, ..)),
    ),
    ..,
  ) =
    subscriptions.settle_reply(
      subs,
      Subscribe,
      req_id,
      Some("BTC/USD"),
      Error(RateLimited),
    )
}

fn expect_rate_limited_delays(
  subs: Subscriptions,
  expected_req_id: Int,
  delays: List(Int),
) -> Subscriptions {
  case delays {
    [] -> subs
    [expected_delay, ..rest] -> {
      let #(subs, batch) = subscriptions.next_batch(subs)
      assert batch
        == Some(BatchRequest(
          request_id: expected_req_id,
          method: Subscribe,
          symbols: ["BTC/USD"],
          ack_timeout_ms: 5000,
        ))
      let assert ReplyResult(
        subscriptions: subs,
        rejected: None,
        action: WaitToSend(
          delay_ms:,
          rate_limited: Some(RateLimitLog(retry_delay_ms:, ..)),
        ),
      ) =
        subscriptions.settle_reply(
          subs,
          Subscribe,
          expected_req_id,
          Some("BTC/USD"),
          Error(RateLimited),
        )
      assert delay_ms == expected_delay
      assert retry_delay_ms == expected_delay
      let assert Some(subs) = subscriptions.send_ready(subs)
      expect_rate_limited_delays(subs, expected_req_id + 1, rest)
    }
  }
}

pub fn unsubscribe_rejection_required_vs_non_required_test() {
  let subs =
    with_supported(["BTC/USD"])
    |> subscriptions.apply_interest_changes(
      added: set.from_list(["BTC/USD"]),
      removed: set.new(),
    )
  let #(subs, _) = subscriptions.next_batch(subs)
  let subs = confirm_batch(subs, 0, ["BTC/USD"])

  // Remove interest -> unsubscribe in flight.
  let subs =
    subscriptions.apply_interest_changes(
      subs,
      added: set.new(),
      removed: set.from_list(["BTC/USD"]),
    )
  let #(subs, batch) = subscriptions.next_batch(subs)
  assert batch
    == Some(BatchRequest(
      request_id: 1,
      method: Unsubscribe,
      symbols: ["BTC/USD"],
      ack_timeout_ms: 5000,
    ))

  // Case 1: Still unwanted when OtherRejection arrives -> Disconnect.
  let assert ReplyResult(
    rejected: Some(RejectionLog(
      method: Unsubscribe,
      request_id: 1,
      affected_symbols: 1,
      reason: "Internal error",
    )),
    action: Disconnect(
      "Kraken rejected a required ticker unsubscribe: Internal error",
    ),
    ..,
  ) =
    subscriptions.settle_reply(
      subs,
      Unsubscribe,
      1,
      Some("BTC/USD"),
      Error(OtherRejection("Internal error")),
    )

  // Case 2: Owner re-adds interest before OtherRejection arrives -> keep
  // connection, symbol returns to Confirmed and accepts prices.
  let subs =
    subscriptions.apply_interest_changes(
      subs,
      added: set.from_list(["BTC/USD"]),
      removed: set.new(),
    )
  let assert ReplyResult(
    subscriptions: subs,
    rejected: Some(RejectionLog(
      method: Unsubscribe,
      request_id: 1,
      affected_symbols: 1,
      reason: "Internal error",
    )),
    action: WaitToSend(delay_ms: 100, rate_limited: None),
  ) =
    subscriptions.settle_reply(
      subs,
      Unsubscribe,
      1,
      Some("BTC/USD"),
      Error(OtherRejection("Internal error")),
    )
  assert subscriptions.accepts_price(subs, "BTC/USD")
}

pub fn ignores_stale_mismatched_replies_and_deadlines_test() {
  let subs =
    with_supported(["BTC/USD", "ETH/USD"])
    |> subscriptions.apply_interest_changes(
      added: set.from_list(["BTC/USD", "ETH/USD"]),
      removed: set.new(),
    )

  // Idle state ignores replies, send_ready, and ack deadlines.
  assert subscriptions.send_ready(subs) == None
  assert subscriptions.ack_deadline_expired(subs, 0) == None
  assert subscriptions.settle_reply(
      subs,
      Subscribe,
      0,
      Some("BTC/USD"),
      Ok(Nil),
    )
    == ReplyResult(subscriptions: subs, rejected: None, action: NoAction)

  let #(subs, _) = subscriptions.next_batch(subs)
  assert subscriptions.send_ready(subs) == None
  assert subscriptions.ack_deadline_expired(subs, 99) == None
  assert subscriptions.ack_deadline_expired(subs, 0)
    == Some("Kraken ticker acknowledgment deadline exceeded for request 0")

  // Wrong req_id, wrong method, and unknown symbol are ignored.
  assert subscriptions.settle_reply(
      subs,
      Subscribe,
      1,
      Some("BTC/USD"),
      Ok(Nil),
    )
    == ReplyResult(subscriptions: subs, rejected: None, action: NoAction)
  assert subscriptions.settle_reply(
      subs,
      Unsubscribe,
      0,
      Some("BTC/USD"),
      Ok(Nil),
    )
    == ReplyResult(subscriptions: subs, rejected: None, action: NoAction)
  assert subscriptions.settle_reply(
      subs,
      Subscribe,
      0,
      Some("SOL/USD"),
      Ok(Nil),
    )
    == ReplyResult(subscriptions: subs, rejected: None, action: NoAction)

  // Settle BTC/USD, then duplicate BTC/USD reply is ignored.
  let assert ReplyResult(subscriptions: subs, rejected: None, action: NoAction) =
    subscriptions.settle_reply(subs, Subscribe, 0, Some("BTC/USD"), Ok(Nil))
  assert subscriptions.settle_reply(
      subs,
      Subscribe,
      0,
      Some("BTC/USD"),
      Ok(Nil),
    )
    == ReplyResult(subscriptions: subs, rejected: None, action: NoAction)

  // Settling ETH/USD completes the batch; Waiting ignores ack deadlines.
  let assert ReplyResult(
    subscriptions: subs,
    rejected: None,
    action: WaitToSend(delay_ms: 100, rate_limited: None),
  ) = subscriptions.settle_reply(subs, Subscribe, 0, Some("ETH/USD"), Ok(Nil))
  assert subscriptions.ack_deadline_expired(subs, 0) == None
}
