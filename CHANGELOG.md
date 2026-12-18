# Changelog

## 1.0.0

First versioned API baseline for Zig 0.17.1. The [compatibility policy](docs/compatibility.md) identifies stable and experimental surfaces. This entry describes the source tree. Published binaries and tags are tracked separately in GitHub Releases.

- Typed SQL plans, joins, eager loading, grouping and tracked writes.
- SQLite, PostgreSQL and Connector/C drivers with owned reads and reusable statements. Experimental DuckDB and CockroachDB paths.
- Pool admission timeouts, session cleanup, limited retry and reconnect, query observers and OTLP serialization.
- Schema inspection, model generation, seeding and migration tools.
- Local API reference, HTTP demo, workload harness and native platform tests.

### Upgrade from development snapshots

SQLite connections require double-quoted string configuration support. Correct invalid quoted literals before upgrading. Drivers now classify common database failures. Audit error switches and opt into pool and cache behavior explicitly. See [migration instructions](docs/compatibility.md).
