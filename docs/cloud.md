# RDS and Aurora

For PostgreSQL pass libpq conninfo with `sslmode=verify-full sslrootcert=/path/to/bundle.pem`. For MySQL set `Config.tls_ca` to the CA file. Use the database DNS hostname. Test your Connector/C version and auth plugins before deployment.

For IAM use `orm.Pool(orm.Rds.Iam(orm.Postgres), 8).initManaged(io, config, 5000)` or substitute `orm.MySql`. Supply an `orm.Rds.Config` with io, thread-safe allocator, region, host, port, user, database and ca. Each new physical connection invokes AWS CLI v2 generate-db-auth-token via PATH with the process identity. No tokens are cached. Keep config alive. The pool callback receives a wrapper with a `.db` field. Configure AWS credentials and IAM DB access separately. Signing is synchronous and outside the checkout wait timeout.

## Local smoke test

Build the [AWS Emulator Docker image](https://docs.aws.amazon.com/emulator/latest/userguide/getting-started-docker.html) as aws-emulator. With AWS CLI v2, libpq and MariaDB Connector/C installed on Linux run

```sh
zig build-exe --dep orm -Mroot=examples/aurora.zig -I/usr/include/mariadb src/mysql_bind.c -lpq -lmariadb -lc -Morm=src/root.zig -femit-bin=aurora
sh examples/check-aurora.sh ./aurora
```

AWS Emulator 1.0.1295 accepted simple SELECT 1 probes on PostgreSQL and MySQL writer and reader endpoints. Set ORM_PREPARED=1 for the stricter ORM query test. On this version PostgreSQL extended queries failed and MySQL rejected COM_STMT_PREPARE (unknown command 22). Keep real engine CI for parameter binding. This fixture cannot certify production Aurora, IAM login, TLS trust or replica consistency. CLI token generation and rejection with an invalid CA were checked locally.

로컬 에뮬레이터에서 두 엔진의 쓰기 및 읽기 엔드포인트에 단순 조회를 확인했습니다. 준비 구문은 실패했으며 실제 AWS의 IAM 로그인, 인증서 신뢰 및 복제 일관성은 별도 검증이 필요합니다.

## Routing and promotion

Construct `orm.Router(WriterPool, ReaderPool){ .writer = &primary, .reader = &replicas }` with separate DNS endpoints. Use `router.withConnection(.read, ctx, callback)` only for replica-safe work. Use .consistent for read-after-write and .write for mutations. Transactions stay on the writer via `router.transaction(ctx, callback)`. Set .fallback = false to avoid writer load on reader admission failure. Once the callback starts, errors propagate without replay.

ConnectionLost or ReadOnlyServer propagated through the router automatically invalidates both pools without replay. After receiving a promotion notification call `router.failover()`. The next checkout on each slot retires its old connection, clears backoff and reopens against its configured hostname. Active work finishes on its original connection. DNS convergence and promotion detection are external. For libpq conninfo consider target_session_attrs=read-write on the writer. Use restricted reader DB credentials.

The emulator script checks both engines before and after promoting the second instance, verifies its control-plane role and reconnects to both ports. Pool invalidation and non-replay are tested separately with simulated outages.
