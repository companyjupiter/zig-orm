# Development milestones

These are development targets. The package remains 0.1.0-dev until a release is tagged.

| Target | Implemented scope | Verification |
| --- | --- | --- |
| 0.1 | Typed query plans, driver diagnostics, SQLite DQS protection, package and installation guides | Compile failures, consumer builds and database integrations |
| 0.2 | Owned results, identity keys, RETURNING, optional SQLite linkage, SQLite binary and temporal values | [Driver coverage and examples](usage.md) |
| 0.3 | Fixed-capacity pool, SQLite prepared writes, versioned migrations, tracing and lock timeout | Rollback, replay, statement recovery and pool contention tests |
| 0.4 | [SQLite performance baseline](performance.md), allocation failures and concurrent use | Compare raw and typed inserts, verify every row, stress four workers |

The [server benchmarks](performance.md) cover PostgreSQL, MariaDB and MySQL. [Reusable reads and pool recovery](usage.md) are exercised in the driver examples. Server migration tooling remains future work. Experimental engines remain outside the stable compatibility promise.
