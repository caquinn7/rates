# Server Test Guidelines

Keep individual `server` tests fast (milliseconds, not seconds) and deterministic.

## Keeping Tests Fast

Most slowdowns here come from idle wall-clock waiting: OTP supervision teardown stalls, uninjected production timers, and sleep-based synchronization.

### Scope blocking hooks to a single attempt and drain on teardown

- Never attach an unconditional blocking hook (cleanup hold, blocking logger sink, or paused starter callback) to a supervised factory. Replacement children started after a crash inherit the hook and stall `lifecycle.stop` or `stop_supervisor` until shutdown timeouts expire.
- Scope cleanup holds per attempt (for example `StartCatalog(hold_cleanup: Bool)` in [application_test.gleam](./server/application_test.gleam)) or behind a one-shot gate (as in [market_websocket_test.gleam](./server/web/routes/market_websocket_test.gleam)).
- When a test fixture can block supervised workers on a `Subject`, select on those subjects during teardown and unblock them while waiting for the supervisor `DOWN` monitor (see `stop_feed_supervisor` in [market_feed_test.gleam](./server/market_feed_test.gleam)).

### Inject schedulers instead of waiting on production intervals

Prefer existing test hooks over waiting on `1000ms+` production timers:

- **Kraken session timers**: Pass a manual or scaled `schedule` callback on `session.Config` ([session.gleam](../src/server/integrations/kraken/internal/session.gleam)) to capture discovery, stability, reconnect, ticker ack, and ticker send/cooldown timers (see [kraken_fixture.gleam](./server/support/kraken_fixture.gleam) and [client_recovery_test.gleam](./server/integrations/kraken/client_recovery_test.gleam)). Assert exact production delays (`1000`, `5000`, `10_000`, `30_000`, `60_000`) while triggering timers manually.
- **Market feed retries**: Pass a manual or scaled `schedule_retry` on `market_feed.Config` ([market_feed.gleam](../src/server/market_feed.gleam)). Record raw requested delays on a `Subject` so backoff tests assert exact production values (`1000`, `2000`, ...) while waiting only tens of milliseconds (or manually advancing).
- **Rate subscriber refreshes**: Use `rate_subscriber.start_with_scheduler` ([rate_subscriber.gleam](../src/server/converter/rate_subscriber.gleam)) to trigger refreshes on demand.
- **Market catalog refreshes**: Pass a custom scheduler to `catalog.start_with_dependencies` to capture refresh callbacks rather than waiting on `10_000ms` / `300_000ms` timers.

### Prefer gates and synchronous barriers over sleeps

- **Ordering / in-flight operations**: Replace `process.sleep` with a `Subject` gate (the worker/handler creates `let resume = process.new_subject()`, sends `resume` to the test, and waits on `process.receive(resume, ...)`). See [client_test.gleam](./server/integrations/kraken/client_test.gleam).
- **Negative assertions ("nothing happened")**: Prefer a synchronous barrier followed by `process.receive(..., 0) == Error(Nil)`:
  - Wait for a monitored process exit (`DOWN`) before asserting no retry/attempt was sent.
  - Call `system.get_state(pid)` on an OTP actor to flush preceding messages in its mailbox.
  - Send a follow-up WebSocket frame (e.g. `"not JSON"` → `ProtocolError` in [converter_websocket_test.gleam](./server/web/routes/converter_websocket_test.gleam)) to prove earlier events produced no reply.
- When a timed negative wait is unavoidable, keep it to `25–40ms` instead of `100–250ms`.

### Keep real-time fixture timeouts small with clear margins

- When exercising real socket timers (such as `inactivity_timeout_ms` on Kraken `session.Config` in [client_recovery_test.gleam](./server/integrations/kraken/client_recovery_test.gleam)), keep windows around `50–200ms` with 3–4x relative margins between heartbeat/activity intervals and timeouts rather than `500–800ms`.
- Allow `>= delay_ms - 1` when asserting elapsed milliseconds against `erlang:send_after` / monotonic time.

## Avoiding Flakiness

### Wait for async monitors and links instead of one-shot introspection

- A caller (such as `FeedLauncher` or a watcher) may install `process.monitor` right after `start_child` returns. Poll `monitoring_processes(pid)` with `retry.attempt` rather than doing a one-shot `let assert [watcher] = monitoring_processes(pid)` (see `await_single_monitor` in [application_test.gleam](./server/application_test.gleam) and [market_feed_test.gleam](./server/market_feed_test.gleam)).

### Isolate exits from killed actors and abrupt disconnects

- **Stratus WebSocket clients**: Abrupt Mist restarts or forced server-side closes cause Stratus clients to exit abnormally and crash the linked test process unless unlinked first with `process.unlink(websocket_fixture.pid(client))` (see [application_test.gleam](./server/application_test.gleam) and [market_websocket_test.gleam](./server/web/routes/market_websocket_test.gleam)).
- **Helper processes starting linked actors**: If a test spawns a helper process that calls a `start_*` function and the test later calls `process.kill` on the returned actor, spawn the helper with `process.spawn_unlinked` (and stop it in `exception.defer`) so `Killed` does not propagate into the EUnit test process.

### Monitor before killing or stopping a process

- Install `process.monitor(pid)` *before* calling `process.kill` or sending `shutdown` (or use `observe_exit` / `await_dead`) so fast exits cannot race past the monitor (see [price_store_test.gleam](./server/integrations/kraken/price_store_test.gleam)).

### Establish ordering with observable barriers

- Before injecting stale/out-of-band messages or asserting absence across concurrent processes, wait for an observable effect (such as a `price_store` update, `has_process_down`, or `mailbox_size(pid) > 0`), or send ordered messages from the same process (see [client_recovery_test.gleam](./server/integrations/kraken/client_recovery_test.gleam) and [market_feed_test.gleam](./server/market_feed_test.gleam)).

### Isolate log assertions and always unwind suspensions

- Use `logger.factory_with_sink` instead of global Erlang `logger` handlers so background processes from other tests do not pollute log assertions.
- Always pair `system.suspend` / `suspend_process` or held `resume` subjects with `exception.defer` so a failed assertion never leaves a frozen supervisor hanging teardown.
