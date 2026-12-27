# Native drivers

## TCP sessions

`orm.Native.Client(.postgres)`, `orm.Native.Client(.mysql)` and `orm.Native.Client(.mariadb)` connect over TCP with mandatory certificate and DNS hostname verification. Provide an absolute CA bundle path or use the system trust store. Optional `address` controls the destination IP only. For managed databases normally leave it unset to resolve the hostname on reconnect.

```zig
const Client = orm.Native.Client(.postgres);
const cfg = orm.Native.Config{
    .io = init.io, .allocator = init.gpa,
    .host = "db.example.org", .port = 5432,
    .user = "app", .database = "app", .password = password,
    .ca_file = "/etc/db/ca.pem",
};
const db = try Client.open(cfg);
defer db.close();
const Users = orm.Model("users", struct { id: i64, name: []const u8 });
const Plan = Users.select(.postgres, &.{ .id, .name }, .id);
var rows: [1]Plan.Row = undefined;
var text: [256]u8 = undefined;
const found = try db.fetchInto(Plan, .{42}, &rows, &text);
```

Each session owns one stream. Use it serially and close exactly once. Await or cancel fetchAsync before any reuse. A rejected statement or a conversion error keeps the session once its response is read to the end. See [errors and session reuse](#errors-and-session-reuse). The caller controls credentials. PostgreSQL supports SCRAM-SHA-256 (password bytes supplied as-is) and password exchange within TLS. MySQL supports caching_sha2_password and mysql_native_password. See [automatic IAM login](#automatic-iam-login) for RDS.

Use `fetchAll` or `fetchOne` with an allocator when the size is unknown. Both return an [owned result](usage.md) to release with `deinit()`. `fetchOne` skips the remaining rows, so add a limit to large queries. `Model.exists` and `Relation.load` accept these clients. PostgreSQL also reads `Users.returning(...)` plans with `fetchInto`, `fetchOne` and `fetchAll`. If reading a returned row fails, the write may already be committed.

```zig
var page = try db.fetchAll(init.gpa, Plan, .{42});
defer page.deinit();
```

## Errors and session reuse

| Error | Session | Open transaction |
| --- | --- | --- |
| Rejected statement, such as `UniqueViolation` | Kept | Rolls back |
| Invalid argument, such as `DecimalOverflow`. Nothing was sent | Kept | Continues |
| Buffer too small, or a value that does not fit the field | Kept. Closed if more than 1 MiB of rows follows the failed row | Continues if kept |
| Rejected ROLLBACK, reset or health probe | Closed | Rolls back |
| Timeout, network failure or unexpected response | Closed | Rolls back |

Server errors use the [same names as the C drivers](errors.md). Codes without a name return `ServerError`. Set `db.diagnostic` to a caller-owned `orm.Diagnostic` for the server code and message. Failed logins always return `ServerError`. A COMMIT that the server rejects returns its own error, such as `SerializationFailure`, or `TransactionAborted` when it has no name.

A failed health probe retires the stream too. Close the client even if it
has already disconnected. [Measure a single TLS lookup](performance.md#pure-zig-tls-lookup-benchmark)
separately from the C adapter pool benchmarks.

For encrypted PEM keys, `PemStorage.scratch_allocator` controls temporary
scrypt memory in v3.1. The default remains the page allocator. Scratch
memory is wiped before it is freed. Keep the storage alive while the
identity is in use and call `deinit()` when finished.

## Query timeouts

Set `query_timeout_ms` on Native.Config to bound each read, write, transaction command, ping and reset on an established session. Zero disables the timer. A deadline requires Io.concurrent support. It excludes connection setup, pool admission and time in the application callback. On expiry the driver interrupts the socket, retires the connection and reports QueryTimeout. A timeout during COMMIT returns CommitOutcomeUnknown. A timed-out write can have succeeded. Check durable state before retrying. Closing a connection does not guarantee immediate server-side query cancellation.

For client certificate authentication and transport flushing, src/vendor/tls_client.zig adapts the Zig 0.17.1 standard TLS client under its included MIT license. Review these changes against upstream when upgrading Zig. See [remote probe](../examples/integration/remote.zig). To run with Docker and OpenSSL, build the probe and choose postgres, mysql or mariadb.

```sh
zig build-exe --dep orm -Mroot=examples/integration/remote.zig -Morm=src/root.zig -femit-bin=remote-probe
sh examples/check-remote.sh postgres ./remote-probe
ORM_TLS12=1 sh examples/check-remote.sh postgres ./remote-probe
```

## Client certificates

Configure `identity` on Native.Config. The identity borrows an ECDSA P-256 or RSA private key and a leaf-first DER certificate chain (omit the root). The encoded Certificate handshake must fit 15,000 bytes. Keep this storage alive through pool deinit, restrict file permissions, and erase private key storage on release. An identity requires the server to request a client certificate. Server trust and hostname checks remain mandatory. PostgreSQL supports certificate-only login with an empty password and a matching server cert rule. MySQL and MariaDB use an account password and REQUIRE X509.

```zig
const identity = try orm.Native.ClientIdentity.fromSec1(&.{leaf_der}, sec1_key_der);
var secure = cfg;
secure.identity = identity;
const session = try Client.open(secure);
defer session.close();
```

Use an unencrypted SEC1 DER private key with named prime256v1 parameters. The caller can also supply the 32-byte scalar via the key field. For RSA DER keys use fromPkcs1. For unencrypted PKCS#8 DER use fromPkcs8. RSA requires a standard RSA encryption key with 2048, 3072 or 4096 bits, exponent 65537 and a peer offering rsa_pss_rsae_sha256. For encrypted PKCS#8 use the following API with a passphrase supplied in memory.

```zig
var storage: orm.Native.ClientIdentity.PemStorage = .{};
defer storage.deinit();
cfg.identity = try orm.Native.ClientIdentity.fromEncryptedPem(&storage, chain_pem, encrypted_key_pem, passphrase);
```

For DER call fromEncryptedPkcs8 with storage, the borrowed DER chain, encrypted DER and passphrase. The supported ENCRYPTED PRIVATE KEY profile is PBES2 with PBKDF2-HMAC-SHA256 (8–128 byte salt, up to 2,000,000 iterations) and AES-128-CBC or AES-256-CBC. The same API also accepts PBES2 scrypt with AES-128/256-CBC and traditional RSA PRIVATE KEY or EC PRIVATE KEY PEM with Proc-Type: 4,ENCRYPTED and AES-128-CBC or AES-256-CBC. Traditional PEM uses OpenSSL's old MD5 derivation for import compatibility. Prefer encrypted PKCS#8 for new keys. DES, 3DES and AES-192 are unsupported.

For scrypt the driver checks N (a power of two greater than one), r (1–32), p (1–16), N × r ≤ 1,048,576 and N × r × p ≤ 2,097,152 before allocating. The main working buffer is capped at 128 MiB plus scratch space. The driver wipes and releases the temporary buffer before returning. Load the identity once per pool. Use trusted key material only. CBC does not authenticate the file. Protect the file and clear the caller-owned passphrase after loading. Keep storage alive and stationary until pool teardown.

For PEM, supply up to 16 leaf-first certificates and one unencrypted PRIVATE KEY, RSA PRIVATE KEY or EC PRIVATE KEY. The decoded private key must fit 4096 bytes. Keep storage at a stable address until all connections and pools are closed, then wipe the original key input as well.

```zig
var storage: orm.Native.ClientIdentity.PemStorage = .{};
defer storage.deinit();
cfg.identity = try orm.Native.ClientIdentity.fromPem(&storage, chain_pem, key_pem);
```

The test script generates short-lived credentials and checks rejected connections with missing or mismatched keys on both TLS versions.

### TLS maintenance

The daily [TLS Watch workflow](https://github.com/companyjupiter/zig-orm/actions/workflows/tls-watch.yml) compares the Zig stable version, stable source checksum and four upstream development files (TLS client, TLS definitions, certificate parser and trust bundle) with src/vendor/tls-review.json. It verifies the official source archive before reading it. Changes or retrieval failures fail the job. No upstream code is executed or merged. Run `python3 tools/tls_watch.py --online` for the same comparison. CI checks the installed files and the local adapter without network access. Review upstream diffs and security notices, port relevant fixes, rerun both TLS versions and update the reviewed hashes in the same commit. This detects changes in the monitored files and releases. It does not classify CVEs or cover every transitive dependency.

클라이언트 인증서는 ECDSA P-256과 RSA, DER 및 PEM 체인을 지원합니다. 암호화된 PKCS#8은 PBES2와 PBKDF2-HMAC-SHA256 또는 scrypt, AES-128/256-CBC 조합을 지원합니다. 기존 RSA·EC 암호화 PEM은 AES-128/256-CBC 형식만 지원합니다. 암호는 메모리로 전달하고 사용 후 지우세요. PostgreSQL 인증서 단독 로그인과 MySQL·MariaDB의 비밀번호 및 인증서 조합을 검증했습니다. TLS Watch는 매일 Zig 배포 및 TLS 관련 파일 변경을 확인하며 패치 적용은 코드 검토 후 진행합니다.

## Writes, transactions and pooling

Use `db.run(Users.insert(.postgres), .{ id, name })` for a bound write. INSERT, UPDATE and DELETE plans with a void row type return the affected row count. A single transaction callback runs on one session. Propagate errors from the callback. A business error rolls back. Nested transactions are rejected. After a rejected statement the transaction can only roll back. Later calls in the callback return `TransactionAborted` without sending anything, even if the callback catches the first error. A transport failure discards the physical connection, rolling back any uncommitted work on a transactional engine. Use InnoDB for MySQL and MariaDB. An uncertain COMMIT response returns CommitOutcomeUnknown. Reconcile state before retrying any write. The driver never replays a callback.

```zig
const Work = struct {
    fn insert(conn: Client, id: i64) !void {
        _ = try conn.run(Users.insert(.postgres), .{ id, "Ada" });
    }
    fn lease(conn: Client, id: i64) !void {
        try conn.transaction(id, insert);
    }
};
var pool = try orm.Pool(Client, 8).initElastic(init.io, cfg, .{
    .min = 1, .max = 4, .wait_ms = 500, .idle_ms = 30000,
});
defer pool.deinit();
try pool.withConnection(@as(i64, 42), Work.lease);
```

The native client works with initManaged and initElastic. Keep the configuration strings and allocator alive through deinit. Use a thread-safe allocator for concurrent access. Join workers before deinit. Do not copy, close or retain a borrowed connection. Complete all asynchronous operations before returning. Checkout admission is FIFO for queued callers. The wait deadline covers queueing only. On return PostgreSQL issues DISCARD ALL. MySQL and MariaDB issue COM_RESET_CONNECTION, select the original database and restore utf8mb4. A failed reset retires the connection. The next borrower reconnects with the pool's backoff policy.

The Linux CI probes run PostgreSQL 17.5, MySQL 8.4.5 and MariaDB 11.4.5 on loopback TCP for TLS 1.2 and 1.3. They check affected rows, Unicode parameters, commit visibility, callback rollback, duplicate-key failure, pool timeout and reconnect, and isolation of session variables. Cloud service latency, live Aurora failover and client certificate auth are outside this test.

원격 클라이언트의 run은 INSERT, UPDATE, DELETE 실행 후 영향받은 행 수를 반환합니다. transaction 콜백이 오류를 반환하면 롤백합니다. 연결 오류 시 해당 세션을 폐기하고, COMMIT 결과가 불확실하면 CommitOutcomeUnknown을 반환합니다. 자동으로 쓰기를 반복하지 않으므로 재시도 전에 결과를 확인하세요. 풀에서 빌린 연결은 직접 닫지 말고 비동기 작업을 모두 끝낸 후 반환하세요.

## Unix sockets

The optional `orm.Native.Postgres` and `orm.Native.MySql` clients use Zig std.Io streams. Each SELECT opens a fresh local Unix socket. PostgreSQL uses Parse, Bind, Describe and Execute with binary parameters and rows. The MySQL protocol uses COM_STMT_PREPARE and COM_STMT_EXECUTE for both MySQL and MariaDB. No C client is linked by the standalone [integration example](../examples/integration/native.zig).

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

Use only with a trusted local socket and an existing restricted account accepted without a password challenge, such as PostgreSQL peer authentication. Do not weaken authentication to enable this adapter. The integration fixtures use isolated containers without a network and disposable data. For statement caching and detailed diagnostics use the existing libpq and Connector/C drivers.

All [field types](usage.md#field-types) are supported. Set `.utc = true` before using orm.Timestamp with MySQL or MariaDB. Use generated SELECT plans. Statements, parameters and rows are not limited by driver buffers. A MySQL or MariaDB statement, parameter set or row must fit one 16 MiB packet and the server's `max_allowed_packet`. A PostgreSQL row must fit 64 MiB. No automatic retries. Test target OS and server versions before use.

## Reproduce on Linux x86-64

```sh
zig build-exe -target x86_64-linux --dep orm -Mroot=examples/integration/native.zig -Morm=src/root.zig -femit-bin=native-probe
sh examples/check-native.sh ./native-probe
sh examples/check-native-mysql.sh mysql ./native-probe
sh examples/check-native-mysql.sh mariadb ./native-probe
```

For arm64 Docker use aarch64-linux.

## 한국어

원격 접속에는 orm.Native.Client와 데이터베이스 DNS 이름을 사용합니다. 클라이언트가 TLS 인증서와 호스트명을 확인합니다. CA 파일은 절대 경로로 지정하며 생략하면 시스템 신뢰 저장소를 사용합니다. PostgreSQL의 SCRAM-SHA-256과 MySQL 계열의 caching_sha2_password 및 mysql_native_password를 지원합니다. 연결 하나는 순차적으로 사용하세요. 기존 로컬 Unix 소켓 조회 API는 그대로 사용할 수 있습니다.

query_timeout_ms는 연결 후 SQL 작업별 제한 시간입니다. 0은 비활성화입니다. 시간 초과 시 연결을 폐기하고 쓰기를 자동 재시도하지 않습니다. 연결 설정과 풀 대기는 별도입니다.

서버가 거절한 문장이나 변환 오류는 응답을 끝까지 읽은 뒤 연결을 유지합니다. 트랜잭션에서 문장이 거절되면 이후 호출은 `TransactionAborted`를 반환하고 롤백합니다. 인자 오류는 전송 전에 발견하므로 트랜잭션을 계속 쓸 수 있습니다. 시간 초과와 네트워크 오류는 연결을 닫습니다. 버퍼가 부족하고 실패한 행 뒤에 남은 행이 1MiB를 넘을 때나, 서버가 롤백, 초기화, 상태 확인을 거절할 때도 닫습니다. `fetchAll`과 `fetchOne`은 결과를 복사하므로 `deinit()`으로 해제하세요. PostgreSQL의 `RETURNING` 결과를 읽다가 실패해도 쓰기는 이미 커밋됐을 수 있습니다. MySQL 계열의 문장, 인자 묶음, 행은 각각 16MiB보다 작아야 합니다.

## Automatic IAM login

Use an IAM-enabled DB user and the exact RDS endpoint, port, region and CA bundle. Leave password empty. The driver signs locally in Zig. The default uses the EC2 instance role over IMDSv2. Choose another source explicitly outside EC2.

```zig
const cfg: orm.Native.Config = .{
    .io = init.io, .allocator = init.gpa,
    .host = "cluster.example.us-east-1.rds.amazonaws.com",
    .port = 5432, .user = "app", .database = "app",
    .ca_file = "/etc/rds/global-bundle.pem",
    .query_timeout_ms = 3000,
    .iam = .{ .region = "us-east-1" },
};
const db = try orm.Native.Client(.postgres).open(cfg);
defer db.close();
```

### Credential refresh

In 3.0 the native and C-backed RDS adapters share a credential resolver. Omitted source and .automatic select Pure Zig IMDSv2. There is no automatic CLI fallback. See the [upgrade guide](compatibility.md#upgrade-from-2x) before changing an existing deployment.

### Pure Zig sources

These modes run in the driver without an AWS CLI process, credential file or callback. A new physical connection, including a pool replacement, fetches credentials before opening the DB socket. There is no shared cache or background refresh. Expired responses, failed refreshes and redirects fail the open. Resolution uses a ten-second deadline with Io.concurrent support. Keep the system clock synchronized. Reuse a pool to limit STS traffic.

| Source | Configuration |
| --- | --- |
| EC2 | `.ec2` uses IMDSv2 token exchange and the attached instance role. No IMDSv1 fallback. |
| ECS | `.{ .ecs = init.environ_map.get("AWS_CONTAINER_CREDENTIALS_RELATIVE_URI").? }` uses the task endpoint on 169.254.170.2. Only /v2/credentials/ paths are accepted. |
| STS | `.{ .sts = .{ .bootstrap = keys, .role_arn = arn } }` calls AssumeRole. Omit role_arn for GetSessionToken with long-lived IAM user keys. |

```zig
cfg.iam = .{
    .region = "us-east-1",
    .source = .{ .sts = .{
        .bootstrap = try orm.Native.Iam.Credentials.fromEnv(init.environ_map),
        .role_arn = "arn:aws:iam::123456789012:role/database",
    } },
};
```

STS requests one-hour sessions by default. Use `.duration_seconds` from 900 through 3600 for a shorter session. Requests go through the regional HTTPS endpoint with system trust and SigV4. The application must supply valid bootstrap credentials for the lifetime of the configuration. Temporary bootstrap credentials are not themselves renewed. For a workload with an attached role, prefer EC2 or ECS. The loopback override and custom CA are exclusively for the local emulator. Keep all borrowed strings alive through pool shutdown.

For native EC2, ECS and STS logins, `db.iam_session` gives the access key ID fingerprint and the UTC expiry rounded down to the second. Use `try info.expired(now_seconds)` for diagnostics. This concerns the credential used at login. Expiration does not cause a background reconnect. Reuse established sessions normally.

### Compatibility modes

To use an installed AWS CLI profile, select `.source = .aws_cli`. Only this explicit mode runs `aws configure export-credentials --format process` through a trusted PATH. Configure a renewable role or other non-interactive source in AWS CLI v2. The CLI handles credential renewal. Static environment keys do not rotate themselves. Expired SSO logins may require signing in again. This synchronous operation adds process startup time to connection setup. It runs outside the query deadline. Reuse a pool.

For a CLI-free deployment, use `.source = .{ .process_file = "/run/secrets/aws.json" }`. A trusted sidecar must atomically replace the private file with AWS process-format JSON, Version 1, AccessKeyId, SecretAccessKey, optional SessionToken and optional Expiration (UTC seconds ending in Z or +00:00). Maximum 64 KiB. Credentials are reread on every open. Errors and expired exports fail the connection without falling back to earlier keys.

To supply fixed keys use `.source = .{ .credentials = try orm.Native.Iam.Credentials.fromEnv(init.environ_map) }`. Credentials.fromEnv borrows AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and optional AWS_SESSION_TOKEN. For custom refresh logic, replace .credentials with `.provider = .{ .context = ctx, .load = load }`. The callback signature is `fn (?*anyopaque) anyerror!orm.Native.Iam.Credentials`. Make it thread-safe and keep returned bytes valid through signing. The driver signs a fresh 900-second token for each physical connection, including pool replacements. Reusing an established session does not trigger a new login. Keep the clock synchronized. Never log tokens or credentials. MySQL clear-password exchanges require verified TLS and IAM mode.

See [AWS Emulator verification](cloud.md#native-iam-verification).


source 생략 시 순수 Zig로 EC2 인스턴스 역할을 사용합니다. ECS에서는 .ecs, STS에서는 .sts를 선택하세요. STS는 유효한 초기 키가 필요합니다. CLI 프로필을 쓰려면 .aws_cli를 명시하세요. 풀에서 이미 연결된 세션을 빌릴 때는 다시 인증하지 않습니다.
