# Native socket reads

The optional `orm.Native.Postgres` and `orm.Native.MySql` clients use Zig std.Io streams. Each SELECT opens a fresh local Unix socket. PostgreSQL uses Parse, Bind, Describe and Execute with binary parameters and rows. The MySQL protocol uses COM_STMT_PREPARE and COM_STMT_EXECUTE for both MySQL and MariaDB. No C client is linked by the standalone [integration example](../examples/native.zig).

```zig
const db = orm.Native.Postgres{
    .io = init.io, .path = "/var/run/postgresql/.s.PGSQL.5432",
    .user = "app", .database = "app",
};
const Users = orm.Model("users", struct { id: i64, name: []const u8 });
const Plan = Users.select(.postgres, &.{ .id, .name }, .id);
var rows: [1]Plan.Row = undefined;
var text: [256]u8 = undefined;
var pending = try db.fetchAsync(Plan, .{42}, &rows, &text);
const found = try pending.await(init.io);
```

Use fetchInto for synchronous calls. fetchAsync schedules concurrent work on the supplied Io implementation. It can return ConcurrencyUnavailable. Keep the driver config, argument slices and disjoint output buffers alive until await or cancel completes. Discard outputs on failure. One operation owns its connection. No connection pool or transaction spans these calls.

Use only with a trusted local socket and an existing restricted account accepted without a password challenge, such as PostgreSQL peer authentication. Do not weaken authentication to enable this adapter. The integration fixtures use isolated containers without a network and disposable data. For remote TCP, authenticated cloud deployments, TLS, writes, transactions, pooling, statement caches, detailed diagnostics and other types keep the existing libpq and Connector/C drivers.

Supported scalar types are i64 (signed BIGINT), f64 (double), bool and byte-slice text, including nullable fields. Use generated SELECT plans. Statement and binding scratch space is 32 KiB. MySQL limits each incoming packet to 32 KiB. PostgreSQL rejects frames over 64 MiB. No automatic retries. Test target OS and server versions before use.

## Reproduce on Linux x86-64

```sh
zig build-exe -target x86_64-linux --dep orm -Mroot=examples/native.zig -Morm=src/root.zig -femit-bin=native-probe
sh examples/check-native.sh ./native-probe
sh examples/check-native-mysql.sh mysql ./native-probe
sh examples/check-native-mysql.sh mariadb ./native-probe
```

For arm64 Docker use aarch64-linux.

## 한국어

순수 Zig 클라이언트는 로컬 Unix 소켓에서 매번 연결을 열어 타입이 지정된 SELECT를 실행합니다. fetchAsync 호출 후 await 또는 cancel이 끝날 때까지 인자와 결과 버퍼를 유지하세요. 비밀번호 인증 요청이 없는 로컬 계정만 지원합니다. 기존 인증 정책을 완화하지 마세요. 원격 접속, TLS, IAM, 트랜잭션과 연결 풀에는 기존 드라이버를 사용하세요.
