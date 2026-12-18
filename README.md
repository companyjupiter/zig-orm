# zig-orm

[v1.0.0 release](https://github.com/companyjupiter/zig-orm/releases/tag/v1.0.0) · [Changes](CHANGELOG.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md)

[Owned results and operations](docs/usage.md) · [Benchmarks](docs/performance.md) · [Migrations](docs/migrations.md) · [Developer tools](docs/developer.md) · [Observability](docs/observability.md)

[한국어](README.ko.md) · [Query and driver guide](docs/guide.md) · [Errors](docs/errors.md) · [Design](docs/design.md) · [Roadmap](docs/roadmap.md)

Build SQL from Zig structs at compile time. Each query defines its SQL, argument tuple and projected row type. The driver binds values at runtime. See the [1.x compatibility and upgrade policy](docs/compatibility.md).

## Run your first query

Use [Zig 0.17.1](https://ziglang.org/download/) and the system SQLite library (3.35.0 or newer with DQS configuration support). SQLite and libc are linked by default. Use `-Dsqlite=false` to omit SQLite. On Ubuntu install `libsqlite3-dev`. On macOS install the Xcode Command Line Tools.

With access to this repository, run the standalone [quickstart](examples/quickstart) without a database server.

```sh
git clone https://github.com/companyjupiter/zig-orm.git
cd zig-orm/examples/quickstart
zig build run
```

Expected output is `Hello, Ada!`. The example creates a table in memory, inserts a row, selects its name and closes the database.

## Add to an existing project

For a local checkout next to your app, add this entry inside `.dependencies` in the app's `build.zig.zon`. The path is relative to that file.

```zig
.zig_orm = .{ .path = "../zig-orm" },
```

For a Git dependency, use the following command **instead** from the app directory if Zig can access the repository. It pins the commit from your adjacent checkout. Use a pushed, clean commit and commit the updated manifest. For a private repository, the local path works with an authenticated Git clone.

```sh
commit=$(git -C ../zig-orm rev-parse HEAD)
zig fetch --save=zig_orm "git+https://github.com/companyjupiter/zig-orm.git#$commit"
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

## Before writing data

- Model fields support `i64`, `f64`, `bool`, `[]const u8` and their optionals. Insert values follow declaration order. Updates take new values first, then conditions. All matching rows can change.
- Use bound parameters for user input. Reserve `exec` for trusted SQL. Copy borrowed text before advancing or closing a cursor.
- The model describes the expected schema. Call `db.checkColumns(Users)` to compare live column names, declared types and nullability. This does not verify keys, indexes or uniqueness.
- SQLite rejects ambiguous double-quoted strings. Use single quotes for SQL literals. See [error handling and compatibility changes](docs/errors.md).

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

## v1.0.0 stability and performance

**2,100,000 reads completed without errors** on in-memory SQLite. A separate test ran 1,000,000 cycles. After each cycle, the test found zero outstanding result allocations and zero open SQLite statements.

| Workers | Reads | Errors | Reads/s | p50 (µs) | p95 (µs) | p99 (µs) |
|---:|---:|---:|---:|---:|---:|---:|
| 1 | 100,000 | 0 | 399,355 | 2.21 | 3.63 | 5.75 |
| 4 | 400,000 | 0 | 415,998 | 4.88 | 41.08 | 62.04 |
| 16 | 1,600,000 | 0 | 143,166 | 66.38 | 365.25 | 599.92 |

One run on Apple M5 Pro, macOS 26.7.3, Zig 0.17.1, ReleaseSafe, with other builds and tests running concurrently. Each worker executed 100,000 `SELECT ?` queries through a shared four-connection pool and checked each result. Measurements exclude disk and network I/O.

All 48 Debug tests passed. The SQLite text binding fuzz target completed 10,005 runs without failure. [Reproduce the measurements](https://github.com/companyjupiter/zig-orm/releases/tag/v1.0.0) · [All 8 release jobs passed](https://github.com/companyjupiter/zig-orm/actions/runs/50196040974)

## Local Redis prototype

Use the separate [key-value example](examples/redis.zig) with Redis 8.12.2 and Zig 0.17.1. The script starts a disposable server with a private Unix socket, no TCP listener and no persistence. Set REDIS_SERVER to the executable path if needed.

```sh
zig build redis-example -Dsqlite=false
sh examples/check-redis.sh
```

Each SET, GET or DEL opens its own socket. Keep the socket path alive for the client lifetime. GET writes into your buffer and distinguishes missing keys from empty values. Authentication, remote connections and pooling are outside this prototype.

## License

[MIT](LICENSE) © 2026 companyjupiter
