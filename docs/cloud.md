# RDS and Aurora

For PostgreSQL pass libpq conninfo with `sslmode=verify-full sslrootcert=/path/to/bundle.pem`. For MySQL set `Config.tls_ca` to the CA file. Use the database DNS hostname. Test your Connector/C version and auth plugins before deployment.

For [Pure Zig IAM](native.md#automatic-iam-login), use Native.Config.iam. For the C-backed drivers use `orm.Pool(orm.Rds.Iam(orm.Postgres), 8).initManaged(io, config, 5000)` or substitute `orm.MySql`. Supply an `orm.Rds.Config` with io, thread-safe allocator, region, host, port, user, database and ca. Each new physical connection signs in Zig. Both adapters default to IMDSv2. Pass `.source = .aws_cli` to keep AWS CLI credentials. No tokens are cached. Keep config alive. The pool callback receives a wrapper with a `.db` field. Configure AWS credentials and IAM DB access separately. Signing is synchronous and outside the checkout wait timeout.

## Local smoke test

Build the [AWS Emulator Docker image](https://docs.aws.amazon.com/emulator/latest/userguide/getting-started-docker.html) as aws-emulator. With AWS CLI v2, libpq and MariaDB Connector/C installed on Linux run

```sh
zig build-exe --dep orm -Mroot=examples/integration/aurora.zig -I/usr/include/mariadb src/mysql_bind.c -lpq -lmariadb -lc -Morm=src/root.zig -femit-bin=aurora
sh examples/check-aurora.sh ./aurora
```

AWS Emulator 1.0.1295 supports simple SQL. Its [PostgreSQL wire handler](https://github.com/aws/aws-emulator/blob/a85a21d0147aa60a3149af74c0b8ec2727271ae7/services/common/src/sql_wire_planes/pg_wire.rs) rejects extended messages (0A000). The [MySQL handler](https://github.com/aws/aws-emulator/blob/a85a21d0147aa60a3149af74c0b8ec2727271ae7/services/common/src/sql_wire_planes/mysql_wire.rs) rejects COM_STMT_PREPARE (1047, command 22). Use ORM_SERVER_PREPARED=1 to reproduce this server limitation.

For this SQLite-backed emulator only, use `const plan = orm.AwsEmulator.prepare(db, P)` then `try plan.fetchInto(args, rows, text)`. This explicit client-side mode renders generated single SELECT plans with ordered placeholders, numeric literals and hex-encoded text. It supports i64, u32, bool, finite f64 and text arguments, with nullable values. It uses 32 KiB of SQL scratch. Never pass untrusted SQL. Production drivers never switch modes or replay a query on failure.

The fixture verified two parameter sets per endpoint, including quoted Unicode text, before and after promotion (16 reads across both engines). Real database CI separately exercises server-side binding. Production Aurora IAM, replica consistency and failover timing require live verification.

에뮬레이터가 서버 준비 구문을 지원하지 않아 로컬 전용 클라이언트 바인딩을 제공합니다. 승격 전후 두 엔진에서 총 16회 읽기를 검증했습니다. 실제 AWS IAM 로그인과 장애 전환 시간은 별도 검증이 필요합니다.

## Routing and promotion

Construct `orm.Router(WriterPool, ReaderPool){ .writer = &primary, .reader = &replicas }` with separate DNS endpoints. Use `router.withConnection(.read, ctx, callback)` only for replica-safe work. Use .consistent for read-after-write and .write for mutations. Transactions stay on the writer via `router.transaction(ctx, callback)`. Set .fallback = false to avoid writer load on reader admission failure. Once the callback starts, errors propagate without replay.

ConnectionLost or ReadOnlyServer propagated through the router automatically invalidates both pools without replay. After receiving a promotion notification call `router.failover()`. The next checkout on each slot retires its old connection, clears backoff and reopens against its configured hostname. Active work finishes on its original connection. DNS convergence and promotion detection are external. For libpq conninfo consider target_session_attrs=read-write on the writer. Use restricted reader DB credentials.

The emulator script checks both engines before and after promoting the second instance, verifies its control-plane role and reconnects to both ports. Pool invalidation and non-replay are tested separately with simulated outages.

## Native IAM verification

With the local image and aurora binary above, run from the repository root.

```sh
zig build-exe --dep orm -Mroot=examples/integration/iam.zig -Morm=src/root.zig -femit-bin=iam-probe
ORM_IAM_PROBE=./iam-probe sh examples/check-aurora.sh ./aurora
```

AWS Emulator 1.0.1295 published 127.0.0.1 as the signing host. Using localhost for the token failed even though TLS accepted both names. The fixture provisions a separate PostgreSQL rds_iam role member and MySQL AWSAuthenticationPlugin user. The shell uses AWS CLI only for local setup and control-plane operations, including injecting the initial emulator keys into the probe environment. The driver probe runs with PATH=/nonexistent and both AWS config and shared credentials paths set to /dev/null. The emulator TLS trust anchor and test client identity remain separate from IAM credentials.

At each of eight checks (two engines, writer and reader, before and after promotion), Pure Zig fetched two STS sessions and checked for distinct access key IDs. It then rejected one wrong-region database login and verified two logins and health checks, one using GetSessionToken and one using AssumeRole. Totals were 16 accepted and eight rejected as expected. No live AWS account was used. EC2 and ECS were tested with local metadata fixtures. The long test below covers expiry in the emulator. Live AWS policy enforcement and failover duration require separate validation.

The emulator did not send CertificateRequest in eight TLS connections. With an encrypted RSA PKCS#8 identity configured the driver refused all eight. Positive mutual TLS tests use PostgreSQL, MySQL and MariaDB containers with TLS 1.2 and TLS 1.3.

AWS Emulator에서 승격 전후 두 엔진의 쓰기·읽기 엔드포인트를 검증했습니다. 각 검사에서 서로 다른 임시 키 발급을 확인했습니다. 순수 Zig STS로 정상 로그인 16건과 잘못된 리전 거부 8건을 확인했습니다. 에뮬레이터가 클라이언트 인증서를 요청하지 않아 인증서 필수 연결은 8건 모두 거부됐습니다. 상호 TLS 성공은 별도 DB 컨테이너에서 검증했습니다.

## Live expiry test on AWS Emulator

After building the probes above, run the following in place of the short smoke test. Allow at least 16 minutes. The test provisions two local clusters and runs the expiry checks concurrently after promotion.

```sh
ORM_IAM_EXPIRY=1 ORM_IAM_PROBE=./iam-probe sh examples/check-aurora.sh ./aurora
```

For each writer the probe requests 900-second GetSessionToken and AssumeRole credentials. It checks connection health every 15 seconds until the STS expiry time has passed, closes the connection, and opens a new one with the same configuration. Each new session must have a different key fingerprint, a valid expiry and a working connection. No clock adjustment or token replay is used.

### Measured results

On 2026-12-20 UTC, the local AWS Emulator run used 900-second STS credentials. Each writer completed 60 pre-expiry checks per mode at 15-second intervals, followed by a new login and successful ping after expiry. All 240 checks and four reconnects passed. The table shows UTC expiry times reported by STS. Elapsed time includes waiting for expiry.

| Aurora writer | STS action | Initial expiry | New expiry | Elapsed |
| --- | --- | --- | --- | --- |
| PostgreSQL | GetSessionToken | 06:47:24 | 07:02:28 | 904 s |
| PostgreSQL | AssumeRole | 06:47:24 | 07:02:28 | 904 s |
| MySQL | GetSessionToken | 06:47:34 | 07:02:38 | 904 s |
| MySQL | AssumeRole | 06:47:34 | 07:02:38 | 904 s |

A separate run closed the initial connections immediately and reopened them after expiry using GetSessionToken. PostgreSQL passed after 905 seconds and MySQL after 904 seconds. Neither test requires the server to terminate an established session at expiry. Live AWS permission enforcement and long-term availability remain unverified.

AWS Emulator에서 실제 만료 시각을 넘겨 검증했습니다. Aurora PostgreSQL과 MySQL의 쓰기 엔드포인트에서 각 STS 방식별로 60회씩, 총 240회 상태를 확인했습니다. 네 조합 모두 904초 경과 후 새 임시 키로 재접속했습니다. 904초는 만료 대기를 포함한 전체 시간입니다. 이미 열려 있는 연결은 강제로 갱신하지 않습니다.
