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

Each slot opens independently. A SQLite memory database is private to its connection. Keep the pool stationary, finish transactions and cursors inside the callback, and join all workers before deinit. Saturation returns `PoolExhausted` immediately. No automatic reconnect or session reset. Rebuild the pool after a broken connection. Use thread-safe client builds.

연결 풀은 빈 연결이 없으면 대기 없이 오류를 반환합니다. 콜백 안에서 트랜잭션과 커서를 끝내세요. 연결을 자동으로 재설정하지 않습니다. 모든 작업을 종료한 뒤 풀을 해제하세요.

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
