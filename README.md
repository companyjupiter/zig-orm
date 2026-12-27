# zig-orm

[v3.7.0 release](https://github.com/companyjupiter/zig-orm/releases/tag/v3.7.0) · [Changes](CHANGELOG.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [Documentation](https://companyjupiter.github.io/zig-orm/) · [API](https://companyjupiter.github.io/zig-orm/api/)

**3.7** — [Pure Zig clients](docs/native.md#errors-and-session-reuse) name server errors such as `UniqueViolation`, stay connected after them and accept values over 32 KiB. They also support `fetchAll`, `fetchOne` and PostgreSQL `RETURNING`.

**3.6** — Use integers of several widths, enums, decimals, JSON, UUIDs, dates and custom types as [model fields](docs/usage.md#field-types) on every driver. Existing server tables usually need no casts.

**3.5** — [Compare single-value reads](docs/performance.md#35-peer-comparison) on pg.zig, zig-sqlite and zig-orm. CI checks 4, 16 and 64 workers against v3.1.0. [Ownership and session cleanup](docs/design.md) explain when to release a lease and how long a row stays valid.

**3.2** — [Borrow a connection](examples/lease.zig) with `var lease = try pool.acquire(); defer lease.release();`. Use `try lease.finish()` when you need the reset error. Generated plans expose `Find.kind` at compile time.

**New in 3.1** — Return `orm.OwnedResult(Find.Row)` from a helper and use `first()` to handle a missing row. Slices in the row stay valid until `result.deinit()`. [Pure Zig clients](docs/native.md) now retire a connection after a failed health probe. [Measure TLS lookups](docs/performance.md#pure-zig-tls-lookup-benchmark) separately from pool wait time.

**3.0 IAM migration** — The default IAM identity is now the EC2 instance role (IMDSv2). To keep an AWS CLI profile, set `.source = .aws_cli`. [Choose a source](docs/compatibility.md#upgrade-from-2x).

[AWS Emulator expiry test](docs/cloud.md#measured-results) — Aurora PostgreSQL and MySQL passed 240 health checks and all four reconnects after 15-minute STS credentials expired. The driver obtains fresh credentials on new physical connections.

[Owned results and operations](docs/usage.md) · [Benchmarks](docs/performance.md) · [Migrations](docs/migrations.md) · [Developer tools](docs/developer.md) · [Observability](docs/observability.md) · [Mixed workloads](docs/reliability.md)

[한국어](README.ko.md) · [Query and driver guide](docs/guide.md) · [Errors](docs/errors.md) · [Design](docs/design.md) · [Roadmap](docs/roadmap.md)

Build SQL from Zig structs at compile time. Each query defines its SQL, argument tuple and projected row type. The driver binds values at runtime. See the [3.x compatibility and upgrade policy](docs/compatibility.md).

[Pure Zig drivers](docs/native.md) support remote TCP with verified TLS, password authentication, [RDS IAM login with Pure Zig credential refresh via EC2, ECS or STS](docs/native.md#automatic-iam-login), query timeouts, asynchronous reads and [writes, transactions and connection pooling](docs/native.md#writes-transactions-and-pooling). The local Unix socket API remains available for reads. [RSA, ECDSA, legacy encrypted PEM and scrypt PKCS#8 keys and daily TLS checks](docs/native.md#client-certificates) · [Routing](docs/cloud.md#routing-and-promotion) · [Buffers](docs/usage.md#server-result-buffers) · [Metrics](docs/usage.md#prometheus-and-slow-traces)

## Run your first query

Use [Zig 0.17.1](https://ziglang.org/download/) and the system SQLite library (3.35.0 or newer with DQS configuration support). SQLite and libc are linked by default. Use `-Dsqlite=false` to omit SQLite. On Ubuntu install `libsqlite3-dev`. On macOS install the Xcode Command Line Tools.

Run the standalone [quickstart](examples/quickstart) without a database server.

```sh
git clone https://github.com/companyjupiter/zig-orm.git
cd zig-orm/examples/quickstart
zig build run
```

Expected output is `Hello, Ada!`. The example creates a table in memory, inserts a row, selects its name and closes the database.

Having trouble? Run `python3 tools/doctor.py` from the repository root. [Setup and reporting](docs/feedback.md) · [Compare paired runs](docs/feedback.md#compare-paired-latency-samples)

## Add to an existing project

Run this in your project root and commit the updated `build.zig.zon`.

```sh
zig fetch --save=zig_orm https://github.com/companyjupiter/zig-orm/releases/download/v3.7.0/zig-orm-3.7.0.tar.gz
```

In [build.zig](examples/quickstart/build.zig), after creating `exe` with the standard `target` and `optimize` options, add the module.

```zig
const dep = b.dependency("zig_orm", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("orm", dep.module("orm"));
```

Use `const orm = @import("orm");` in your application. See the [complete main.zig](examples/quickstart/src/main.zig) for setup and cleanup.

```zig
const Users = orm.Model("users", struct { id: i64, name: []const u8 });
const Find = Users.select(.sqlite, &.{.name}, .id);
var rows = try db.query(Find, .{1});
defer rows.close();
while (try rows.next()) |user| {
    std.debug.print("{s}\n", .{user.name});
}
```

## Build an application

Choose [how long a result should live](docs/usage.md). Cursor text is borrowed. Use `fetchInto` for caller-owned buffers or `fetchOne` and `fetchAll` on adapters that provide allocated results. In v3.1, `result.first()` returns null for an empty result.

Run `zig build example` for [CRUD](examples/users.zig), [filters](examples/filters.zig), [transactions](examples/transfer.zig) and [caller-owned buffers](examples/batch.zig). Run `zig build test` for unit tests and [SQLite integration checks](examples/integration/users.zig). Server checks and benchmarks live in [integration](examples/integration/) and run separately.

Try the [users and posts REST example](examples/board/README.md) for SQLite create, update, read and delete operations.

## Before writing data

SQLite `run` and `prepareWrite` return zero for table and index creation even immediately after an insert. The [SQLite integration test](examples/integration/users.zig) checks both counts. Trigger writes are excluded from the direct row count.

SQLite, PostgreSQL, DuckDB, MySQL and MariaDB reject embedded NUL bytes in custom SQL templates with `error.InvalidSql`. MySQL and MariaDB also reject them in raw exec statements, including comments. Binary values bound through Connector/C can still contain zeros. The [regression example](examples/integration/plan_text.zig) verifies that a truncated DELETE cannot discard its WHERE clause. This check applies to SQL text. Supply data through bound parameters.

SQLite custom plans accept one statement. An extra command returns `error.MultipleStatements` before the first statement is stepped. Previously SQLite could execute the first command and silently ignore the rest. Use separate bound plans in a transaction for related writes. Reserve `db.exec` for trusted scripts. See the [SQLite integration test](examples/integration/users.zig).

- Model fields support integers, `f64`, `bool`, `[]const u8`, enums, `orm.Uuid`, `orm.Date`, `orm.Timestamp`, `orm.Decimal(p, s)`, `orm.Json`, `orm.Blob`, custom types and their optionals. See [field types](docs/usage.md#field-types) for column mappings and limits. Types beyond `i64`, `f64`, `bool` and text on server databases require 3.6. Insert values follow declaration order. Updates take new values first, then conditions. All matching rows can change.
- Use bound parameters for user input. Reserve `exec` for trusted SQL. Copy borrowed text before advancing or closing a cursor.
- The model describes the expected schema. Call `db.checkColumns(Users)` to compare live column names, declared types and nullability. This does not verify keys, indexes or uniqueness.
- SQLite rejects ambiguous double-quoted strings. Use single quotes for SQL literals. See [error handling and compatibility changes](docs/errors.md).

Use `try Users.exists(db, .sqlite, .{ .filters = &.{.{ .field = .id }} }, .{id})` to check for a matching row. The [shared example](examples/integration/joins.zig) combines a nullable field with an ID. Like count, exists ignores ordering and pagination. It selects a constant with LIMIT 1 and closes its cursor before returning. A separate write still needs its own constraint or transaction.

[Checked SELECT](examples/integration/joins.zig) accepts `IN (?, ?)`, `BETWEEN ? AND ?` and `LIKE ?`. Use `NOT IN`, `NOT BETWEEN` or `NOT LIKE` to exclude matches, or set `.negate = true` on those filters. Include NULL rows explicitly with a clause such as `OR bio IS NULL`. Bind one value per placeholder from left to right. For example, `id IN (?, ?) AND name LIKE ?` takes `.{ 1, 2, "A%" }`.

For [keyset pagination](examples/integration/joins.zig), use `.bind_after = true` on find with an order and limit. Bind filter values, the last sort value, the last tie-breaker if present, then the optional runtime limit. Use non-nullable fields whose combination is unique. Omit bind_after on page one. Offset cannot be combined with a cursor.

[Optimistic updates](examples/integration/versioned.zig) use `Docs.updateVersioned(d, &.{.title}, &.{.id}, .revision)`. Bind the new title, ID and expected i64 revision. The same statement increments the revision on a match. Use a unique key. Zero affected rows can mean a missing row, a stale revision or an exhausted i64 counter. All writers must follow the same revision protocol.

For a guarded delete, use `Docs.deleteVersioned(d, &.{.id}, .revision)` with `.{ id, expected_revision }`. The [example](examples/integration/versioned.zig) rejects a stale delete and removes the current revision. A zero count means the key or version no longer matches. Do not reuse key and revision pairs across different records.

Use `try tx.savepoint("optional_step", context, callback)` inside a SQLite, PostgreSQL, MySQL or MariaDB transaction. The [example](examples/integration/savepoints.zig) handles a failed step and commits the surrounding changes. A successful savepoint still rolls back with its outer transaction. Use distinct names, avoid implicit commits and propagate cleanup errors.

[Runtime search](docs/developer.md#runtime-filters) accepts bound limits, offsets and keyset cursors. Pass every optional filter value first, then cursor values, limit or offset as requested. Null omits only its filter.

Use `Books.findDistinct(d, &.{.author_id}, options)` or [SELECT DISTINCT](examples/integration/joins.zig) to deduplicate selected rows before pagination. Sort only by projected fields. `Books.countDistinct(d, &.{.author_id}, options)` ignores page bounds and counts unique result rows, including one for NULL.

## Database support

| Engine | Driver | CI coverage |
| --- | --- | --- |
| SQLite | System library, enabled by default | In-memory tests, examples and consumer builds |
| PostgreSQL | Optional libpq | PostgreSQL 17.5 |
| MySQL / MariaDB | Optional MariaDB Connector/C | Generated SQL and direct CRUD on 8.4.5 / 11.4.5 |
| DuckDB | Experimental shared library | In-memory 1.4.3 |
| CockroachDB | Experimental PostgreSQL plans via libpq | Manual single-node example |

See the [driver guide](docs/guide.md) for build flags, transactions, joins and migration limits. PostgreSQL, MySQL, MariaDB and DuckDB buffer results.

## Check a checkout

Run from the repository root. The [CI workflow](.github/workflows/ci.yml) also shows the optional driver checks.

```sh
zig fmt --check build.zig build.zig.zon src examples
zig build test
sh check-types.sh
zig build example
```

<details>
<summary>Primary-key latency fell in all 24 pairs. Expand for full results and limitations.</summary>

## Repeated reads since v3.5.0

A pure Zig MySQL or MariaDB TLS session now keeps its last prepared SELECT.
Repeating the same SQL skips a prepare round trip. Parameters are rebound
and rows are read from the server every time. A different SELECT replaces the
statement and a pool reset clears it. The numbers below exclude pool wait and reset.

| Local Docker, verified TLS | v3.5.0 P99 | 93b60fa P99 | Reduction | Faster pairs |
| --- | ---: | ---: | ---: | ---: |
| MySQL 8.4.5 | 313.25 µs | 140.00 µs | 55.3% | 10/10 |
| MariaDB 11.4.5 | 559.42 µs | 178.19 µs | 68.1% | 9/10 |

For repeated SQLite reads of value fields, prepare once and call
`try stmt.one(.{42})`. For one-off reads use `try db.one(Find, .{42})`.
Both return `?Find.Row` and ignore extra rows. Use a cursor or `fetchOne`
for text and blobs. These APIs require v3.6.0 or newer.

| SQLite integer read | zig-orm | zig-sqlite |
| --- | ---: | ---: |
| Prepare each time | 351.46 ns | 350.21 ns |
| Reuse a prepared statement | 56.88 ns | 62.50 ns |

The prepared path took 9.0% less time. One-off reads were 0.4% slower.
SQLite values are median batch times per call. The TLS table reports
medians of per-run P99 over ten pairs. [Method and variability](docs/performance.md#repeated-reads-after-v350).

## SQLite mixed workload — interrupted before 24 hours

**Incomplete.** The last checkpoint recorded 2 h 44 min 2.285 s of awake time (9,842,285 ms, 11.39% of the target), 7,442,000 writes and 29,768,000 verified reads. The process stopped before logging `final reopen verified`. The exact runtime and cause of interruption are unknown.

The [runner](examples/integration/mixed.zig) used the v1.0.7 library, updated a single row, checked the revision four times per write and paused 10 ms after each ten-write transaction. Across 163 checkpoints, all 162 intervals were 60.014–61.386 s. Median writes/s fell from 774.8 over the first 60 intervals to 721.3 over the last 60 (−6.9%). These paced rates do not measure peak throughput.

A read-only inspection returned `ok` from `PRAGMA integrity_check`. The stored revision was 7,448,430, or 6,430 beyond the last logged write count. Writes between checkpoints can explain the gap, but the final revision could not be matched to a completion record. This run does not establish leak freedom or crash recovery. [Reproduction steps](docs/reliability.md#sqlite-mixed-workload)

## PostgreSQL single-read callbacks in v1.0.7

Declare the first `withConnection` callback argument as [`*Pool.SingleRead`](docs/usage.md#single-read-callbacks) to pipeline one bound SELECT and session cleanup with libpq 14+. FIFO admission and confirmed reset still apply. Existing `orm.Postgres` callbacks keep their multi-command behavior.

| Workload | Workers | End-to-end p99 (ms) regular → SingleRead | Reduction | Pairs faster | Median paired saving (ms) | Reads/s |
|---|---:|---:|---:|---:|---:|---:|
| Bound echo | 4 | 0.757 → 0.482 | 36.3% | 12/12 | 0.284 | 7,875 → 12,900 |
| Bound echo | 16 | 2.823 → 1.769 | 37.3% | 11/12 | 1.115 | 7,574 → 12,711 |
| Primary key | 4 | 0.831 → 0.573 | 31.0% | 12/12 | 0.254 | 7,330 → 11,776 |
| Primary key | 16 | 3.109 → 1.819 | 41.5% | 12/12 | 1.212 | 7,164 → 11,677 |

Medians of 12 alternating pairs on local PostgreSQL 17.5 with four connections. Echo uses v1.0.6 as the regular baseline. Both primary-key paths use the same build and repeatedly read one hot key from 10,001 rows. All 2,304,000 calls completed without errors, rejections or reconnects. See [individual runs and reproduction steps](docs/performance.md#single-read-callback-comparison).

## PostgreSQL checkout in v1.0.6

Managed `withConnection` calls can claim an idle connection directly when nobody is waiting. FIFO handoff and session cleanup still apply. With four workers, **checkout p99 fell 33.3% from 375 to 250 ns**.

| API | Workers | End-to-end p99 (ms) v1.0.5 → v1.0.6 | Change | Reads/s |
|---|---:|---:|---:|---:|
| `withConnection` | 4 | 0.895 → 0.886 | -1.0% | 7,366 → 7,424 |
| `withConnection` | 16 | 3.359 → 3.179 | -5.3% | 7,284 → 7,490 |
| `pool.fetchAll` | 4 | 0.556 → 0.515 | -7.4% | 12,336 → 12,714 |
| `pool.fetchAll` | 16 | 1.893 → 1.728 | -8.7% | 12,118 → 12,140 |

Medians of 12 runs per build on local Docker with four connections. All 2,304,000 reads across both builds completed without errors, rejections or reconnects. Callback p99 was lower in only 5 of 12 pairs at each worker count. The earlier 0.5% increase has no confirmed cause. The unchanged `pool.fetchAll` path also varied. See [individual results and the pool-only control](docs/performance.md#managed-callback-checkout).

## Single PostgreSQL reads in v1.0.5

For one bound SELECT, [`pool.fetchAll`](docs/usage.md#postgresql-pool-reads) sends `DISCARD ALL` before waiting for the read response. FIFO admission and confirmed session reset still apply. This opt-in API requires libpq 14+. Existing `withConnection` callbacks keep their separate reset.

| Database | Workers | End-to-end p99 (ms), v1.0.4 → new API | Change | Reads/s |
|---|---:|---:|---:|---:|
| PostgreSQL 17.5 | 4 | 0.682 → 0.452 | -33.8% | 8,076 → 13,586 |
| PostgreSQL 17.5 | 16 | 2.702 → 1.844 | -31.8% | 7,944 → 12,932 |

Medians of six runs per path on local Docker with four connections, comparing v1.0.4 `withConnection` against the new API. All 576,000 calls completed without errors, rejections or reconnects. See [raw results and the separate callback comparison](docs/performance.md#postgresql-single-read-pipeline). In 12 separate four-worker pairs using the existing callback on both builds, p99 moved from 0.657 to 0.661 ms (+0.5%) and throughput from 8,604 to 8,770 reads/s.

## PostgreSQL and MariaDB pool latency in v1.0.4

Four connections served bound reads. End-to-end p99 includes FIFO checkout, query and session cleanup. Each figure is the median per build (four runs for PostgreSQL and six for MariaDB), alternating build order between pairs.

| Database | Workers | p99 (ms) v1.0.3 → v1.0.4 | Change | Reads/s v1.0.3 → v1.0.4 |
|---|---:|---:|---:|---:|
| PostgreSQL 17.5 | 4 | 0.829 → 0.725 | -12.5% | 8,270 → 8,553 |
| PostgreSQL 17.5 | 16 | 2.255 → 2.195 | -2.7% | 9,736 → 9,939 |
| MariaDB 11.4.5 | 4 | 1.933 → 1.323 | -31.6% | 3,065 → 4,719 |
| MariaDB 11.4.5 | 16 | 7.199 → 4.984 | -30.8% | 3,174 → 4,792 |

PostgreSQL uses the simple query protocol for fixed commands including `DISCARD ALL`. MariaDB 11.4 pipelines preparation and execution for simple bound reads and saves one round trip when the database, character sets and collation match after reset. Across both builds, 960,000 local Docker reads completed without errors, rejections or reconnects. Production results may vary. See [phase timings and reproduction steps](docs/performance.md#postgresql-and-mariadb-pool-latency).

## MySQL pool latency in v1.0.3

The pool still resets every MySQL 8 session. One check now verifies the database, character sets and collation together. The pool restores settings when they differ. FIFO admission and the single-use rule for reset acknowledgements under 1 ms are unchanged.

| Workers | v1.0.2 p99 | Previous p99 | v1.0.3 p99 | Reduction vs previous | Previous reads/s | v1.0.3 reads/s |
|---:|---:|---:|---:|---:|---:|---:|
| 4 | 3.06 ms | 2.66 ms | 1.69 ms | 36.3% | 2,836 | 3,678 |
| 16 | 9.60 ms | 9.33 ms | 7.95 ms | 14.8% | 2,934 | 3,552 |

Medians of six runs per build on MySQL 8.4.5 in local Docker with four connections. The previous build is `191b1a9`. At 16 workers, p99 for connection return fell from 1.35 to 1.01 ms. Results vary with server settings and workload. [Individual runs and reproduction steps](docs/performance.md#mysql-session-reset)

<details>
<summary>Earlier pool and release measurements</summary>

## Pool latency on 191b1a9

With four workers and four connections, the queue is usually empty. In v1.0.2 the pool then discarded the server’s reset acknowledgement and probed again on the next checkout. The pool now checks local driver state and reuses an acknowledgement once if it is less than 1 ms old, even without a waiter. FIFO handoff, session reset and probing after 1 ms are unchanged.

**Four workers.** Medians of six local Docker runs per build, 20,000 reads per run. End-to-end latency includes queueing through connection return.

| Engine | v1.0.2 p99 (ms) | 191b1a9 p99 (ms) | Reduction | v1.0.2 reads/s | 191b1a9 reads/s |
|:---|---:|---:|---:|---:|---:|
| PostgreSQL 17.5 | 1.146 | 0.814 | 29.0% | 5,732 | 8,246 |
| MySQL 8.4.5 | 1.938 | 1.673 | 13.7% | 3,328 | 3,940 |
| MariaDB 11.4.5 | 2.981 | 1.889 | 36.6% | 2,498 | 3,106 |

**Sixteen workers.** Across seven runs of 32,000 reads per build, median p99 went from 2.744 to 2.655 ms on PostgreSQL, 9.51 to 13.63 ms on MySQL and 14.47 to 10.20 ms on MariaDB. In a separate 12-run check per build, MySQL p99 also rose from 6.72 to 7.26 ms. The shorter mixed sweep also showed a higher four-worker p99 on MariaDB. [Individual runs, phase percentiles and reproduction steps](docs/performance.md#immediate-reuse-and-fifo)

## FIFO pool latency in v1.0.2

With 16 workers sharing four connections, each extra server probe delays callers further down the queue. When a queued caller receives a connection less than 1 ms after a successful session reset, the pool checks local driver state and avoids one redundant round trip. FIFO ordering and session resets remain in place. Idle connections and handoffs taking 1 ms or longer still get a server probe.

| Database | v1.0.1 p99 (ms) | v1.0.2 p99 (ms) | Reduction | v1.0.1 reads/s | v1.0.2 reads/s |
|:---|---:|---:|---:|---:|---:|
| PostgreSQL 17.5 | 9.19 | 4.20 | 54.3% | 4,566 | 6,926 |
| MySQL 8.4.5 | 20.84 | 10.69 | 48.7% | 2,082 | 2,922 |
| MariaDB 11.4.5 | 18.78 | 10.11 | 46.2% | 2,259 | 2,776 |

Medians of three runs per version on local Docker, with 32,000 calls per run. Latency includes queueing through connection return. Reductions use unrounded values. At four workers, median p99 increased by 0.11–0.18 ms across the three engines. [Individual measurements and reproduction steps](docs/performance.md#fifo-handoff-latency)

A separate load test completed 210,000 reads without errors and 100,000 result-allocation checks per server engine.

## v1.0.0 stability and performance

**2,100,000 reads completed without errors** on in-memory SQLite. A separate test ran 1,000,000 cycles. After each cycle, the test found zero outstanding result allocations and zero open SQLite statements.

| Workers | Reads | Errors | Reads/s | p50 (µs) | p95 (µs) | p99 (µs) |
|---:|---:|---:|---:|---:|---:|---:|
| 1 | 100,000 | 0 | 399,355 | 2.21 | 3.63 | 5.75 |
| 4 | 400,000 | 0 | 415,998 | 4.88 | 41.08 | 62.04 |
| 16 | 1,600,000 | 0 | 143,166 | 66.38 | 365.25 | 599.92 |

One run on Apple M5 Pro, macOS 26.7.3, Zig 0.17.1, ReleaseSafe, with other builds and tests running concurrently. Each worker executed 100,000 `SELECT ?` queries through a shared four-connection pool and checked each result. Measurements exclude disk and network I/O.

All 48 Debug tests passed. The SQLite text binding fuzz target completed 10,005 runs without failure. [Reproduce the measurements](https://github.com/companyjupiter/zig-orm/releases/tag/v1.0.0) · [All 8 release jobs passed](https://github.com/companyjupiter/zig-orm/actions/runs/50196040974)

## v1.0.1 connection pool results

The pool now reserves returned connections for the oldest queued caller. In a 16-worker MariaDB stress test with a 100 ms admission deadline, **rejections fell from 391 to zero in 16,000 attempts**. End-to-end p99 fell from 100.22 ms to 11.04 ms. The earlier failure under the 10-second deadline had no recorded error type, so its cause remains unknown.

At the normal 10-second deadline with 16 MariaDB workers, maximum latency fell from 7.50 seconds to 42.17 ms while p99 increased from 3.24 ms to 10.34 ms.

The separate runs below used the default benchmark deadline of 10 seconds. All 2,100,000 SQLite reads and 210,000 reads per server engine succeeded. Each server also passed 100,000 additional reads with zero outstanding Zig result bytes after each read. All three recovered on the next checkout after a forced disconnect without replaying interrupted work.

| Database | Workers | Reads/s | p50 (µs) | p95 (µs) | p99 (µs) | Max (ms) |
|:---|---:|---:|---:|---:|---:|---:|
| SQLite | 1 | 426,032 | 2.13 | 3.13 | 5.50 | 0.11 |
| SQLite | 4 | 465,887 | 4.67 | 38.46 | 58.83 | 1.35 |
| SQLite | 16 | 140,957 | 107.54 | 165.50 | 204.58 | 14.07 |
| PostgreSQL 17.5 | 1 | 1,700 | 548.00 | 827.00 | 1,475.96 | 18.13 |
| PostgreSQL 17.5 | 4 | 5,392 | 708.88 | 922.38 | 1,198.67 | 9.18 |
| PostgreSQL 17.5 | 16 | 4,890 | 3,102.46 | 3,948.38 | 6,277.71 | 81.58 |
| MySQL 8.4.5 | 1 | 1,085 | 825.29 | 1,359.00 | 2,157.67 | 15.69 |
| MySQL 8.4.5 | 4 | 2,244 | 1,722.96 | 2,346.00 | 3,447.29 | 20.69 |
| MySQL 8.4.5 | 16 | 2,144 | 7,101.46 | 9,601.50 | 17,541.50 | 51.24 |
| MariaDB 11.4.5 | 1 | 721 | 1,216.75 | 2,388.04 | 3,986.46 | 25.19 |
| MariaDB 11.4.5 | 4 | 2,476 | 1,506.96 | 2,064.17 | 2,772.63 | 36.51 |
| MariaDB 11.4.5 | 16 | 3,040 | 4,859.92 | 7,235.79 | 10,336.25 | 42.17 |

Four pooled connections served queries returning one bound parameter. Each worker ran 100,000 reads on in-memory SQLite or 10,000 on a server. Latencies include pool wait and result validation. Server timings also include local TCP traffic and session reset. FIFO handoff can reduce extreme waits while increasing latency for other callers.

Apple M5 Pro · macOS 26.7.3 · Docker Engine 29.4.0 · Zig 0.17.1 ReleaseSafe · one run per configuration. [Server methodology](docs/performance.md#server-pool-load) · [Reproduce contention](docs/performance.md#pool-contention-regression)

</details>

[Pool disconnect sweep](docs/performance.md#pool-disconnect-sweep) measures recovery and tail latency after interrupting 1% of leased sockets across three servers.

</details>

## Local Redis prototype

Use the separate [key-value example](examples/integration/redis.zig) with Redis 8.12.2 and Zig 0.17.1. The script starts a disposable server with a private Unix socket, no TCP listener and no persistence. Set REDIS_SERVER to the executable path if needed.

```sh
zig build redis-example -Dsqlite=false
sh examples/check-redis.sh
```

Each SET, GET or DEL opens its own socket. Keep the socket path alive for the client lifetime. GET writes into your buffer and distinguishes missing keys from empty values. Authentication, remote connections and pooling are outside this prototype.

Use `try client.setWith(key, value, .{ .condition = .if_absent, .expiry = .{ .milliseconds = 60000 } })` to create a key with a 60-second expiry in one SET. A failed condition returns false without changing the value or expiry. For an existing key use `.if_present` and `.expiry = .keep` to retain its deadline. Plain set clears the expiry. `try client.ttl(key)` distinguishes missing, persistent and remaining milliseconds.

Use `try client.getMany(&keys, &values, &storage)` for one MGET round trip. Supply one `?[]const u8` slot per key and enough bytes for all values, including duplicates. Results follow key order and borrow storage. Missing keys and non-string values yield null. Empty strings remain present. Discard both buffers on error. An empty key list makes no request.

For one atomic batch, pass a nonempty slice of `orm.Redis.Entry` to `try client.setMany(entries, .if_absent)`. MSETNX returns false and writes nothing if any key exists. Use `.always` for unconditional MSET. Successful writes replace values and clear previous deadlines. Neither mode sets a new expiry.

## License

[MIT](LICENSE) © 2026 companyjupiter

[Elastic pools](docs/usage.md#elastic-network-pools) and [RDS authentication and Aurora Emulator results](docs/cloud.md) cover pool maintenance, TLS, IAM and the limits of the local smoke tests.
