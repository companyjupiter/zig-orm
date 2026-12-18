# Owned results and database operations / 결과 소유권과 DB 운영

## 0.2

All drivers support the following reads. The caller owns the result, including copied strings. Release it once even when empty. `fetchOne` takes the first match and returns zero or one rows. Use ordering to select a specific match. For unbounded queries use a cursor.

모든 드라이버에서 결과를 복사하므로 커서를 닫아도 문자열을 사용할 수 있습니다. 결과가 비어도 한 번은 해제하세요. `fetchOne`은 첫 행만, `fetchAll`은 전체를 복사합니다.

```zig
const Users = orm.Model("users", struct { id: i64, name: []const u8 });
const Find = Users.select(.sqlite, &.{.name}, .id);
var result = try db.fetchOne(allocator, Find, .{1});
defer result.deinit();
if (result.rows.len != 0) std.debug.print("{s}\n", .{result.rows[0].name});
```

SQLite, PostgreSQL, MySQL and MariaDB can generate an i64 primary key. Use `insertGenerated` to omit it. SQLite 3.35+ and PostgreSQL support the following example. DuckDB supports RETURNING with an ordinary write. For MySQL and MariaDB call `db.run(Add, args)` without RETURNING. SQLite row IDs may be reused after deletion.

자동 키는 별도 primary_key 없이 지정하세요. SQLite 3.35 이상과 PostgreSQL에서는 아래 예제로 생성된 ID를 조회할 수 있습니다. MySQL과 MariaDB에서는 RETURNING 없이 실행하세요.

```zig
_ = try db.run(Users.createTable(.sqlite, .{ .identity = .id }), .{});
const Add = Users.insertGenerated(.sqlite, .id);
var ids = try db.fetchAll(allocator, Users.returning(Add, &.{.id}), .{"Ada"});
defer ids.deinit();
```

SQLite only / SQLite 전용 타입

| Field | Storage |
| --- | --- |
| orm.Blob | BLOB, borrowed `bytes` until next step or close |
| orm.Uuid | BLOB, exactly 16 bytes |
| orm.Date | BIGINT, signed `days_since_epoch` from 1970-01-01 UTC |
| orm.Timestamp | BIGINT, signed `unix_micros` UTC |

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

`orm.Pool(orm.Postgres, 4)` and `orm.Pool(orm.MySql, 4)` borrow configuration strings, including credentials, until pool teardown. Keep them alive and unchanged. Each checkout adds a synchronous round trip (SELECT 1 or mysql_ping). A failed probe or unfinished transaction causes a replacement attempt before calling application code. Each available slot gets at most one attempt per checkout. If none can reconnect, the caller receives `ConnectionUnavailable`. The next checkout tries again. Server sessions are reset when returned. Replacement loses temporary tables, prepared statements and session settings.

PostgreSQL·MySQL·MariaDB 풀은 대여할 때 연결을 확인합니다. 설정 문자열은 풀 해제까지 유지하세요. 새 세션에서는 임시 테이블과 세션 설정이 사라집니다. 콜백 도중 끊어지면 오류를 호출자에게 반환하고 다음 대여 때 복구합니다. 쓰기 중복을 막기 위해 콜백을 자동 재실행하지 않습니다. 커밋 결과가 불분명하면 저장 상태부터 확인하세요.

Direct connections and embedded databases have no automatic replacement. The [integration fixture](../examples/server.zig) shuts down its own client socket and verifies recovery on the next checkout without replaying the interrupted callback.

## 0.5 · Connection and batch controls

- `try Pool.initManaged(io, config, 250)` enables a semaphore queue with a 250 ms admission timeout (`error.Timeout`). Connection and statement time are separate. Failed opens back off per slot from 100 ms to 5 s. `Pool.init` retains immediate admission and no backoff.
- Set PostgreSQL `connect_timeout` in libpq conninfo and call `try db.statementTimeout(ms)`. For Connector/C set `connect_seconds` and `io_seconds` (defaults 5 and 30) and call `try db.statementTimeout(.mysql, ms)` or use `.mariadb`. MySQL MAX_EXECUTION_TIME applies to eligible SELECTs. These controls do not impose a wall-clock deadline on an entire callback.
- PostgreSQL rolls back and runs DISCARD ALL on return. Connector/C resets the session and restores utf8mb4. SQLite rolls back open transactions but retains connection-local settings and temporary objects. Close cursors before returning. A failed reset discards the slot. Never infer that a write failed from a cleanup error.
- PostgreSQL and MySQL/MariaDB `transactionRetry(attempts, context, callback)` retry deadlocks only after successful rollback. PostgreSQL also supports serialization failures. Propagate errors, use transactional tables and keep external side effects outside retryable callbacks.
- `try Users.insertBatched(db, .sqlite, rows)` uses the live SQLite bind limit or a 65,535 parameter ceiling on other drivers. It selects powers of two up to 16 rows to bound generated code size. This helper owns one transaction. Use transactional tables and keep individual values below packet limits.

연결 대기 시간과 DB 쿼리 제한은 별도입니다. 연결을 반환할 때 열린 트랜잭션을 정리합니다. 재시도 콜백에는 외부 결제나 메시지 전송을 넣지 마세요. 일괄 삽입은 전체 묶음이 한 트랜잭션으로 실행됩니다.
