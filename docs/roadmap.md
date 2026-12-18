# Development milestones

These milestones describe source changes. Publication is a separate maintainer action.

| Target | Implemented scope | Verification |
| --- | --- | --- |
| 0.1 | Typed query plans, driver diagnostics, SQLite DQS protection, package and installation guides | Compile failures, consumer builds and database integrations |
| 0.2 | Owned results, identity keys, RETURNING, optional SQLite linkage, SQLite binary and temporal values | [Driver coverage and examples](usage.md) |
| 0.3 | Fixed-capacity pool, SQLite prepared writes, versioned migrations, tracing and lock timeout | Rollback, replay, statement recovery and pool contention tests |
| 0.4 | [SQLite performance baseline](performance.md), allocation failures and concurrent use | Compare raw and typed inserts, verify every row, stress four workers |
| 0.5 | [Pool admission, timeouts, session cleanup, retry and batch limits](usage.md) | Queue timeout, leak recovery and multi-chunk rollback |
| 0.6 | [Migration CLI](migrations.md), schema diff, up and down, checksum history | Concurrent runners, history tampering and failed DDL on four databases |
| 0.7 | [Relations, filters, lifecycle and grouping](usage.md) | One-query eager loading, duplicate child detection, CTEs, aggregates and restoration on five drivers |
| 0.8 | [Model generation, seed, search, API docs and REST](developer.md) | Compile generated Zig and query real SQLite data through HTTP |
| 0.9 | [OTLP spans, slow logging, pool metrics, load and fuzz tests](observability.md) | Linux integrations plus native macOS and Windows SQLite |
| 1.0 | [Source compatibility and upgrades](compatibility.md), tag-based releases | External consumer contract, version and archive verification |

The [server benchmarks](performance.md) cover PostgreSQL, MariaDB and MySQL. [Reusable reads and pool recovery](usage.md) are exercised in the driver examples. See [migration CLI](migrations.md) for server history and locking. Experimental engines remain outside the stable compatibility promise.

## Next milestones

These priorities are proposals, not release commitments.

| Priority | Work | Acceptance test |
| --- | --- | --- |
| P1 | Measure contention and outages | Publish throughput, error counts and p50/p95/p99 latency for one, four and sixteen workers with a fixed connection budget. |
