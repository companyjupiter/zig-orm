# Delivery roadmap

| Milestone | Scope | Exit criteria |
| --- | --- | --- |
| 0.1 | SQLite execution, typed equality CRUD, projections, SQL previews | In-memory example and compile checks pass |
| 0.2 | Composable filters, ordering, limits, transactions, fetchInto | Rollback, buffer limits and cursor lifetime tests |
| 0.3 | PostgreSQL then MySQL and MariaDB drivers | Shared CRUD suite against pinned server versions including nulls and binding |
| 0.4 | JOIN, schema diff, migrations, raw SQL subset | Infer outer join nullability, reject ambiguous columns, require opt-in for data loss |
| 0.5 | DuckDB, SQL Server, CockroachDB, libSQL | Verify capabilities per engine in CI before advertising support |
| 0.6 | MongoDB document prototype, Redis key-value prototype | Separate APIs and integration suites, no simulated SQL joins |
| 1.0 | Stable APIs and performance baselines | Compare raw drivers with identical data, publish compatibility matrix |
