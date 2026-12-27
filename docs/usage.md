# Owned results and database operations / 결과 소유권과 DB 운영

## Reading owned rows / 조회 결과의 수명

In v3.1, use `orm.OwnedResult(Find.Row)` to name the return type of a lookup helper. `result.first()` returns `?Row` without allocating. Any slices in that row expire at `result.deinit()`. In v3.0.0 check `result.rows.len` before indexing.

v3.1에서는 조회 함수의 반환 타입을 `orm.OwnedResult(Find.Row)`로 지정할 수 있습니다. `result.first()`는 추가 할당 없이 `?Row`를 반환합니다. 행에 포함된 슬라이스는 `result.deinit()` 전까지만 유효합니다. v3.0.0에서는 `result.rows.len`을 확인한 뒤 인덱스로 접근하세요.

The SQLite, libpq, Connector/C and DuckDB adapters and the [Pure Zig TLS clients](native.md#tcp-sessions) support the following reads. The caller owns the result, including copied strings. Release it once even when empty. `fetchOne` takes the first match and returns zero or one rows. Use ordering to select a specific match. For unbounded queries use a cursor.

SQLite, libpq, Connector/C, DuckDB 어댑터와 순수 Zig TLS 클라이언트에서는 결과를 복사하므로 커서를 닫아도 문자열을 사용할 수 있습니다. 결과가 비어도 한 번은 해제하세요. `fetchOne`은 첫 행만, `fetchAll`은 전체를 복사합니다.

```zig
const Users = orm.Model("users", struct { id: i64, name: []const u8 });
const Find = Users.select(.sqlite, &.{.name}, .id);
var result = try db.fetchOne(allocator, Find, .{1});
defer result.deinit();
if (result.first()) |user| std.debug.print("{s}\n", .{user.name});
```

SQLite, PostgreSQL, MySQL and MariaDB can generate an i32 or i64 primary key. Use `insertGenerated` to omit it. SQLite 3.35+ and PostgreSQL support the following example. DuckDB supports RETURNING with an ordinary write. For MySQL and MariaDB call `db.run(Add, args)` without RETURNING. SQLite row IDs may be reused after deletion.

자동 키는 별도 primary_key 없이 지정하세요. SQLite 3.35 이상과 PostgreSQL에서는 아래 예제로 생성된 ID를 조회할 수 있습니다. MySQL과 MariaDB에서는 RETURNING 없이 실행하세요.

```zig
_ = try db.run(Users.createTable(.sqlite, .{ .identity = .id }), .{});
const Add = Users.insertGenerated(.sqlite, .id);
var ids = try db.fetchAll(allocator, Users.returning(Add, &.{.id}), .{"Ada"});
defer ids.deinit();
```

## Field types

Every driver accepts the same field types since 3.6. The table shows the columns that `createTable` generates. [examples/types.zig](../examples/types.zig) uses them in one model.

3.6부터 모든 드라이버에서 같은 필드 타입을 쓸 수 있습니다. 표는 `createTable`이 만드는 컬럼입니다.

| Field | PostgreSQL | MySQL, MariaDB | DuckDB | SQLite |
| --- | --- | --- | --- | --- |
| `i16`, `u8` | SMALLINT | SMALLINT | SMALLINT | BIGINT |
| `i32`, `u16` | INTEGER | INT | INTEGER | BIGINT |
| `i64`, `u32` | BIGINT | BIGINT | BIGINT | BIGINT |
| enum | TEXT | VARCHAR(longest name) | VARCHAR | TEXT |
| `orm.Uuid` | UUID | BINARY(16) | UUID | BLOB, 16 bytes |
| `orm.Blob` | BYTEA | LONGBLOB | BLOB | BLOB |
| `orm.Date` | DATE | DATE | DATE | BIGINT, days since 1970-01-01 |
| `orm.Timestamp` | TIMESTAMPTZ | DATETIME(6) | TIMESTAMP | BIGINT, Unix microseconds |
| `orm.Decimal(p, s)` | NUMERIC(p,s) | DECIMAL(p,s) | DECIMAL(p,s) | TEXT |
| `orm.Json` | JSONB | JSON | JSON | TEXT |

Existing tables need no casts in SQL. A field reads integer columns up to 64 bits and checks the range, so `i64` reads `integer` and `serial` columns, and `u32` reads `INT UNSIGNED`. Values outside the field return `IntegerOutOfRange` instead of wrapping. `f64` reads 32-bit floats. Enums also read and write native PostgreSQL, MySQL and DuckDB enum columns.

기존 테이블을 SQL 캐스팅 없이 읽습니다. 정수는 컬럼 폭과 상관없이 읽고 필드 범위를 넘으면 값을 자르지 않고 `IntegerOutOfRange`를 반환합니다.

### Rules

- **Enums** store the tag name. Unknown names return `InvalidEnum`. Filters accept equality, lists and null checks. Ordering is a compile error because text and native enums sort differently.
- **Decimal** holds `unscaled`, an `i128` equal to the value times 10^s, with up to 38 digits (scale up to 30 on MySQL and MariaDB). Use `parse("19.90")` and `{f}`. It never passes through a float. A column with more decimals is read only when the value stays exact, otherwise `DecimalInexact`. SQLite stores text, so only equality and null checks compile there.
- **Json** holds the document text. `value.parse(T, allocator)` returns `std.json.Parsed(T)`. Filters accept null checks only. PostgreSQL `jsonb` does not keep whitespace or key order.
- **Timestamp** is a UTC instant in microseconds. PostgreSQL `timestamp` without a time zone is read as UTC.
- **Borrowed values** in `Json`, `Blob` and text follow the cursor lifetime. Owned results copy them.

### MySQL and MariaDB time zones

`TIMESTAMP` columns convert through the session time zone. Set `.utc = true` in `orm.MySql.Config`, `orm.Native.Config`, `orm.Native.MySql` or `orm.Rds.Config` before using `orm.Timestamp`. Without it, plans with a Timestamp field return `UtcSessionRequired` before anything is sent. The driver sets the session to `+00:00` after connecting and after every pool reset. The default is false, so existing applications keep their session time zone. Raw SQL that relies on `NOW()` in local time changes meaning on a UTC session.

MySQL과 MariaDB에서 `orm.Timestamp`를 쓰려면 연결 설정에 `.utc = true`를 지정하세요. 지정하지 않으면 실행 전에 `UtcSessionRequired`를 반환합니다. 같은 연결의 `NOW()`도 UTC가 되므로 기존 SQL을 확인하세요.

### Custom types

```zig
const Email = struct {
    text: []const u8,
    pub const Sql = []const u8;
    pub fn toSql(self: Email) Sql {
        return self.text;
    }
    pub fn fromSql(value: Sql) !Email {
        if (std.mem.findScalar(u8, value, '@') == null) return error.InvalidEmail;
        return .{ .text = value };
    }
};
```

`Sql` must be one of the built-in non-optional types. Errors from `fromSql` reach the caller. When `toSql` has to render new text, declare `pub const sql_buffer_len = N` and take a second parameter `buf: *[N]u8`. For example, a `CHAR(36)` UUID uses N = 36. Such types cannot hold slices. Types that hold slices are copied into owned results through `toSql` and `fromSql`, so a round trip must return an equal value.

### Limits to check before deploying

- Run `db.checkColumns(Model)`. It reports columns that would lose data for this model, not differences from the generated DDL. A narrower integer column passes because the server rejects values that do not fit.
- PostgreSQL, MySQL, MariaDB and DuckDB **round** decimals and timestamps written to a column with fewer decimals or less time precision. The ORM does not look up columns on each write. `checkColumns` finds these.
- MySQL and MariaDB **truncate** out-of-range integers when strict SQL mode is off. Keep `STRICT_TRANS_TABLES`.
- DuckDB `TIMESTAMPTZ` is unsupported. Reads return `ColumnType`, but a write can shift by the session time zone.
- The ORM does not validate JSON when writing. JSON columns are validated by the server. SQLite TEXT and a plain MariaDB `LONGTEXT` are not.
- MariaDB's native `UUID` type, DuckDB `HUGEINT`, arrays, `u64`, `f32` and intervals are unsupported.
- The AWS Emulator mode accepts integers, enums and custom types over them, in addition to its previous types.

배포 전에 `checkColumns`를 실행하세요. PostgreSQL, MySQL 계열, DuckDB는 자릿수가 더 작은 컬럼에 쓴 소수와 시각을 반올림할 수 있습니다. 엄격 모드를 끈 MySQL은 범위를 넘는 정수를 자릅니다. DuckDB `TIMESTAMPTZ`는 지원하지 않으며, JSON 문법은 서버의 JSON 컬럼만 검증합니다.

Pass `.sqlite = false` in b.dependency options to omit SQLite linkage and examples. For example, `zig build -Dsqlite=false -Dpostgres=true` builds the libpq examples.

## 0.3

```zig
const Pool = orm.Pool(orm.Db, 4);
var pool = try Pool.init("app.db");
defer pool.deinit();
const Work = struct {
    fn read(conn: orm.Db, id: i64) !void {
        var rows = try conn.query(Find, .{id});
        defer rows.close();
        _ = try rows.next();
    }
};
try pool.withConnection(@as(i64, 1), Work.read);
```

Each slot opens independently. A SQLite memory database is private to its connection. Keep the pool stationary, finish transactions and cursors inside the callback, and join all workers before deinit. Saturation returns `PoolExhausted` immediately. Server connections are checked before each callback. See recovery below. Use thread-safe client builds.

연결 풀은 빈 연결이 없으면 대기 없이 오류를 반환합니다. 콜백 안에서 트랜잭션과 커서를 끝내세요. 서버 연결의 상태를 콜백 실행 전에 확인합니다. 모든 작업을 종료한 뒤 풀을 해제하세요.

### SQLite

```zig
try db.busyTimeout(1000);
try db.migrate(&.{
    "CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT NOT NULL)",
    "CREATE INDEX users_name ON users(name)",
});
const insert = try db.prepareWrite(Users.insert(.sqlite));
defer insert.close();
_ = try insert.run(.{1, "Ada"});
_ = try insert.run(.{2, "Grace"});
```

The timeout is for lock waits in milliseconds. Migrations reserve PRAGMA user_version as a step count. Append only trusted, transactional SQL. Never include transaction control or change user_version in a step. New steps run under BEGIN IMMEDIATE and roll back together. No down migrations or history checksums. A prepared write caches one plan per handle. Close before the connection. Set `db.trace` to a `*const fn([]const u8) void` to observe templates. Raw exec SQL may contain secrets.

잠금 대기 시간은 밀리초 단위입니다. 마이그레이션은 user_version을 사용합니다. 기존 단계는 그대로 두고 새 SQL만 뒤에 추가하세요. 트랜잭션 제어문과 user_version 변경은 금지합니다. 준비한 쓰기 구문은 연결을 닫기 전에 해제하세요. trace에는 원본 SQL이 전달되므로 민감한 값에 주의하세요.

## Read statement cache / 읽기 구문 캐시

```zig
var cached = try db.prepareRead(Find);
defer cached.close();
for ([_]i64{ 1, 2, 3 }) |id| {
    var rows = try cached.query(.{id});
    defer rows.close();
    if (try rows.next()) |user| std.debug.print("{s}\n", .{user.name});
}
```

SQLite, PostgreSQL, MySQL, MariaDB and DuckDB support this explicit cache. Each handle retains one prepared SELECT on one connection. Every call binds new parameters and reads fresh results. Ordinary `db.query` stays uncached. Keep the handle in place while in use, close each cursor before reuse and close the handle before the connection. SQLite and Connector/C return `CursorActive` on overlapping use. PostgreSQL uses a named server statement, so use a stable session and close after transaction rollback if a transaction has failed. Reprepare after schema changes.

핸들 하나가 한 연결에서 SELECT 구문 하나를 보관합니다. 매번 인자를 다시 바인딩하고 실제 데이터를 조회합니다. 커서를 닫고 다음 조회를 실행하세요. 풀에서는 콜백 안에서 핸들을 생성하고 닫으세요. 연결이나 구문 핸들을 복사해 다른 요청에 넘기지 마세요.

## Pool recovery / 연결 복구

`orm.Pool(orm.Postgres, 4)` and `orm.Pool(orm.MySql, 4)` borrow configuration strings, including credentials, until pool teardown. Keep them alive and unchanged. Managed server pools check local driver state instead of sending a second probe when a successful session reset is less than 1 ms old (awake time). The acknowledgement can be used once, whether the next borrower was queued or the slot was briefly free. All other checkouts use a synchronous probe (`SELECT 1` or `mysql_ping`). A disconnect after either check can still reach the callback, which the pool never replays. A failed probe or unfinished transaction causes a replacement attempt before calling application code. Each available slot gets at most one attempt per checkout. If none can reconnect, the caller receives `ConnectionUnavailable`. The next checkout tries again. Server sessions are reset when returned. Replacement loses temporary tables, prepared statements and session settings.

PostgreSQL·MySQL·MariaDB의 `initManaged` 풀은 세션 초기화 성공 응답이 1ms 미만이면 대기자 유무에 관계없이 한 번만 해당 응답과 드라이버 상태로 연결을 확인합니다. 그 외에는 서버에 직접 확인합니다. 설정 문자열은 풀 해제까지 유지하세요. 새 세션에서는 임시 테이블과 세션 설정이 사라집니다. 콜백 도중 끊어지면 오류를 호출자에게 반환하고 다음 대여 때 복구합니다. 쓰기 중복을 막기 위해 콜백을 자동 재실행하지 않습니다. 커밋 결과가 불분명하면 저장 상태부터 확인하세요.

Direct connections and embedded databases have no automatic replacement. The [integration fixture](../examples/integration/server.zig) shuts down its own client socket and verifies recovery on the next checkout without replaying the interrupted callback.

### PostgreSQL pool reads

With libpq 14 or later, a PostgreSQL pool can fetch one SELECT into owned memory. For example, given a managed PostgreSQL pool and allocator:

```zig
const Echo = struct {
    pub const dialect = orm.Dialect.postgres;
    pub const Args = @Tuple(&.{[]const u8});
    pub const Row = struct { value: []const u8 };
    pub const sql = "SELECT $1::text";
};
var result = try pool.fetchAll(allocator, Echo, .{"hello"});
defer result.deinit();
```

Use a trusted plan starting with `SELECT `. The prefix check cannot guarantee that functions are free of side effects. The driver sends a bound query and `DISCARD ALL` in separate [libpq pipeline](https://www.postgresql.org/docs/16/libpq-pipeline-mode.html) segments. It waits for both responses and an idle connection before reuse. An incomplete pipeline retires the slot. No query is replayed. Keep using `withConnection` for transactions, multiple statements and cursor access.

PostgreSQL 풀의 단일 SELECT에만 적용됩니다. 결과는 연결 반환 후에도 유효하며 호출자가 `deinit()`으로 해제합니다. 초기화 확인에 실패하면 연결을 폐기하며 쿼리를 재실행하지 않습니다.

### Single-read callbacks

Use the `Echo` plan above with a four-slot PostgreSQL pool. The callback signature opts in to the same libpq 14+ pipeline as `pool.fetchAll`. The pool type must match the pool you created.

```zig
const Pool = orm.Pool(orm.Postgres, 4);
const Work = struct {
    fn read(db: *Pool.SingleRead, a: std.mem.Allocator) !void {
        var result = try db.fetchAll(a, Echo, .{"hello"});
        defer result.deinit();
        if (result.rows.len != 1) return error.UnexpectedCount;
    }
};
try pool.withConnection(allocator, Work.read);
```

The borrowed handle is valid only inside this callback. Do not share it across threads. One attempt consumes it even on error. A second call returns `error.ReadAlreadyUsed`. The pool keeps the slot until the callback returns and discards it if cleanup is unconfirmed. A callback without a read gets normal cleanup. The one-use health acknowledgement ages from before sending the query, so slow callbacks cannot refresh it. Use `orm.Postgres` for transactions, raw handles or multiple commands.

콜백 매개변수를 `*Pool.SingleRead`로 지정해야 단일 조회 경로를 사용합니다. 첫 시도가 실패해도 다시 조회할 수 없습니다. 콜백 밖으로 핸들을 넘기지 마세요. 트랜잭션이나 여러 명령에는 기존 `orm.Postgres`를 사용하세요.

## 0.5 · Connection and batch controls

- `try Pool.initManaged(io, config, 250)` enables FIFO handoff to queued callers with a 250 ms admission timeout (`error.Timeout`). Connection and statement time are separate. Failed opens back off per slot from 100 ms to 5 s. `Pool.init` retains immediate admission and no backoff.
- Set PostgreSQL `connect_timeout` in libpq conninfo and call `try db.statementTimeout(ms)`. For Connector/C set `connect_seconds` and `io_seconds` (defaults 5 and 30) and call `try db.statementTimeout(.mysql, ms)` or use `.mariadb`. MySQL MAX_EXECUTION_TIME applies to eligible SELECTs. These controls do not impose a wall-clock deadline on an entire callback.
- PostgreSQL rolls back and runs DISCARD ALL on return. Connector/C resets the session and restores utf8mb4. On MySQL 8.0.11 through 8.x and MariaDB 11.4.x with a configured database, the pool [checks the reset state](performance.md#postgresql-and-mariadb-pool-latency) before reapplying settings. On MariaDB 11.4, short plain parameterized SELECTs using the MariaDB dialect can send prepare and execute together. Result column counts are checked after execution on this path. Prepared cursors, writes and more complex syntax retain separate preparation. SQLite rolls back open transactions but retains connection-local settings and temporary objects. Close cursors before returning. A failed reset discards the slot. Never infer that a write failed from a cleanup error.
- PostgreSQL and MySQL/MariaDB `transactionRetry(attempts, context, callback)` retry deadlocks only after successful rollback. PostgreSQL also supports serialization failures. Propagate errors, use transactional tables and keep external side effects outside retryable callbacks.
- `try Users.insertBatched(db, .sqlite, rows)` uses the live SQLite bind limit or a 65,535 parameter ceiling on other drivers. It selects powers of two up to 16 rows to bound generated code size. This helper owns one transaction. Use transactional tables and keep individual values below packet limits.

연결 대기 시간과 DB 쿼리 제한은 별도입니다. 연결을 반환할 때 열린 트랜잭션을 정리합니다. 재시도 콜백에는 외부 결제나 메시지 전송을 넣지 마세요. 일괄 삽입은 전체 묶음이 한 트랜잭션으로 실행됩니다.

## 0.7 · Relations and analytical queries / 관계와 집계

See the [five-driver fixture](../examples/integration/relations.zig) for executable models, writes and reads. The query builder uses Zig fields and binds values in filter order. The smaller checkedSelect SQL parser retains its existing grammar.

### Eager loading

```zig
const Teams = orm.Model("teams", struct { id: i64, label: []const u8 });
const Members = orm.Model("members", struct { id: i64, team: i64, name: ?[]const u8 });
const Links = orm.Model("links", struct { team: i64, member: i64 });
const Roster = orm.Relation(Teams, .id, Members, .team, .many);
const Shared = orm.ManyToMany(Teams, .id, Links, .team, .member, Members, .id);
var teams = try Roster.load(db, allocator, .sqlite);
defer teams.deinit();
for (teams.rows) |group| {
    std.debug.print("{s} {d}\n", .{group.parent.label, group.children.len});
}
```

Each load runs one ordered LEFT JOIN and materializes all projected values in an arena. Parent keys must be unique, and relation and link keys must be non-null integers or Uuid of the same type on both sides. Child order is unspecified. Empty parents receive an empty slice. Use `.one` for zero or one child. More than one match returns `CardinalityViolation`. Enforce uniqueness and foreign keys in the schema. Many-to-many links should be unique pairs. For large results use `db.query(Roster.plan(.sqlite), .{})` to consume flat rows.

관계 조회는 부모마다 별도 쿼리를 실행하지 않습니다. 한 번의 조인 결과 전체를 메모리에 담으므로 큰 테이블은 평면 쿼리로 읽으세요. 부모 키는 고유해야 하며 일대일 관계에서 자식이 중복되면 오류를 반환합니다.

### Filter and limit relations

`loadWhere` reads selected parents and children in the same single query.

```zig
var page = try Roster.loadWhere(db, allocator, .sqlite, .{
    .parents = .{ .filters = &.{.{ .field = .label, .op = .like }}, .order_by = .label, .tie_breaker = .id, .limit = 20 },
    .children = .{ .filters = &.{.{ .field = .name, .op = .is_not_null }}, .order_by = &.{.{ .field = .id }} },
}, .{"r%"});
defer page.deinit();
```

`parents` takes the same options as `find`, including `bind_limit` and `bind_after`. The limit counts parents, so no parent loses children to it. Parents with equal sort values are ordered by the parent key, so offset pages neither repeat nor skip them on unchanged data. With `bind_after`, set `tie_breaker` to the key unless `order_by` is unique. Parents without a matching child stay with an empty slice. `.one` counts only children that pass the filter. Bind the parent values first, in `find` order, then the child filter values. The number of children per parent is not limited. Use `Roster.planWhere(d, options)` for flat rows.

`loadWhere`는 고른 부모와 자식만 한 번의 쿼리로 읽습니다. LIMIT은 부모 수에 적용되어 자식이 잘리지 않습니다. 조건에 맞는 자식이 없는 부모도 빈 목록으로 남습니다. 부모 조회의 값을 먼저, 자식 필터의 값을 나중에 바인딩하세요. 부모마다 읽는 자식 수는 제한하지 않습니다.

### Filters, subqueries and grouping

```zig
const Source = Members.find(.postgres, &.{.team}, .{ .filters = &.{
    .{ .field = .id, .op = .in_list, .list_size = 2 },
    .{ .field = .id, .op = .between },
    .{ .field = .name, .op = .like },
} });
const Match = Teams.whereIn(&.{.label}, .id, Source, .cte);
var rows = try db.query(Match, .{ 10, 11, 9, 11, "A%" });
defer rows.close();
```

Use `.subquery` for inline IN (SELECT ...), or `.cte` for WITH. The source must project one field matching the outer field type. Use ordinary query for WITH plans. BETWEEN is inclusive. IN requires positive compile-time list_size. LIKE takes a bound SQL pattern.

`Members.summarize(.postgres, .id, .team, true)` groups by team and binds one i64 minimum row count for HAVING. With false there are no bindings. Pass null instead of .team for a global summary. Results contain the optional grouping field `key` when grouped, COUNT(*) as `total`, nullable f64 `sum` and `avg`, and nullable `min` and `max` in the original numeric type. Large integer sums may lose precision or exceed a backend's range. Empty input without grouping produces count zero and null numeric values.

### Soft delete and timestamps

For an explicit lifecycle use `const Notes = Entry.tracked(.sqlite, .id);` with required i64 created_at and updated_at plus ?i64 deleted_at. Use a unique non-managed key. The database clock supplies Unix seconds. Bind all ordinary fields in declaration order to `Notes.add`. Pass the new value then the key to `Notes.change(.body)`. Pass just the key to `Notes.softDelete` and `Notes.restore`. `Notes.visible(&.{.id, .body})` returns active rows.

소프트 삭제와 자동 시간 기록은 tracked API를 선택한 경우에 적용됩니다. 일반 find, 관계 조회와 집계에는 삭제된 행도 포함됩니다. 일반 delete는 실제 데이터를 삭제합니다. 시간 단위는 초이므로 같은 초에 수정한 값은 같을 수 있습니다.

## Elastic network pools

Use `orm.Pool(orm.Postgres, 32).initElastic(io, config, .{ .min = 2, .max = 12, .wait_ms = 500, .idle_ms = 30000, .lifetime_ms = 600000, .leak_ms = 5000 })`.
The compile-time capacity bounds runtime max. The first min slots open immediately. Additional connections open on demand. Checkout retires expired connections before reuse. Schedule `pool.reap()` periodically to close idle surplus during quiet periods. `pool.overdue()` counts long checkouts including cleanup, without interrupting callbacks. Zero disables each lifecycle threshold. Keep config alive and join all callers including maintenance before deinit.

## Server result buffers

Postgres and MySql (including MariaDB) expose the same `db.fetchInto(Plan, args, rows, text)` as SQLite. Discard both buffers on error. Text borrows the caller buffer. Use disjoint storage. MySQL also offers `db.fetchWithScratch(Plan, args, rows, text, scratch)` with a separate 16-byte aligned byte slice for column bindings and values. Size for all bindings and each column's largest value plus alignment. Undersized buffers return ScratchTooSmall. Up to 16 parameter bindings use stack space.

In the one-row fixtures in examples/integration/buffers.zig, the Zig fixed-buffer allocator used 344 bytes for PostgreSQL and 336 for each Connector/C engine via fetchAll. fetchInto used zero Zig result allocator bytes, copying 30 and 23 bytes of text respectively. The projections differ. This excludes client-library allocations, the supplied buffers and stack space. The default MySQL cursor still allocates C bindings. Use fetchWithScratch to avoid those allocations.

## Prometheus and slow traces

Keep an `orm.Observer.Prometheus` value at a stable address and set Observer.metrics to its pointer. Pass the observer to the driver. In your HTTP metrics handler call `try metrics.write(writer)` and optionally `try orm.Observer.Prometheus.writePool(&pool, writer)` once per response. Flush the writer and serve as text/plain version 0.0.4. Use one pool per endpoint. Counters are relaxed snapshots. Query duration is accumulated at microsecond precision. Close cursors to finish measurements.

Set slow_ms and on_slow for a dedicated slow-event callback. The existing emit callback still receives every event. Both receive the same context and can serialize Event.otlp. Callbacks execute inline and must be thread-safe. Keep exporter network traffic outside the callback. Labels contain engine and operation only.

## Direct pool leases

Use [a scoped lease](../examples/lease.zig) for multiple operations on one connection.
Acquire once, keep the lease in one scope and never copy it. Close all cursors and
await asynchronous work before release. Keep config and diagnostic buffers alive.
Call exactly one of `release()` (deferred cleanup) or `finish()` (reports reset
errors, including on a successful query). Both discard a failed session before
returning its slot. A reset failure does not establish whether a write committed.
The managed queue and reset policy are shared with `withConnection`.
For SQLite each in-memory connection has its own database.

`lease.diagnose(&snapshot)` attaches a caller-owned diagnostic to a lease of
a C driver. Use `snapshot.clear()` before the next operation. A later lease
does not inherit this pointer. Inspect `pool.lastOpenError()` for the last
failed reconnect across all slots. It may predate a successful reconnect.

연결은 한 범위에서만 사용하고 복사하지 마세요. 커서와 비동기 작업을 먼저
종료한 뒤 `release()`와 `finish()` 중 하나만 호출합니다. 두 방식 모두
세션 초기화 실패 시 연결을 폐기합니다. 초기화 실패 후 쓰기를 자동으로
재시도하지 마세요. SQLite 메모리 DB는 연결마다 독립적입니다.
