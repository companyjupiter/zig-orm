# Changelog

## 3.8.0

Joins and relations can select part of a table. Existing calls keep their SQL.

- `Model.joinWhere` adds filters, sorting, limit and offset to a join. See [joining two models](docs/guide.md#joining-two-models).
- `Relation.loadWhere` and `planWhere` select parents and children in one query. The limit counts parents. See [filter and limit relations](docs/usage.md#filter-and-limit-relations).
- `Model.search` with six filters compiles for models that exceeded the compile-time limit.

조인과 관계 조회에 필터, 정렬, LIMIT을 쓸 수 있습니다. 관계 조회의 LIMIT은 부모 수에 적용됩니다. 기존 호출이 만드는 SQL은 그대로입니다.

## 3.7.0

Pure Zig TLS clients classify server errors, stay connected after them and no longer limit values to 32 KiB. See [errors and session reuse](docs/native.md#errors-and-session-reuse).

- Some failures that returned `ServerError` now return the names used by the C drivers, such as `UniqueViolation`. `db.diagnostic` receives the server code and message.
- A rejected statement in a transaction still prevents its commit. Later calls return `TransactionAborted` instead of `ConnectionLost`, and the connection survives the rollback.
- A rejected COMMIT returns its own error, such as `SerializationFailure`, instead of always `TransactionAborted`.
- Added `fetchAll` and `fetchOne`, plus `RETURNING` on PostgreSQL. `Model.exists` and `Relation.load` accept these clients.

순수 Zig TLS 클라이언트가 서버 오류를 종류별로 반환하고, 오류 뒤에도 연결을 유지합니다. 32KiB 제한을 없애고 `fetchAll`, `fetchOne`, PostgreSQL `RETURNING`을 추가했습니다. 트랜잭션에서 문장이 거절되면 지금처럼 커밋되지 않습니다.

## 3.6.0

Models support `i16`, `i32`, `u8`, `u16`, `u32`, enums, `orm.Decimal(p, s)`, `orm.Json` and custom types with `Sql`, `toSql` and `fromSql`. `orm.Uuid`, `orm.Date`, `orm.Timestamp` and `orm.Blob` now work on every driver. See [field types](docs/usage.md#field-types).

- Existing server tables need no casts. Integer columns up to 64 bits and float columns are read with a range check. Some reads that returned `ColumnType` now succeed.
- `orm.Timestamp` on MySQL and MariaDB requires the new `.utc = true` connection setting. It is off by default.
- `checkColumns` reports columns that would lose data for the model instead of requiring the generated declaration.
- SQLite `db.one()` and prepared `stmt.one()` return the first row of value fields. Pure Zig MySQL and MariaDB TLS sessions reuse the last prepared SELECT.
- New errors are `IntegerOutOfRange`, `InvalidEnum`, `InvalidDecimal`, `DecimalInexact`, `DecimalOverflow`, `InvalidDate`, `InvalidTimestamp` and `UtcSessionRequired`.

모든 드라이버에서 여러 폭의 정수, enum, Decimal, JSON, UUID, 날짜, 시각, Blob과 사용자 정의 타입을 지원합니다. 기존 테이블을 캐스팅 없이 읽습니다. MySQL과 MariaDB에서 `orm.Timestamp`를 쓰려면 `.utc = true`가 필요합니다. `checkColumns`는 값 손실 여부를 기준으로 검사합니다. SQLite에 `db.one()`과 `stmt.one()`을 추가했고, 순수 Zig MySQL·MariaDB TLS 연결은 마지막 SELECT 준비 구문을 재사용합니다.

## 3.5.0

Shared driver contracts, allocation-failure tests, cancellation checks and an external consumer test cover the 3.x APIs. CI compares SQLite load against v3.1.0. See docs/performance.md for the pinned pg.zig and zig-sqlite comparisons. IAM parsing preserves OutOfMemory.

드라이버 공통 규약과 메모리 부족, 작업 취소, 외부 설치 호환성을 검증합니다. CI에서 v3.1.0과 SQLite 부하 결과를 비교합니다. pg.zig 및 zig-sqlite와의 비교 결과를 문서화하고 IAM 파싱 시 메모리 부족 오류를 보존합니다.

## 3.4.0

Single-row fetches allocate exactly one row when present. PostgreSQL reserves the known row count before copying. Added 64-worker load support, deadline comparisons and a compile-size benchmark. See docs/performance.md for mixed P99 results.

단일 조회와 PostgreSQL 대량 조회의 메모리 할당을 개선했습니다. 64스레드 부하, 타임아웃 비용, 컴파일 시간과 크기를 측정했습니다. 일부 조건에서 P99가 증가해 결과를 성능 문서에 함께 공개합니다.

## 3.3.0

Separated the public module, model operations and SQL builders. SQLite and DuckDB use explicit type switches. Owned and caller-buffer results share a field copier. Public imports remain unchanged.

공개 모듈과 모델, SQL 생성 코드를 분리했습니다. SQLite와 DuckDB의 타입 바인딩을 정리하고 결과 복사 로직을 통합했습니다. 기존 import를 유지합니다.

## 3.2.0

Use pool.acquire() with defer lease.release() or explicitly call finish() to report reset failures. Generated plans expose kind. Added scoped driver diagnostics, common error classes and a runnable lease example.

직접 연결 대여와 반환, 세션 초기화 실패 확인, 쿼리 종류 메타데이터, 대여 범위의 오류 진단 및 예제를 추가했습니다.

## 3.1.1

PostgreSQL and DuckDB stop iteration after a decoding error. Pools track failed opens via lastOpenError() and stats().open_failures. TLS clients reserve the stream before scheduling an asynchronous read. Continue to await or cancel each future before leaving its scope.

PostgreSQL과 DuckDB에서 행 변환 실패 후 반복을 종료합니다. 풀의 연결 실패 원인과 건수를 조회할 수 있으며, 비동기 TLS 조회 중 중복 사용을 차단합니다. 작업 범위를 벗어나기 전에 반드시 await 또는 cancel을 호출하세요.

## 3.1.0

### Owned results and native session cleanup

- Use `orm.OwnedResult(Plan.Row)` in function signatures and `result.first()` for an optional first row. Release the result even when it is empty.
- Pure Zig clients close failed exchanges, including health probes. PostgreSQL checks short frame headers before reading fields. Use `PemStorage.scratch_allocator` for temporary scrypt memory.
- Run `zig build example` for standalone SQLite examples and `zig build test` for unit and SQLite integration tests. Scripts that reference the relocated Zig fixtures should use `examples/integration/`.
- Added a [Pure Zig TLS benchmark](docs/performance.md#pure-zig-tls-lookup-benchmark) for PostgreSQL, MySQL and MariaDB. Zig 0.17.1 remains supported.

### 조회 결과 소유권과 네이티브 연결 관리

- 함수 반환 타입에 `orm.OwnedResult(Plan.Row)`를 쓰고 `result.first()`로 첫 행을 가져올 수 있습니다. 결과가 비어 있어도 `deinit()`을 호출하세요.
- 순수 Zig 드라이버는 상태 확인을 포함한 통신 실패 시 연결을 닫습니다. PostgreSQL 응답 길이 검사와 scrypt 임시 메모리용 `PemStorage.scratch_allocator`를 추가했습니다.
- SQLite 사용 예제는 `zig build example`, 단위·SQLite 통합 테스트는 `zig build test`로 실행하세요. 이동한 검증용 Zig 파일을 직접 참조하는 스크립트는 경로를 `examples/integration/`로 변경하세요.
- PostgreSQL, MySQL, MariaDB용 순수 Zig TLS 조회 벤치마크를 추가했습니다. 지원 버전은 Zig 0.17.1입니다.

## 3.0.0

### Default to Pure Zig IAM and track temporary session expiry

Breaking change. Native.Iam and Rds.Config now use the EC2 instance role via IMDSv2 when source is omitted. For CLI profiles explicitly set .source = .aws_cli. ECS and STS remain native opt-ins. A new connection always resolves fresh credentials.

호환성 변경. Native.Iam과 Rds.Config의 기본 인증이 EC2 IMDSv2로 바뀝니다. AWS CLI 프로필을 계속 사용하려면 .source = .aws_cli를 지정하세요. ECS와 STS도 순수 Zig로 지원하며 물리 연결마다 자격 증명을 갱신합니다.

## 2.11.0

### Traditional encrypted PEM and scrypt key support

Load AES-128/256-CBC traditional RSA and EC PEM and scrypt PKCS#8. Implicit AWS CLI authentication is deprecated. Set .source = .aws_cli before upgrading to v3 to retain CLI credentials.

기존 AES 암호화 RSA·EC PEM과 scrypt PKCS#8 키를 지원합니다. v3에서도 CLI 인증을 유지하려면 지금 .source = .aws_cli를 지정하세요.

## 2.10.0

### Pure Zig credential refresh via EC2, ECS and STS

Select EC2 IMDSv2, ECS task credentials or HTTPS STS per physical connection. Native sources require no AWS CLI, credential file or callback. Tests verify SigV4 and Aurora logins with AWS Emulator.

EC2 IMDSv2, ECS 태스크 역할과 STS를 지원합니다. 네이티브 모드는 새 연결마다 AWS CLI, 자격 증명 파일, 콜백 없이 자격 증명을 가져옵니다. AWS Emulator에서 Aurora 인증을 검증했습니다.

## 2.9.0

### Encrypted PKCS#8 client keys

Decrypt RSA and P-256 PKCS#8 keys in Zig with PBES2, PBKDF2-HMAC-SHA256 and AES-128/256-CBC. Check wrong passwords and cleanup.

RSA 및 P-256의 암호화된 PKCS#8 키를 Zig에서 복호화하고 암호 오류와 키 버퍼 정리를 검증합니다.

## 2.8.0

### Callback-free IAM credential refresh

Resolve AWS CLI credentials or reread a rotating JSON file before each physical login. Fail closed on refresh errors. Verified 24 distinct local STS sessions in AWS Emulator.

새 연결마다 AWS CLI 또는 교체되는 JSON 파일에서 자격 증명을 다시 읽습니다. 갱신 실패 시 기존 키를 재사용하지 않습니다. AWS Emulator에서 서로 다른 STS 세션 24개를 확인했습니다.

## 2.7.0

### RSA client authentication and PEM certificate chains

Support RSA-PSS with SHA-256, unencrypted PKCS#1 and PKCS#8 keys and leaf-first PEM chains in the Pure Zig TLS driver.

Pure Zig TLS 드라이버에서 RSA-PSS와 PEM 인증서 체인, 암호화되지 않은 PKCS#1 및 PKCS#8 키를 지원합니다.

## 2.6.0

### Automatic RDS IAM authentication for Pure Zig drivers

Sign each physical login with SigV4 using supplied keys or a refresh callback. Test temporary credentials over TLS and Aurora endpoint promotion in AWS Emulator.

Pure Zig에서 연결마다 SigV4로 IAM 토큰을 생성합니다. 임시 자격 증명과 AWS Emulator의 Aurora 승격 전후 로그인을 검증했습니다.

## 2.5.0

### Mutual TLS and automated Zig TLS change tracking

Native ECDSA P-256 client certificates on TLS 1.2 and 1.3, upstream signature validation updates, and daily TLS Watch monitoring. Three database engines reject missing certificates and mismatched keys.

클라이언트 인증서와 TLS 변경 추적을 추가하고 세 DB에서 올바른 키와 인증서 누락 및 불일치를 검증했습니다.

## 2.4.0

### Native query deadlines and pool recovery

Set query_timeout_ms for reads, writes, transaction commands and pool maintenance. Timed-out sockets are retired. Writes are never replayed. Three engines passed timeout and recovery probes on TLS 1.2 and 1.3.

세 DB의 읽기와 쓰기 시간 초과, 연결 교체와 중복 실행 방지를 검증했습니다.

## 2.3.0

### Native prepared writes, transactions and connection pooling

Native TLS sessions now support bound INSERT, UPDATE and DELETE, transaction callbacks and FIFO managed and elastic pools. Integration checks cover rollback, session isolation, admission timeout and recovery without replay.

세 DB에서 원격 쓰기, 트랜잭션, FIFO 연결 풀을 지원하고 롤백, 세션 격리, 대기 시간 초과와 재연결을 검증했습니다.

## 2.2.0

### Native TCP sessions with verified TLS and password authentication

Persistent Pure Zig PostgreSQL, MySQL and MariaDB reads over TCP. TLS 1.2 and 1.3 integration probes check hostname, trust root and password rejection. Includes an adapted Zig 0.17.1 TLS client under MIT.

원격 TCP, TLS 및 비밀번호 인증을 구현하고 세 DB에서 호스트명, CA, 비밀번호 거부를 검증합니다.

## 2.1.0

### AWS Emulator client-side query plans

Explicit typed SELECT binding for simple-protocol endpoints. The local Aurora promotion fixture passed 16 reads. Server-side preparation remains enabled on real engines.

AWS 에뮬레이터 전용 클라이언트 바인딩을 추가하고 승격 전후 16개 조회를 확인했습니다.

## 2.0.0

### Pure Zig asynchronous local database reads

Native PostgreSQL and MySQL protocol adapters support typed prepared SELECT over local Unix sockets. Tested with PostgreSQL, MySQL and MariaDB. Existing drivers remain available for remote authentication, pooling and writes. See docs/native.md.

순수 Zig 기반 로컬 Unix 소켓 비동기 조회를 지원합니다. 원격 인증, 풀, 쓰기는 기존 드라이버를 유지합니다.

## 1.10.0

### Prometheus query and pool metrics

Export query counts, errors, slow events, cumulative duration and pool state. Use the dedicated slow callback alongside OTLP event traces.

Prometheus 쿼리·풀 지표와 느린 쿼리 전용 콜백을 추가했습니다.

## 1.9.0

### Caller-owned server query buffers

PostgreSQL, MySQL and MariaDB support fetchInto. Connector/C also supports aligned scratch buffers. Integration tests measure Zig allocator use and exercise insufficient capacity.

서버 DB 결과 버퍼 재사용과 Zig 할당량 측정 테스트를 추가했습니다. DB 라이브러리 자체 할당은 제외합니다.

## 1.8.0

### Reader routing and failover invalidation

Explicit consistency routing, writer transactions, pre-admission fallback and pool invalidation. Both local Aurora emulator engines passed promotion and reconnect probes.

읽기·쓰기 풀 라우팅 및 승격 후 연결 갱신을 추가했습니다. 실행한 콜백은 재시도하지 않습니다.

## 1.7.0

### RDS IAM connections and Aurora emulator probes

Per-connection AWS CLI signing and TLS configuration. Local simple SQL passed on four emulator endpoints. Prepared queries failed on this emulator. See docs/cloud.md for limitations.

연결마다 IAM 토큰을 생성합니다. 에뮬레이터의 단순 SQL은 통과했으며 실제 AWS 로그인은 미검증입니다.

## 1.6.0

### Elastic network connection pools

Pool.initElastic adds runtime bounds, lazy growth, idle reaping, lifetime rotation and overdue lease reporting. See docs/usage.md.

네트워크 풀에 실행 시 크기 설정, 유휴 연결 회수, 수명 관리와 장기 점유 감지를 추가했습니다.

## 1.5.0

### Installation diagnostics and paired benchmark reports

Run `python3 tools/doctor.py` in a checkout to check the Zig pin and a real in-memory SQLite insert and read. No report is sent. Use `tools/compare.py` to count faster pairs, ties and the median paired saving in existing ORM logs. Invalid and interrupted samples are rejected.

[Setup and comparisons](https://companyjupiter.github.io/zig-orm/feedback.html) · [Report a problem or request an improvement](https://github.com/companyjupiter/zig-orm/issues/new/choose)

설치 진단과 성능 비교 도구, 한영 제보 양식을 추가했습니다. 기존 설치 및 측정 요구를 반영한 변경입니다. 외부 사용자가 제출한 이슈를 해결했다는 의미는 아닙니다.

## 1.4.0

### Published guides and generated API reference

Browse the [documentation](https://companyjupiter.github.io/zig-orm/), [한국어 안내](https://companyjupiter.github.io/zig-orm/ko.html) and [Zig API reference](https://companyjupiter.github.io/zig-orm/api/). GitHub Pages builds from the latest release after successful publication. The build checks guide anchors and the API source archive.

릴리스 후 한영 문서와 Zig 컴파일러가 생성한 API 레퍼런스를 자동으로 배포합니다. 로컬 미리보기 방법도 개발자 문서에 추가했습니다.

## 1.3.0

### Million-row PostgreSQL restart verification

A disposable PostgreSQL 17.5 database now exercises a live managed pool across a server stop and restart. The probe verified 102 reads, zero callback invocations during downtime, one successful reconnect and all 1,000,000 values after recovery. CI also interrupts 1% of leased sockets in a separate sweep.

[Reproduction guide](https://github.com/companyjupiter/zig-orm/blob/v1.3.0/docs/reliability.md#postgresql-restart-and-disconnects) · PostgreSQL 100만 행의 값과 합계를 확인하고 서버 중단 중 콜백 차단과 재시작 후 연결 복구를 검증했습니다.

## 1.2.0

### Persistent mixed-workload checks

Run `ORM_SECONDS=86400 sh examples/check-mixed.sh` for a day of paced SQLite writes, reads and reopen checks. CI runs a short smoke test. A completed 120-second run verified 97,000 writes and 388,000 reads plus the final reopen. A separate 100,000-cycle resource test found no outstanding result allocations or statements. The 24-hour run was still in progress at publication.

[Runbook](https://github.com/companyjupiter/zig-orm/blob/v1.2.0/docs/reliability.md) · SQLite 혼합 부하와 파일 재열기 검증을 추가했습니다. 24시간 검사는 완료된 단기 결과와 구분했습니다.

## 1.1.0

### Install from a release and build a small API

```sh
zig fetch --save=zig_orm https://github.com/companyjupiter/zig-orm/releases/download/v1.1.0/zig-orm-1.1.0.tar.gz
```

Both READMEs now lead with installation and usage. The [REST example](https://github.com/companyjupiter/zig-orm/tree/v1.1.0/examples/board) uses a Zig SQLite store and a local Python HTTP server. CI checks user and post creation, editing, retrieval, deletion and invalid input. Compiler support is documented for Zig 0.17.1.

저장소를 복제하지 않고 릴리스 파일로 설치할 수 있습니다. 사용자와 게시글을 관리하는 로컬 REST 예제와 자동 검사를 추가했습니다.

## 1.0.7

### PostgreSQL SingleRead callbacks

Use a `*Pool.SingleRead` callback for one bound SELECT with libpq 14+. The pool confirms session cleanup before FIFO handoff. Existing multi-command callbacks retain their behavior.

| PostgreSQL 17.5 workload | Workers | End-to-end p99 (ms) | Reduction | Faster pairs |
|---|---:|---:|---:|---:|
| Primary key | 4 | 0.831 → 0.573 | 31.0% | 12/12 |
| Primary key | 16 | 3.109 → 1.819 | 41.5% | 12/12 |
| Bound echo | 4 | 0.757 → 0.482 | 36.3% | 12/12 |
| Bound echo | 16 | 2.823 → 1.769 | 37.3% | 11/12 |

Local Docker, four connections, 12 alternating pairs per condition. The primary-key test compared both callback types in the same build on one hot key in 10,001 rows. Echo used v1.0.6 as baseline. All 2,304,000 calls finished without errors, rejections or reconnects. [Results and limitations](https://github.com/companyjupiter/zig-orm/blob/v1.0.7/docs/performance.md#single-read-callback-comparison).

Also includes typed filters, keyset pagination, distinct projections, optimistic updates and deletes, savepoints, Redis batch operations and SQL validation fixes.

단일 조회 콜백의 기본 키 조회 P99가 4스레드에서 31.0%, 16스레드에서 41.5% 감소했습니다. 두 조건 모두 12쌍 전부 개선됐습니다. 동일한 키를 반복한 로컬 측정이며 일반 콜백에 자동 적용되지 않습니다.

## 1.0.6

### Faster checkout for managed callbacks

When no one is waiting, `withConnection` can claim an idle slot atomically without taking the queue lock or computing a deadline. Contended calls still use FIFO admission. Session cleanup and the `pool.fetchAll` checkout path are unchanged.

- PostgreSQL 17.5 with four workers and four connections saw checkout p99 fall **33.3%**, from 375 to 250 ns.
- In a separate four-worker test with empty callbacks, pool p99 fell **41.3%**, from 17.250 to 10.125 µs. All 12 pairs improved. This test excludes SQL, network and session reset.

| API | Workers | End-to-end p99 (ms) v1.0.5 → v1.0.6 | Change | Reads/s |
|---|---:|---:|---:|---:|
| `withConnection` | 4 | 0.895 → 0.886 | -1.0% | 7,366 → 7,424 |
| `withConnection` | 16 | 3.359 → 3.179 | -5.3% | 7,284 → 7,490 |
| `pool.fetchAll` | 4 | 0.556 → 0.515 | -7.4% | 12,336 → 12,714 |
| `pool.fetchAll` | 16 | 1.893 → 1.728 | -8.7% | 12,118 → 12,140 |

These are medians of 12 alternating runs per build and condition on local Docker (Apple M5 Pro, Zig 0.17.1 ReleaseSafe). All 2,304,000 reads completed without errors, rejections or reconnects. A separate recovery test restored all 210 deliberately interrupted connections.

End-to-end callback p99 improved in only 5 of 12 pairs at each worker count. The unchanged pipeline also varied. The medians do not establish a consistent end-to-end speedup.

### 연결 풀 성능과 검증 결과

대기자가 없을 때 `withConnection`이 빈 연결을 바로 확보하도록 개선했습니다. FIFO 순서와 세션 격리는 유지합니다. PostgreSQL 4스레드에서 연결 획득 P99는 33.3%, DB 통신을 제외한 풀 단독 P99는 41.3% 줄었습니다.

실제 조회 전체 P99 중앙값은 4스레드에서 1.0%, 16스레드에서 5.3% 낮아졌습니다. 두 조건 모두 12쌍 중 5쌍에서만 개선됐으며 변경하지 않은 `pool.fetchAll`도 편차가 있었습니다.

[Individual runs and methodology](https://github.com/companyjupiter/zig-orm/blob/v1.0.6/docs/performance.md#managed-callback-checkout) · [한국어 성능 결과](https://github.com/companyjupiter/zig-orm/blob/v1.0.6/README.ko.md)

## 1.0.5

### Faster single reads in PostgreSQL pools

The new opt-in `pool.fetchAll` API requires libpq 14 or later. It sends a bound SELECT and `DISCARD ALL` in separate pipeline segments before waiting for responses. FIFO admission and confirmed session cleanup still apply. An incomplete pipeline retires the connection without replaying the query.

| Server | Workers | End-to-end p99 (ms) | Change | Reads/s |
|---|---:|---:|---:|---:|
| PostgreSQL 17.5 | 4 | 0.682 → 0.452 | -33.8% | 8,076 → 13,586 |
| PostgreSQL 17.5 | 16 | 2.702 → 1.844 | -31.8% | 7,944 → 12,932 |

The comparison uses v1.0.4 `withConnection` → v1.0.5 `pool.fetchAll`. Figures are medians of six alternating runs per path with four connections on local Docker (Apple M5 Pro, Zig 0.17.1 ReleaseSafe). All 576,000 calls completed without errors, rejections or reconnects. Percentages use unrounded values.

Existing callbacks still reset separately. In 12 separate four-worker pairs comparing `withConnection` on both builds, p99 rose from 0.657 to 0.661 ms (+0.5%) and throughput rose from 8,604 to 8,770 reads/s. These local results vary by environment.

### PostgreSQL 단일 조회 성능

libpq 14 이상에서 새 `pool.fetchAll`을 사용하면 조회와 세션 초기화 명령을 연이어 전송합니다. FIFO 순서와 세션 격리를 유지하며, v1.0.4의 기존 콜백 대비 P99가 4스레드에서 33.8%, 16스레드에서 31.8% 감소했습니다. 기존 콜백에는 자동 적용되지 않습니다. 콜백끼리 비교한 별도 4스레드 실험에서 P99는 0.5% 증가했습니다.

### Other changes

- SQLite plans reject extra SQL statements with `error.MultipleStatements` before stepping the first statement. Use separate bound plans in a transaction for related writes.
- The Redis prototype applies write conditions and expiration atomically with `setWith`.
- The load harness can measure pool recovery and tail latency during socket disconnects.

[Usage](https://github.com/companyjupiter/zig-orm/blob/v1.0.5/docs/usage.md#postgresql-pool-reads) · [Individual runs and methodology](https://github.com/companyjupiter/zig-orm/blob/v1.0.5/docs/performance.md#postgresql-single-read-pipeline) · [한국어 성능 결과](https://github.com/companyjupiter/zig-orm/blob/v1.0.5/README.ko.md)

## 1.0.4

### PostgreSQL and MariaDB pool latency

PostgreSQL now uses the simple query protocol for fixed control commands and health probes, retaining rollback and `DISCARD ALL`. MariaDB 11.4 checks database, character sets and collation after reset and skips redundant restoration when they match. Simple parameterized MariaDB reads can send prepare and execute together. FIFO admission and session isolation remain in place.

| Database | Workers | p99 (ms) v1.0.3 → v1.0.4 | Change | Reads/s v1.0.3 → v1.0.4 |
|---|---:|---:|---:|---:|
| PostgreSQL 17.5 | 4 | 0.829 → 0.725 | -12.5% | 8,270 → 8,553 |
| PostgreSQL 17.5 | 16 | 2.255 → 2.195 | -2.7% | 9,736 → 9,939 |
| MariaDB 11.4.5 | 4 | 1.933 → 1.323 | -31.6% | 3,065 → 4,719 |
| MariaDB 11.4.5 | 16 | 7.199 → 4.984 | -30.8% | 3,174 → 4,792 |

These are medians of four PostgreSQL runs and six MariaDB runs per build and worker count on local Docker with four pooled connections (Apple M5 Pro, Zig 0.17.1 ReleaseSafe). End-to-end latency includes checkout, a bound read and session cleanup. Percentages use unrounded values. Both builds together completed 960,000 timed reads with zero errors, rejections or reconnects. Results vary across runs, particularly for PostgreSQL at 16 workers.

### 연결 풀 성능 개선

v1.0.3 대비 전체 P99가 4스레드와 16스레드에서 각각 PostgreSQL은 12.5%와 2.7%, MariaDB는 31.6%와 30.8% 감소했습니다. FIFO 순서와 세션 격리를 유지했습니다. 로컬 Docker에서 측정한 중앙값이며 운영 환경에 따라 달라질 수 있습니다.

[Individual runs and methodology](https://github.com/companyjupiter/zig-orm/blob/v1.0.4/docs/performance.md#postgresql-and-mariadb-pool-latency) · [한국어 성능 결과](https://github.com/companyjupiter/zig-orm/blob/v1.0.4/README.ko.md)

## 1.0.3

### Lower MySQL pool latency

Managed pools can reuse a successful reset acknowledgement once within 1 ms, even without a queued waiter. FIFO admission and session cleanup remain in place. On MySQL 8.0.11 through 8.x with a configured database, the driver checks the database, character sets and collation together after reset. Matching settings save a round trip. Mismatches require the original restoration commands after the check.

| Workers | v1.0.2 p99 | 191b1a9 p99 | v1.0.3 p99 | Reduction vs v1.0.2 | v1.0.2 reads/s | v1.0.3 reads/s |
|---:|---:|---:|---:|---:|---:|---:|
| 4 | 3.059 ms | 2.658 ms | 1.692 ms | 44.7% | 2,482 | 3,678 |
| 16 | 9.596 ms | 9.327 ms | 7.951 ms | 17.1% | 2,929 | 3,552 |

Compared with the intermediate build `191b1a9`, p99 fell 36.3% at four workers and 14.8% at sixteen. At sixteen workers the updated driver beat that build in four of six rounds. The earlier slowdown against v1.0.2 did not reproduce consistently.

Medians of six runs per build and worker count, with four pooled connections to MySQL 8.4.5 on local Docker (tmpfs), Apple M5 Pro, Zig 0.17.1 ReleaseSafe. Each round used 16,000 or 32,000 parameterized reads respectively. Percentages use unrounded values. These local measurements include checkout and session return.

The comparison completed 864,000 calls without errors or pool rejections. A separate run completed 210,000 reads without errors and 100,000 result-allocation checks. Regression tests cover FIFO order, session isolation and reset acknowledgement expiry.

[Individual runs and methodology](https://github.com/companyjupiter/zig-orm/blob/v1.0.3/docs/performance.md#mysql-session-reset) · [한국어 성능 결과](https://github.com/companyjupiter/zig-orm/blob/v1.0.3/README.ko.md)

## 1.0.2

### Lower p99 latency under FIFO pool contention

PostgreSQL, MySQL and MariaDB pools now use a successful session reset response as a one-time health check when a queued borrower receives the connection in under 1 ms. The driver still checks local state. Idle connections and slower handoffs still get a server probe. FIFO order and session cleanup are unchanged.

| Engine | v1.0.1 p99 (ms) | v1.0.2 p99 (ms) | Reduction | v1.0.1 reads/s | v1.0.2 reads/s |
|:---|---:|---:|---:|---:|---:|
| PostgreSQL 17.5 | 9.19 | 4.20 | 54.3% | 4,566 | 6,926 |
| MySQL 8.4.5 | 20.84 | 10.69 | 48.7% | 2,082 | 2,922 |
| MariaDB 11.4.5 | 18.78 | 10.11 | 46.2% | 2,259 | 2,776 |

These are medians of three runs per version with 16 workers sharing four connections. Each run made 32,000 parameterized reads on local Docker using Zig 0.17.1 ReleaseSafe on Apple M5 Pro. Latency includes queueing through connection return. Reductions use unrounded measurements.

**At four workers, median p99 increased by 0.11–0.18 ms** across the three engines. The optimization applies only when a borrower is waiting. Results depend on workload and scheduling.

A separate verification run completed 630,000 reads across the three engines without errors and 300,000 result-allocation checks. The benchmark now reports checkout, read and return times separately.

[Raw results and methodology](https://github.com/companyjupiter/zig-orm/blob/v1.0.2/docs/performance.md#fifo-handoff-latency) · [한국어 성능 결과](https://github.com/companyjupiter/zig-orm/blob/v1.0.2/README.ko.md)

## 1.0.1

Managed connection pools now reserve each returned slot for the oldest queued caller. Previously, a returning worker could reclaim the slot before a waiting caller woke up. A regression test checks that a repeat borrower waits behind three queued workers.

### MariaDB 11.4.5 under contention

| Admission deadline | Metric | Before | FIFO handoff |
|---|---|---:|---:|
| 100 ms | Rejected calls out of 16,000 | 391 (2.44%) | 0 |
| 100 ms | p99 call latency | 100.22 ms | 11.04 ms |
| 10 s | Maximum call latency | 7.50 s | 42.17 ms |
| 10 s | p99 call latency | 3.24 ms | 10.34 ms |
| 10 s | Reads/s | 2,893 | 3,040 |

At the 10-second deadline, the longest observed call was about 99.4% shorter, while p99 increased. The earlier unclassified failure at this deadline lacked an error code. The 100 ms test reproduced admission timeouts, but the original failure remains unconfirmed.

These are single local runs with 16 workers sharing four connections, using one bound parameter over loopback TCP. The 10-second comparison uses 160,000 calls per run. Call latency includes pool wait, result validation and session reset. Results depend on scheduling and workload.

Across 1, 4 and 16 workers, the updated pool completed 2,100,000 SQLite reads and 210,000 reads each on PostgreSQL, MySQL and MariaDB without errors at the 10-second deadline. Each server also passed 100,000 separate result-allocation checks.

[Measurements and reproduction commands](https://github.com/companyjupiter/zig-orm/blob/v1.0.1/docs/performance.md#pool-contention-regression) · [Full results](https://github.com/companyjupiter/zig-orm/blob/v1.0.1/README.md) · [한국어 결과](https://github.com/companyjupiter/zig-orm/blob/v1.0.1/README.ko.md)

## 1.0.0

First versioned API baseline for Zig 0.17.1. The [compatibility policy](docs/compatibility.md) identifies stable and experimental surfaces. This entry describes the source tree. Published binaries and tags are tracked separately in GitHub Releases.

- Typed SQL plans, joins, eager loading, grouping and tracked writes.
- SQLite, PostgreSQL and Connector/C drivers with owned reads and reusable statements. Experimental DuckDB and CockroachDB paths.
- Pool admission timeouts, session cleanup, limited retry and reconnect, query observers and OTLP serialization.
- Schema inspection, model generation, seeding and migration tools.
- Local API reference, HTTP demo, workload harness and native platform tests.

### Upgrade from development snapshots

SQLite connections require double-quoted string configuration support. Correct invalid quoted literals before upgrading. Drivers now classify common database failures. Audit error switches and opt into pool and cache behavior explicitly. See [migration instructions](docs/compatibility.md).
