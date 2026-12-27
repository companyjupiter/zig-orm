# zig-orm

[한국어](README.ko.md) · [Documentation](https://companyjupiter.github.io/zig-orm/) · [API](https://companyjupiter.github.io/zig-orm/api/) · [v3.8.0 release](https://github.com/companyjupiter/zig-orm/releases/tag/v3.8.0) · [Changes](CHANGELOG.md)

Query SQLite, PostgreSQL, MySQL, MariaDB and DuckDB with Zig structs. SQL, argument types and row types are built at compile time, so a misspelled field or a wrong argument type does not compile.

```zig
const std = @import("std");
const orm = @import("orm");

const Users = orm.Model("users", struct { id: i64, name: []const u8 });

pub fn main() !void {
    const db = try orm.Db.open(":memory:");
    defer db.close();

    const Create = Users.createTable(.sqlite, .{ .primary_key = &.{.id} });
    _ = try db.run(Create, .{});
    _ = try db.run(Users.insert(.sqlite), .{ 1, "Ada" });

    const Find = Users.select(.sqlite, &.{.name}, .id);
    var rows = try db.query(Find, .{1});
    defer rows.close();
    const user = (try rows.next()) orelse return error.UserNotFound;
    std.debug.print("Hello, {s}!\n", .{user.name});
}
```

This is the complete [quickstart](examples/quickstart). It prints `Hello, Ada!`.

## Run the quickstart

You need [Zig 0.17.1](https://ziglang.org/download/) and SQLite 3.35.0 or newer. No database server is needed.

- **macOS:** install the Xcode Command Line Tools with `xcode-select --install`.
- **Ubuntu:** run `sudo apt install libsqlite3-dev`.
- **Windows:** build SQLite from its amalgamation source with `-Dsqlite-source=PATH`.

```sh
git clone https://github.com/companyjupiter/zig-orm.git
cd zig-orm/examples/quickstart
zig build run
```

If it does not build, run `python3 tools/doctor.py` from the repository root and see [setup help](docs/feedback.md).

## Add it to your project

Run this in your project root and commit the updated `build.zig.zon`.

```sh
zig fetch --save=zig_orm https://github.com/companyjupiter/zig-orm/releases/download/v3.8.0/zig-orm-3.8.0.tar.gz
```

In `build.zig`, add the module after creating `exe` with the standard `target` and `optimize` options.

```zig
const dep = b.dependency("zig_orm", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("orm", dep.module("orm"));
```

SQLite is linked by default. Pass `.sqlite = false` to leave it out. The other C drivers need [build options](docs/guide.md#postgresql).

## What is supported

| Database | Driver | Status | Tested in CI |
| --- | --- | --- | --- |
| SQLite | System library | Stable | Linux, macOS, Windows |
| PostgreSQL | [Pure Zig over TLS](docs/native.md) or libpq | Stable | 17.5 on Linux |
| MySQL | [Pure Zig over TLS](docs/native.md) or MariaDB Connector/C | Stable | 8.4.5 on Linux |
| MariaDB | [Pure Zig over TLS](docs/native.md) or MariaDB Connector/C | Stable | 11.4.5 on Linux |
| DuckDB | Shared library | Experimental | 1.4.3 on Linux |
| CockroachDB | libpq with PostgreSQL plans | Experimental | Not in CI. Manual single-node example |

Models work the same way on every driver. The drivers differ in these operations.

| Operation | SQLite | libpq | Connector/C | DuckDB | Pure Zig |
| --- | --- | --- | --- | --- | --- |
| `run`, `transaction`, `fetchOne`, `fetchAll` | Yes | Yes | Yes | Yes | Yes |
| `query` cursor, `checkColumns` | Yes | Yes | Yes | Yes | No |
| `fetchInto` caller buffers | Yes | Yes | Yes | No | Yes |
| `savepoint` | Yes | Yes | Yes | No | No |
| `returning` | Yes | Yes | No | Yes | PostgreSQL only |
| `fetchAsync` | No | No | No | No | Yes |

- **[Field types](docs/usage.md#field-types):** integers, floats, booleans, text, enums, decimals, JSON, UUIDs, dates, timestamps, blobs, custom types and optionals.
- **Queries:** [filters](docs/guide.md#filters-and-transactions), [optional filters](docs/developer.md#runtime-filters), [joins](docs/guide.md#joining-two-models), [relations](docs/usage.md#eager-loading), [grouping](docs/usage.md#filters-subqueries-and-grouping) and offset or cursor paging.
- **Writes:** [batches](docs/guide.md#insert-several-rows-in-one-statement), [upserts](docs/guide.md#batch-upserts), [versioned updates](docs/guide.md#query-and-write-rules) and transactions.
- **Operations:** [connection pools](docs/usage.md#elastic-network-pools), [migrations](docs/migrations.md), [metrics](docs/observability.md) and [RDS IAM login](docs/native.md#automatic-iam-login).

## Limits to know first

- Only Zig 0.17.1 is tested.
- A query has a fixed shape. Runtime search skips optional filters, up to six per call.
- Joins cover two models. Relations cannot limit the children of each parent.
- libpq, Connector/C and DuckDB buffer the whole result, so add a limit to large queries.
- `u64`, `f32`, arrays, intervals and MariaDB `UUID` columns are [not supported](docs/usage.md#limits-to-check-before-deploying).
- `insertBatched` opens its own transaction and fails inside another one. Use `insertMany` there.
- Migrations use a separate Python tool. `createTable` does not change existing tables.

## Before you use it with real data

- Run `db.checkColumns(Users)` against each existing table. It finds columns that would lose data. It does not check keys or indexes.
- Pass user input as arguments. Keep `exec` for SQL you trust.
- Copy cursor text before reading the next row, or use `fetchAll` to [keep the result](docs/usage.md).
- Updates and deletes change every matching row. Read the [query and write rules](docs/guide.md#query-and-write-rules).
- Handle [driver errors](docs/errors.md). After `CommitOutcomeUnknown`, check the stored data before retrying.

## Examples

Run the first six with `zig build example`.

[CRUD](examples/users.zig) · [Filters](examples/filters.zig) · [Transactions](examples/transfer.zig) · [Caller-owned buffers](examples/batch.zig) · [Field types](examples/types.zig) · [Connection leases](examples/lease.zig) · [REST API](examples/board/README.md)

## Performance

On one Mac, a prepared SQLite integer read took 56.88 ns, compared with 62.50 ns for zig-sqlite. Preparing each time took 351.46 ns and 350.21 ns. Results depend on hardware and workload.

[Methods and comparisons](docs/performance.md) · [Results by release](docs/performance-history.md), including slower and incomplete runs

## Guides

[Queries and drivers](docs/guide.md) · [Results and operations](docs/usage.md) · [Pure Zig drivers](docs/native.md) · [Errors](docs/errors.md) · [Cloud and RDS](docs/cloud.md) · [Developer tools](docs/developer.md) · [Load tests](docs/reliability.md) · [Redis prototype](docs/redis.md) · [Design](docs/design.md) · [Roadmap](docs/roadmap.md)

Upgrading? Read the [3.x compatibility policy](docs/compatibility.md) and its version notes.

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md) and report vulnerabilities through [SECURITY.md](SECURITY.md). Run these checks from the repository root.

```sh
zig fmt --check build.zig build.zig.zon src examples
zig build test
sh check-types.sh
zig build example
```

## License

[MIT](LICENSE) © 2026 companyjupiter
