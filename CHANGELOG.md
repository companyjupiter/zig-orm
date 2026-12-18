# Changelog

## 1.0.1

Managed connection pools now reserve each returned slot for the oldest queued caller. Previously, a returning worker could reclaim the slot before a waiting caller woke up. A regression test checks that a repeat borrower waits behind three queued workers.

### MariaDB 11.4.5 under contention

| Admission deadline | Metric | Before | FIFO handoff |
|---|---|---:|---:|
| 100 ms | Rejected calls out of 16,000 | 391 (2.44%) | 0 |
| 100 ms | p99 call latency | 100.22 ms | 11.04 ms |
| 10 s | Maximum call latency | 7.50 s | 42.17 ms |
| 10 s | p99 call latency | 3.24 ms | 10.34 ms |
| 10 s | Reads/s | 2,893 | 3,040 |

At the 10-second deadline, the longest observed call was about 99.4% shorter, while p99 increased. The earlier unclassified failure at this deadline lacked an error code. The 100 ms test reproduced admission timeouts, but the original failure remains unconfirmed.

These are single local runs with 16 workers sharing four connections, using one bound parameter over loopback TCP. The 10-second comparison uses 160,000 calls per run. Call latency includes pool wait, result validation and session reset. Results depend on scheduling and workload.

Across 1, 4 and 16 workers, the updated pool completed 2,100,000 SQLite reads and 210,000 reads each on PostgreSQL, MySQL and MariaDB without errors at the 10-second deadline. Each server also passed 100,000 separate result-allocation checks.

[Measurements and reproduction commands](https://github.com/companyjupiter/zig-orm/blob/v1.0.1/docs/performance.md#pool-contention-regression) · [Full results](https://github.com/companyjupiter/zig-orm/blob/v1.0.1/README.md) · [한국어 결과](https://github.com/companyjupiter/zig-orm/blob/v1.0.1/README.ko.md)

## 1.0.0

First versioned API baseline for Zig 0.17.1. The [compatibility policy](docs/compatibility.md) identifies stable and experimental surfaces. This entry describes the source tree. Published binaries and tags are tracked separately in GitHub Releases.

- Typed SQL plans, joins, eager loading, grouping and tracked writes.
- SQLite, PostgreSQL and Connector/C drivers with owned reads and reusable statements. Experimental DuckDB and CockroachDB paths.
- Pool admission timeouts, session cleanup, limited retry and reconnect, query observers and OTLP serialization.
- Schema inspection, model generation, seeding and migration tools.
- Local API reference, HTTP demo, workload harness and native platform tests.

### Upgrade from development snapshots

SQLite connections require double-quoted string configuration support. Correct invalid quoted literals before upgrading. Drivers now classify common database failures. Audit error switches and opt into pool and cache behavior explicitly. See [migration instructions](docs/compatibility.md).
