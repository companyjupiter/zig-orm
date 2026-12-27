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

## 1.x releases

| Version | Scope | Verification |
|---|---|---|
| 1.0.7 | SingleRead callbacks and query fixes | [Paired PostgreSQL tests](performance.md#single-read-callback-comparison) |
| 1.1.0 | Archive installation and [local REST example](../examples/board/README.md) | Fresh Zig consumer, HTTP create, read, update and delete |
| 1.2.0 | [SQLite mixed workloads](reliability.md) | Verified revisions, reopen checks, allocation checks |
| 1.3.0 | [PostgreSQL recovery](reliability.md#postgresql-restart-and-disconnects) | Million-row scan, server restart, socket interruption |
| 1.4.0 | [Published guides and API](developer.md#build-the-documentation-site) | Generated site and Pages deployment |
| 1.5.0 | [Setup diagnostics and feedback](feedback.md) | Offline probe, paired log validation and issue forms |
| 1.6.0 | Elastic pools | Demand, retirement and long leases |
| 1.7.0 | [RDS and Aurora](cloud.md) | Local simple SQL, CLI signing and invalid CA checks |
| 1.8.0 | Reader routing and invalidation | Promotion, pre-admission fallback and non-replay |
| 1.9.0 | Server buffers | Three engine fixtures and allocation checks |
| 1.10.0 | Prometheus and slow callbacks | Label, counter and duration tests |
| 2.0.0 | [Native local socket reads](native.md) | Async prepared SELECT with three Linux containers |
| 2.1.0 | [AWS Emulator plans](cloud.md) | Client-side binding on writer and reader endpoints before and after promotion |
| 2.2.0 | [Native TCP and TLS](native.md#tcp-sessions) | Three engines, two TLS versions, negative trust and password checks |
| 2.3.0 | [Native writes and pools](native.md#writes-transactions-and-pooling) | Transactions, rollback, resets, checkout timeout and recovery |
| 2.4.0 | [Native query timeouts](native.md#query-timeouts) | Interrupted queries and pool replacement |
| 2.5.0 | [Client certificates](native.md#client-certificates) | Mutual TLS 1.2 and 1.3, daily upstream checks |
| 2.6.0 | [Native RDS IAM](cloud.md#native-iam-verification) | SigV4, credential rotation and emulator promotion |
| 2.7.0 | [RSA and PEM](native.md#client-certificates) | RSA-PSS, PEM chains, PKCS#1 and PKCS#8 |
| 2.8.0 | [Automatic credential refresh](native.md#credential-refresh) | AWS CLI v2, rotating files and local STS sessions |
| 2.9.0 | [Encrypted PKCS#8](native.md#client-certificates) | AES-CBC, RSA and P-256 |
| 2.10.0 | [Pure Zig credentials](native.md#pure-zig-sources) | IMDSv2, ECS, STS and Aurora promotion tests |
| 2.11.0 | [Traditional PEM and scrypt](native.md#client-certificates) | Encrypted RSA and P-256 keys, explicit CLI opt-in |
| 3.0.0 | [Pure Zig IAM by default](compatibility.md#upgrade-from-2x) | IMDSv2, explicit CLI mode and STS expiry checks |
| 3.1.0 | [Owned query results](usage.md) | Optional first row, failed probe cleanup and [TLS benchmarks](performance.md#pure-zig-tls-lookup-benchmark) |
| 3.1.1 | Cursor and session handling | Failed opens, terminal cursors and TLS stream reservation |
| 3.2.0 | [Scoped leases](usage.md#direct-pool-leases) | Direct acquire, query kinds and diagnostics |
| 3.3.0 | [Modular SQL](design.md) | Model, SQL builder and shared result copier |
| 3.4.0 | [Measurements](performance.md#34-release-measurements) | Row allocation, deadlines and 64-worker load |
| 3.5.0 | [Peer comparisons](performance.md#35-peer-comparison) | Driver contracts, allocation failures, compatibility and performance checks |
| 3.6.0 | [Field types](usage.md#field-types) | Integer widths, enums, decimals, JSON, UUID, dates and custom types on every driver |
| 3.7.0 | [Native errors and session reuse](native.md#errors-and-session-reuse) | Server error names, large values, owned reads and RETURNING |
| 3.8.0 | [Filtered joins and relations](usage.md#filter-and-limit-relations) | Join filters, sorting and paging; relation limits that count parents |

## Follow-up

Triage external reports when available. Reproduce the reported environment before attributing a change to user feedback. Expand repeated tests to varied keys and sustained multi-writer traffic.
