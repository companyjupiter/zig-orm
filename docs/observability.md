# Query observation and load tests / 관측과 부하 검사

Attach a caller-owned observer to a connection before preparing statements. Keep the observer and context alive until all cursors and statements close.

```zig
const observer = orm.Observer{ .io = init.io, .slow_ms = 100, .emit = Sink.receive };
db.observer = &observer;
```

Implement `fn receive(context: ?*anyopaque, event: orm.Observer.Event) void` on Sink. With slow_ms set, the driver logs operations reaching the threshold in milliseconds. The sink receives every event, including failures. It runs synchronously. Use a bounded queue for asynchronous export and make shared sinks thread-safe.

Timing covers typed run and query, including prepared execution. Reads end on cursor close, so elapsed time includes consumer delays. Raw exec, opening connections and standalone statement preparation are outside this measurement. The observer has no SQL string, bind values, credentials or server message. SQLite's separate opt-in raw trace hook can still expose literals.

Call `const body = try event.otlp(io, allocator);` in an exporter, then free body. It produces a standalone [OTLP JSON](https://opentelemetry.io/docs/specs/otlp/) client span with a fresh trace ID and span ID for POST /v1/traces with Content-Type application/json. The application owns transport, resource enrichment and retries. No traffic is sent automatically. WITH and unrecognized verbs are classified as OTHER.

`pool.stats()` returns active leases, waiting callers, total acquired, rejected admissions, successful reconnects and post-admission failures. These are individually atomic counters. Read after joining workers for exact totals.

커서를 닫을 때까지의 시간이 측정되므로 애플리케이션의 행 처리 시간도 포함됩니다. SQL 본문과 입력값은 관측 이벤트에서 제외합니다. OTLP 전송은 애플리케이션에서 설정하세요. 풀 통계는 각각 원자적으로 읽으며 하나의 트랜잭션으로 읽지는 않습니다.

## Reproduce

```sh
zig build test --fuzz=10000
ORM_ITERATIONS=100000 zig build load -Doptimize=ReleaseSafe
```

The fuzz target binds arbitrary byte sequences including NUL and invalid UTF-8 as SQLite text and checks byte-for-byte results. The load harness times each lease, bound SELECT, owned result copy, cleanup and release on four independent SQLite memory connections. Each worker records its samples for nearest-rank percentiles. Timing includes contention and scheduling. Sample storage grows with iterations. Use external memory profiling for long soaks.

Local Apple M5 Pro, macOS 26.7.3, Zig 0.17.1 ReleaseSafe, 100,000 calls per worker. One run, no latency threshold in CI.

| Workers | Operations/s | Errors | p50 µs | p95 µs | p99 µs |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1 | 447240 | 0 | 2.00 | 2.92 | 5.17 |
| 4 | 447020 | 0 | 4.63 | 40.21 | 57.88 |
| 16 | 146227 | 0 | 66.42 | 357.54 | 568.17 |

This is a bounded stress test. It does not measure server DB concurrency, disk contention or prove the absence of leaks over long periods.

## Resource lifetime checks

`ORM_SOAK_CYCLES=1000000 zig build soak -Doptimize=ReleaseSafe` repeats owned reads and prepared reads against one long-lived SQLite connection. After each cycle it checks the debug allocator's live bytes and SQLite's outstanding statements. The harness keeps no timing array. The local one-million-cycle run completed without leaked result allocations or open statements. CI runs 10,000 cycles. For longer runs increase ORM_SOAK_CYCLES and monitor RSS separately. This check does not account for arbitrary allocations in other client libraries.
