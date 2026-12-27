# zig-orm

[v3.7.0 릴리스](https://github.com/companyjupiter/zig-orm/releases/tag/v3.7.0) · [변경 기록](CHANGELOG.md) · [기여 방법](CONTRIBUTING.md) · [보안 제보](SECURITY.md) · [공식 문서](https://companyjupiter.github.io/zig-orm/ko.html) · [API](https://companyjupiter.github.io/zig-orm/api/)

**3.7** — [순수 Zig 드라이버](docs/native.md#errors-and-session-reuse)가 `UniqueViolation`처럼 서버 오류를 구분하고, 오류 뒤에도 연결을 유지합니다. 32KiB가 넘는 값과 `fetchAll`, `fetchOne`, PostgreSQL `RETURNING`도 지원합니다.

**3.6** — 모든 드라이버에서 여러 폭의 정수, enum, Decimal, JSON, UUID, 날짜, 사용자 정의 타입을 [모델 필드](docs/usage.md#field-types)로 쓸 수 있습니다. 기존 서버 테이블은 대부분 캐스팅 없이 읽습니다.

**3.5** — [pg.zig 및 zig-sqlite와 단일 값 조회 비교](docs/performance.md#35-peer-comparison)를 공개했습니다. CI는 4·16·64스레드에서 v3.1.0과 성능을 비교합니다. [설계 문서](docs/design.md)에서 연결 반환 시점과 조회 결과 수명을 확인하세요.

**3.2** — [연결 대여 예제](examples/lease.zig)에서 `pool.acquire()`와 `defer lease.release()` 사용법을 확인하세요. 초기화 오류를 직접 처리하려면 반환 시 `try lease.finish()`를 사용하세요. 생성된 쿼리 종류는 컴파일 시점에 `Find.kind`로 확인할 수 있습니다.

**3.1의 주요 변경 사항** — 조회 함수의 반환 타입을 `orm.OwnedResult(Find.Row)`로 지정하고 `first()`로 빈 결과를 처리할 수 있습니다. 행에 포함된 슬라이스는 `result.deinit()` 전까지 유효합니다. [순수 Zig 드라이버](docs/native.md)는 상태 확인에 실패한 연결을 닫습니다. 새 [TLS 조회 벤치마크](docs/performance.md#pure-zig-tls-lookup-benchmark)로 풀 대기 시간을 제외한 조회 지연을 측정할 수 있습니다.

**3.0 IAM 변경 안내** — 기본 인증 주체가 EC2 인스턴스 역할(IMDSv2)로 바뀌었습니다. AWS CLI 프로필을 유지하려면 `.source = .aws_cli`를 지정하세요. [인증 방식 선택](docs/compatibility.md#upgrade-from-2x)

[AWS Emulator 만료 테스트](docs/cloud.md#measured-results) — Aurora PostgreSQL과 MySQL에서 상태 확인 240건 및 15분짜리 STS 자격 증명 만료 후 재연결 4건이 모두 통과했습니다. 새 물리 연결을 열 때 자격 증명을 다시 받습니다.

[결과 소유권과 DB 운영](docs/usage.md) · [성능 측정](docs/performance.md) · [마이그레이션](docs/migrations.md) · [개발 도구](docs/developer.md) · [관측과 부하 검사](docs/observability.md) · [장시간 부하 검사](docs/reliability.md)

[English](README.md) · [쿼리와 드라이버 사용법](docs/guide.ko.md) · [오류 처리](docs/errors.md) · [설계](docs/design.md) · [로드맵](docs/roadmap.md)

Zig 구조체로 SQL을 생성하고 쿼리 인자와 조회 결과의 타입을 컴파일 시점에 결정합니다. 실제 값은 실행할 때 바인딩합니다. [3.x 호환성과 업그레이드 정책](docs/compatibility.md)을 확인하세요.

[순수 Zig 드라이버](docs/native.md)는 원격 TCP, TLS 인증서 검증, 비밀번호 인증, [순수 Zig RDS IAM 인증과 EC2·ECS·STS 자격 증명 자동 갱신](docs/native.md#automatic-iam-login), 쿼리 타임아웃, 비동기 조회와 [쓰기·트랜잭션·연결 풀](docs/native.md#writes-transactions-and-pooling)을 지원합니다. 기존 로컬 Unix 소켓 조회도 사용할 수 있습니다. [RSA·ECDSA 인증서, 기존 암호화 PEM 및 scrypt PKCS#8 키 및 TLS 변경 추적](docs/native.md#client-certificates) · [라우팅](docs/cloud.md#routing-and-promotion) · [버퍼](docs/usage.md#server-result-buffers) · [지표](docs/usage.md#prometheus-and-slow-traces)

## 첫 쿼리 실행하기

[Zig 0.17.1](https://ziglang.org/download/)과 SQLite 3.35.0 이상이 필요합니다. SQLite가 큰따옴표 문자열 해석을 끄는 설정을 지원해야 합니다. 기본 빌드는 SQLite와 libc를 링크합니다. SQLite를 제외하려면 `-Dsqlite=false`를 사용하세요. Ubuntu에서는 `sudo apt install libsqlite3-dev`를, macOS에서는 `xcode-select --install`을 실행하세요.

다음 명령으로 [독립 예제](examples/quickstart)를 실행할 수 있습니다. 별도 DB 서버는 필요 없습니다.

```sh
git clone https://github.com/companyjupiter/zig-orm.git
cd zig-orm/examples/quickstart
zig build run
```

메모리에 테이블을 만들고 사용자 한 명을 저장한 뒤 이름을 조회해 `Hello, Ada!`를 출력합니다. 프로그램이 종료되면 데이터도 사라집니다.

설치가 잘 되지 않으면 저장소 루트에서 `python3 tools/doctor.py`를 실행하세요. [설치 진단 및 제보](docs/feedback.md) · [성능 결과 비교](docs/feedback.md#compare-paired-latency-samples)

## 내 프로젝트에 추가하기

프로젝트 루트에서 아래 명령을 실행하고 변경된 `build.zig.zon`을 커밋하세요.

```sh
zig fetch --save=zig_orm https://github.com/companyjupiter/zig-orm/releases/download/v3.7.0/zig-orm-3.7.0.tar.gz
```

앱의 [build.zig](examples/quickstart/build.zig)에서 `target`, `optimize`를 설정하고 실행 파일 `exe`를 만든 뒤 모듈을 연결하세요.

```zig
const dep = b.dependency("zig_orm", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("orm", dep.module("orm"));
```

이제 `const orm = @import("orm");`으로 불러올 수 있습니다. [전체 main.zig](examples/quickstart/src/main.zig)에서 DB 연결부터 테이블 생성, 저장, 조회, 종료까지 확인하세요.

## 실전 예제

[결과 수명에 따라 조회 방식을 선택하세요](docs/usage.md). 커서의 문자열은 다음 행을 읽거나 커서를 닫기 전까지만 유효합니다. 직접 준비한 버퍼에는 `fetchInto`를 쓰고, 할당을 지원하는 어댑터에서는 `fetchOne` 또는 `fetchAll`로 결과를 보관할 수 있습니다. v3.1의 `result.first()`는 빈 결과에서 null을 반환합니다.

`zig build example`로 [CRUD](examples/users.zig), [필터](examples/filters.zig), [트랜잭션](examples/transfer.zig), [호출자 소유 버퍼](examples/batch.zig) 예제를 실행합니다. `zig build test`는 단위 테스트와 [SQLite 통합 테스트](examples/integration/users.zig)를 실행합니다. [서버 DB 검증과 벤치마크](examples/integration/)는 별도로 실행합니다.

[사용자와 게시글 REST API](examples/board/README.md)에서 SQLite 등록, 수정, 조회, 삭제를 실습하세요.

## 데이터를 다루기 전에

SQLite의 `run`과 `prepareWrite`는 삽입 직후에도 테이블이나 인덱스를 생성하면 변경 행 수로 0을 반환합니다. 트리거가 별도로 쓴 행은 집계에서 제외합니다. [SQLite 통합 테스트](examples/integration/users.zig)에서 두 반환값을 확인할 수 있습니다.

SQLite, PostgreSQL, DuckDB, MySQL, MariaDB에서 사용자 정의 SQL 문장에 NUL 바이트가 포함되면 `error.InvalidSql`을 반환합니다. MySQL과 MariaDB에서는 exec에 전달한 SQL 주석 안의 NUL도 거부합니다. Connector/C로 바인딩한 바이너리 값에는 0 바이트를 사용할 수 있습니다. [회귀 예제](examples/integration/plan_text.zig)는 DELETE의 WHERE 조건이 잘려 전체 행이 삭제되는 문제를 검증합니다. 이 검사는 SQL 문장에 적용되며 데이터는 매개변수로 전달하세요.

SQLite 사용자 정의 쿼리에는 문장 하나만 넣으세요. 이전에는 첫 문장만 실행하고 뒤의 명령을 무시할 수 있었습니다. 이제 추가 명령이 있으면 첫 문장을 실행하기 전에 `error.MultipleStatements`를 반환합니다. 관련 쓰기 작업은 트랜잭션 안에서 각각 바인딩하고, `db.exec`는 신뢰할 수 있는 스크립트에만 사용하세요. [SQLite 통합 테스트](examples/integration/users.zig)에서 확인할 수 있습니다.

- 모델은 정수, `f64`, `bool`, `[]const u8`, enum, `orm.Uuid`, `orm.Date`, `orm.Timestamp`, `orm.Decimal(p, s)`, `orm.Json`, `orm.Blob`, 사용자 정의 타입과 각 타입의 옵셔널을 지원합니다. 컬럼 대응과 한계는 [필드 타입](docs/usage.md#field-types)을 확인하세요. 서버 DB에서 `i64`, `f64`, `bool`, 문자열 외의 타입은 3.6부터 쓸 수 있습니다. 삽입은 필드 선언 순서대로, 수정은 새 값 다음에 조건 값을 전달합니다. 조건에 맞는 모든 행이 수정·삭제될 수 있습니다.
- 외부 입력은 파라미터로 바인딩하세요. `exec`에는 신뢰할 수 있는 SQL만 전달하세요. 조회한 문자열을 보관하려면 다음 행으로 넘어가거나 커서를 닫기 전에 복사하세요.
- 모델과 실제 DB가 일치하는지 확인하려면 `db.checkColumns(Users)`를 실행하세요. 컬럼 이름, 선언 타입, NULL 허용 여부를 검사합니다. 키와 인덱스, 고유성은 별도로 확인하세요.
- SQLite에서 문자열 리터럴은 작은따옴표로 감싸세요. [오류 처리와 호환성 변경](docs/errors.md)을 확인하세요.

`try Users.exists(db, .sqlite, .{ .filters = &.{.{ .field = .id }} }, .{id})`로 일치하는 행이 있는지 확인합니다. [공통 예제](examples/integration/joins.zig)는 NULL 조건과 ID를 조합합니다. count처럼 정렬과 페이지 제한은 무시하며 상수 하나만 LIMIT 1로 조회한 뒤 커서를 닫습니다. 이후 별도 쓰기 작업의 일관성은 제약 조건이나 트랜잭션으로 보장하세요.

[checkedSelect 예제](examples/integration/joins.zig)에서 `IN (?, ?)`, `BETWEEN ? AND ?`, `LIKE ?`를 조합할 수 있습니다. 제외 조건은 `NOT IN`, `NOT BETWEEN`, `NOT LIKE` 또는 필터의 `.negate = true`로 지정합니다. NULL인 행도 포함하려면 `OR bio IS NULL`처럼 명시하세요. 물음표마다 왼쪽부터 값을 하나씩 전달하세요. 예를 들어 `id IN (?, ?) AND name LIKE ?`에는 `.{ 1, 2, "A%" }`을 전달합니다.

[커서 페이지 조회](examples/integration/joins.zig)는 find에 정렬과 개수 제한을 설정하고 두 번째 페이지부터 `.bind_after = true`를 지정합니다. 필터 값, 이전 페이지의 마지막 정렬값, 보조 정렬값이 있다면 그 값, 실행 시 지정하는 개수 제한 순으로 전달하세요. NULL을 허용하지 않고 조합이 고유한 정렬 키를 선택하세요. offset과 함께 사용할 수 없습니다.

[낙관적 잠금 예제](examples/integration/versioned.zig)의 `Docs.updateVersioned(d, &.{.title}, &.{.id}, .revision)`에 새 제목, ID, 예상 버전을 순서대로 전달하세요. 일치하면 같은 SQL 문장에서 i64 버전을 1 증가시킵니다. 고유 키를 사용하고 모든 쓰기 경로에서 동일한 버전 규칙을 따르세요. 변경 행이 0개이면 행이 없거나 버전이 다르거나 i64 최댓값에 도달한 경우입니다.

삭제 시에도 버전을 확인하려면 `Docs.deleteVersioned(d, &.{.id}, .revision)`에 `.{ id, expected_revision }`을 전달하세요. [예제](examples/integration/versioned.zig)는 이전 버전의 삭제 요청을 거부하고 현재 버전만 삭제합니다. 변경 행이 0개이면 키 또는 버전이 일치하지 않은 경우입니다. 다른 레코드에 같은 키와 버전 조합을 재사용하지 마세요.

SQLite, PostgreSQL, MySQL, MariaDB 트랜잭션 안에서 `try tx.savepoint("optional_step", context, callback)`으로 일부 작업만 롤백할 수 있습니다. [예제](examples/integration/savepoints.zig)는 실패한 작업만 취소하고 나머지를 커밋합니다. 외부 트랜잭션이 롤백되면 성공한 작업도 취소됩니다. 서로 다른 이름을 사용하고 암묵적 커밋을 피하며 정리 오류는 상위로 전달하세요.

[런타임 검색](docs/developer.md#runtime-filters)에서 페이지 크기, 오프셋, 커서 값을 실행 시 전달할 수 있습니다. 옵셔널 필터 값을 먼저 모두 넣고 설정에 따라 커서 값, 페이지 크기, 오프셋을 차례로 전달하세요. null은 해당 필터만 생략합니다.

`Books.findDistinct(d, &.{.author_id}, options)` 또는 [SELECT DISTINCT](examples/integration/joins.zig)로 페이지를 나누기 전에 선택한 컬럼 조합의 중복을 제거합니다. 정렬에는 조회하는 컬럼만 사용하세요. `Books.countDistinct(d, &.{.author_id}, options)`는 페이지 제한을 무시하고 NULL도 한 행으로 포함해 고유한 결과 수를 셉니다.

## 지원 범위와 테스트

| DB | 연결 방식 | CI 검사 |
| --- | --- | --- |
| SQLite | 기본 시스템 라이브러리 | 메모리 DB, 예제, 외부 패키지 설치 |
| PostgreSQL | libpq | 17.5 |
| MySQL / MariaDB | MariaDB Connector/C | 8.4.5 / 11.4.5 SQL 생성 및 직접 실행 |
| DuckDB | 실험적 공유 라이브러리 | 1.4.3 메모리 DB |
| CockroachDB | 실험적 PostgreSQL 호환 모드 | 단일 노드 수동 예제 |

PostgreSQL, MySQL, MariaDB, DuckDB는 조회 결과 전체를 메모리에 보관합니다. [DB별 설정과 예제](docs/guide.ko.md)에서 트랜잭션, 조인, 마이그레이션 범위를 확인하세요.

저장소 루트에서 다음 명령으로 기본 기능을 검사하세요. DB별 통합 검사는 [CI 설정](.github/workflows/ci.yml)을 참고하세요.

```sh
zig fmt --check build.zig build.zig.zon src examples
zig build test
sh check-types.sh
zig build example
```

<details>
<summary>기본 키 조회 24쌍 모두 개선됐습니다. 전체 측정 이력과 제한 사항을 펼쳐 보세요.</summary>

## v3.5.0 이후의 반복 조회 성능

순수 Zig MySQL·MariaDB TLS 드라이버는 연결마다 마지막 SELECT 준비 구문 하나를
유지합니다. 같은 SQL을 반복하면 준비 단계의 네트워크 왕복을 한 번 줄입니다.
매번 매개변수를 새로 바인딩하고 서버에서 결과를 읽습니다. 다른 SELECT로
교체하거나 풀에서 세션을 초기화하면 기존 구문을 폐기합니다. 아래 결과는 풀 대기와 세션 초기화 시간을 제외했습니다.

| 로컬 Docker, TLS 검증 사용 | v3.5.0 P99 | 93b60fa P99 | 감소율 | 개선된 쌍 |
| --- | ---: | ---: | ---: | ---: |
| MySQL 8.4.5 | 313.25 µs | 140.00 µs | 55.3% | 10/10 |
| MariaDB 11.4.5 | 559.42 µs | 178.19 µs | 68.1% | 9/10 |

SQLite에서 숫자 등 값으로 복사할 수 있는 필드를 반복 조회할 때는 준비 구문을
한 번 만들고 `try stmt.one(.{42})`를 호출하세요. 단발 조회는 `try db.one(Find, .{42})`를
사용할 수 있습니다. 두 함수는 첫 행만 `?Find.Row`로 반환합니다. 문자열과 Blob에는
커서나 `fetchOne`을 사용하세요. 이 API는 v3.6.0부터 쓸 수 있습니다.

| SQLite 정수 조회 | zig-orm | zig-sqlite |
| --- | ---: | ---: |
| 매번 새로 준비 | 351.46 ns | 350.21 ns |
| 준비 구문 재사용 | 56.88 ns | 62.50 ns |

준비 구문을 재사용하면 zig-orm이 9.0% 빨랐고, 단발 조회는 0.4% 느렸습니다.
SQLite는 묶음별 호출당 시간의 중앙값이고, TLS는 10쌍을 측정한 실행별 P99의 중앙값입니다.
[측정 방법과 편차](docs/performance.md#repeated-reads-after-v350)

## SQLite 혼합 부하 검사 — 24시간 이전에 중단

**미완료**입니다. 마지막 기록까지 절전을 제외한 경과 시간은 2시간 44분 2.285초(9,842,285ms, 목표의 11.39%)였고, 쓰기 7,442,000건과 검증 읽기 29,768,000건을 기록했습니다. 프로세스는 `final reopen verified`를 남기기 전에 중단됐습니다. 정확한 총 실행 시간과 중단 원인은 알 수 없습니다.

[검사 프로그램](examples/integration/mixed.zig)은 v1.0.7 라이브러리로 단일 행을 갱신하고, 쓰기마다 리비전을 네 번 확인했습니다. 트랜잭션당 10건을 쓴 뒤 10ms씩 대기했습니다. 기록 163개의 연속 구간 162개는 모두 60.014~61.386초였습니다. 초당 쓰기 수의 중앙값은 첫 60개 구간 774.8건에서 마지막 60개 구간 721.3건으로 6.9% 감소했습니다. 의도적인 대기가 포함돼 최대 처리량을 나타내지 않습니다.

읽기 전용으로 실행한 `PRAGMA integrity_check` 결과는 `ok`였습니다. DB에 저장된 리비전은 7,448,430으로 마지막 기록보다 6,430 높았습니다. 기록 사이에 쓰기가 진행되면 이런 차이가 날 수 있지만, 완료 기록이 없어 최종 리비전 일치를 확인하지 못했습니다. 이 검사로 메모리 누수 여부나 장애 복구 성능을 판단할 수 없습니다. [재현 방법](docs/reliability.md#sqlite-mixed-workload)

## PostgreSQL 단일 조회 콜백 (v1.0.7)

`withConnection` 콜백의 첫 인자를 [`*Pool.SingleRead`](docs/usage.md#single-read-callbacks)로 선언하면 SELECT 한 건과 세션 초기화를 연이어 전송합니다. libpq 14 이상에서 사용할 수 있습니다. FIFO 인계와 초기화 확인은 유지합니다. 여러 명령을 실행하는 기존 `orm.Postgres` 콜백에는 자동 적용되지 않습니다.

| 조회 | 스레드 | 전체 P99 (ms) 일반 → SingleRead | 감소율 | 개선 횟수 | 회차별 감소량 중앙값 (ms) | 초당 조회 수 |
|---|---:|---:|---:|---:|---:|---:|
| 매개변수 반환 | 4 | 0.757 → 0.482 | 36.3% | 12/12 | 0.284 | 7,875 → 12,900 |
| 매개변수 반환 | 16 | 2.823 → 1.769 | 37.3% | 11/12 | 1.115 | 7,574 → 12,711 |
| 기본 키 | 4 | 0.831 → 0.573 | 31.0% | 12/12 | 0.254 | 7,330 → 11,776 |
| 기본 키 | 16 | 3.109 → 1.819 | 41.5% | 12/12 | 1.212 | 7,164 → 11,677 |

PostgreSQL 17.5에서 연결 4개를 공유해 12회씩 교차 측정한 중앙값입니다. 매개변수 반환은 v1.0.6 일반 콜백과 비교했고, 기본 키 조회는 같은 빌드에서 10,001행 중 동일한 한 행을 반복 조회했습니다. 총 2,304,000건에서 오류·진입 거절·재연결은 없었습니다. [회차별 결과와 재현 방법](docs/performance.md#single-read-callback-comparison)

## PostgreSQL 연결 획득 성능 (v1.0.6)

관리형 풀의 `withConnection`은 대기자가 없으면 빈 연결을 먼저 확보합니다. FIFO 인계와 세션 초기화는 유지합니다. 4스레드에서 연결 획득 P99는 **375ns에서 250ns로 33.3% 감소**했습니다.

| API | 스레드 | 전체 P99 (ms) v1.0.5 → v1.0.6 | 변화율 | 초당 조회 수 |
|---|---:|---:|---:|---:|
| `withConnection` | 4 | 0.895 → 0.886 | -1.0% | 7,366 → 7,424 |
| `withConnection` | 16 | 3.359 → 3.179 | -5.3% | 7,284 → 7,490 |
| `pool.fetchAll` | 4 | 0.556 → 0.515 | -7.4% | 12,336 → 12,714 |
| `pool.fetchAll` | 16 | 1.893 → 1.728 | -8.7% | 12,118 → 12,140 |

연결 4개를 공유하는 로컬 Docker 환경에서 빌드별 12회 중앙값입니다. 두 빌드 합계 2,304,000건에서 오류·진입 거절·재연결은 없었습니다. 콜백의 전체 P99는 두 조건 각각 12쌍 중 5쌍에서만 낮아졌습니다. 이전 0.5% 증가의 원인을 단정하기 어렵고, 변경하지 않은 `pool.fetchAll`에서도 편차가 있었습니다. [실행별 결과와 풀 단독 측정](docs/performance.md#managed-callback-checkout)

## PostgreSQL 단일 조회 성능 (v1.0.5)

연결 4개를 공유하는 풀에서 매개변수가 있는 SELECT 한 건을 실행했습니다. 새 [`pool.fetchAll`](docs/usage.md#postgresql-pool-reads)은 조회 응답을 기다리지 않고 `DISCARD ALL`을 전송합니다. FIFO 순서와 세션 초기화 확인을 유지합니다. libpq 14 이상이 필요하며 기존 `withConnection`에는 자동 적용되지 않습니다.

| DB | 스레드 | 전체 P99 (ms) v1.0.4 → 새 API | 변화율 | 초당 조회 수 |
|---|---:|---:|---:|---:|
| PostgreSQL 17.5 | 4 | 0.682 → 0.452 | -33.8% | 8,076 → 13,586 |
| PostgreSQL 17.5 | 16 | 2.702 → 1.844 | -31.8% | 7,944 → 12,932 |

로컬 Docker에서 v1.0.4의 `withConnection`과 새 API를 각각 6회 교차 측정한 중앙값입니다. 총 576,000건에서 오류, 진입 거절, 재연결은 없었습니다. [개별 기록과 기존 API 대조 실험](docs/performance.md#postgresql-single-read-pipeline) 기존 콜백끼리 4스레드에서 별도 12회 비교한 결과 P99는 0.657 → 0.661ms(+0.5%), 초당 조회 수는 8,604 → 8,770건이었습니다.

## PostgreSQL과 MariaDB 연결 풀 성능 (v1.0.4)

연결 4개를 공유하며 매개변수 조회 한 건을 처리한 시간입니다. P99에는 FIFO 대기, 조회, 세션 초기화가 포함됩니다. 각 조건에서 v1.0.3과 v1.0.4를 교차 실행한 중앙값입니다. 빌드별로 PostgreSQL은 4회, MariaDB는 6회 측정했습니다.

| DB | 스레드 | P99 (ms) v1.0.3 → v1.0.4 | 변화율 | 초당 조회 수 v1.0.3 → v1.0.4 |
|---|---:|---:|---:|---:|
| PostgreSQL 17.5 | 4 | 0.829 → 0.725 | -12.5% | 8,270 → 8,553 |
| PostgreSQL 17.5 | 16 | 2.255 → 2.195 | -2.7% | 9,736 → 9,939 |
| MariaDB 11.4.5 | 4 | 1.933 → 1.323 | -31.6% | 3,065 → 4,719 |
| MariaDB 11.4.5 | 16 | 7.199 → 4.984 | -30.8% | 3,174 → 4,792 |

PostgreSQL은 고정 명령에 단순 쿼리 프로토콜을 사용하며 반환 시 `DISCARD ALL`을 실행합니다. MariaDB 11.4는 단순 조회의 준비와 실행을 묶고 세션 초기화 후 DB, 문자셋, 정렬 규칙이 일치하면 왕복 한 번을 줄입니다. 로컬 Docker에서 두 빌드 합계 960,000건 중 오류, 진입 거절, 재연결은 모두 0건이었습니다. 운영 환경에 따라 결과는 달라집니다. [구간별 측정값과 재현 방법](docs/performance.md#postgresql-and-mariadb-pool-latency)

## MySQL 연결 풀 성능 (v1.0.3)

MySQL 8에서는 연결을 반환할 때 세션을 매번 초기화합니다. 이후 데이터베이스, 문자셋, 정렬 규칙을 한 번에 확인하고 설정이 다를 때만 복구합니다. FIFO 대기 순서와 1ms 미만의 초기화 응답을 한 번 활용하는 규칙은 유지했습니다.

| 스레드 | v1.0.2 p99 | 직전 커밋 p99 | v1.0.3 p99 | 직전 대비 감소율 | 직전 조회/초 | v1.0.3 조회/초 |
|---:|---:|---:|---:|---:|---:|---:|
| 4 | 3.06ms | 2.66ms | 1.69ms | 36.3% | 2,836 | 3,678 |
| 16 | 9.60ms | 9.33ms | 7.95ms | 14.8% | 2,934 | 3,552 |

로컬 Docker의 MySQL 8.4.5에서 연결 4개를 공유하며 빌드별 6회 측정한 중앙값입니다. 직전 커밋은 `191b1a9`입니다. 16스레드에서 연결 반환 p99는 1.35ms에서 1.01ms로 줄었습니다. 결과는 서버 설정과 실행 환경에 따라 달라집니다. [개별 측정값과 재현 방법](docs/performance.md#mysql-session-reset)

<details>
<summary>이전 연결 풀 및 릴리스 측정 결과</summary>

## 191b1a9의 연결 풀 성능

연결 4개를 스레드 4개가 공유하면 대기자가 거의 없습니다. v1.0.2에서는 이때 방금 받은 세션 초기화 응답을 버리고 다음 요청이 다시 서버에 연결 상태를 확인했습니다. 이제 대기자가 없어도 초기화 성공 후 1ms 미만이면 드라이버 상태를 확인하고 그 응답을 한 번만 활용합니다. FIFO 인계, 매회 세션 초기화, 1ms 이후 서버 확인은 유지합니다.

**4스레드 전용 검사**에서 버전별 2만 건씩 6회 측정한 중앙값입니다. p99는 대기부터 연결 반환까지 걸린 시간입니다.

| DB | v1.0.2 p99 (ms) | 191b1a9 p99 (ms) | 감소율 | v1.0.2 조회/초 | 191b1a9 조회/초 |
|:---|---:|---:|---:|---:|---:|
| PostgreSQL 17.5 | 1.146 | 0.814 | 29.0% | 5,732 | 8,246 |
| MySQL 8.4.5 | 1.938 | 1.673 | 13.7% | 3,328 | 3,940 |
| MariaDB 11.4.5 | 2.981 | 1.889 | 36.6% | 2,498 | 3,106 |

**16스레드 전용 검사**는 버전별 32,000건씩 7회 측정했습니다. p99 중앙값은 PostgreSQL 2.744 → 2.655ms, MySQL 9.51 → 13.63ms, MariaDB 14.47 → 10.20ms였습니다. MySQL 추가 검사(버전별 12회)에서도 p99가 6.72ms에서 7.26ms로 늘었습니다. 짧은 혼합 검사에서는 MariaDB 4스레드 p99도 증가했습니다. [개별 측정값, 구간별 p99 및 재현 방법](docs/performance.md#immediate-reuse-and-fifo)

## v1.0.2의 FIFO 연결 풀 지연 시간

연결 4개를 스레드 16개가 공유하면 뒤쪽 요청은 앞선 요청의 연결 확인이 끝날 때까지 기다립니다. 이제 세션 초기화에 성공한 연결을 대기자에게 1ms 미만에 바로 넘기면 드라이버 상태를 확인하고 중복 서버 왕복을 한 번 줄입니다. FIFO 순서와 매회 세션 초기화는 유지합니다. 유휴 연결과 인계에 1ms 이상 걸린 연결은 서버에 다시 확인합니다.

| DB | v1.0.1 p99 (ms) | v1.0.2 p99 (ms) | 감소율 | v1.0.1 조회/초 | v1.0.2 조회/초 |
|:---|---:|---:|---:|---:|---:|
| PostgreSQL 17.5 | 9.19 | 4.20 | 54.3% | 4,566 | 6,926 |
| MySQL 8.4.5 | 20.84 | 10.69 | 48.7% | 2,082 | 2,922 |
| MariaDB 11.4.5 | 18.78 | 10.11 | 46.2% | 2,259 | 2,776 |

같은 로컬 Docker 환경에서 버전별로 32,000건씩 세 번 조회한 중앙값입니다. p99는 대기부터 연결 반환까지 측정했습니다. 감소율은 반올림 전 수치로 계산했습니다. 4스레드에서는 세 DB 모두 p99 중앙값이 0.11~0.18ms 늘었습니다. [개별 측정값과 재현 방법](docs/performance.md#fifo-handoff-latency)

별도 부하 검사에서 서버 DB별 21만 건을 오류 없이 조회하고 결과 메모리 해제 검사도 각각 10만 회 통과했습니다.

## v1.0.0 안정성 및 성능

메모리 SQLite에서 **210만 건을 오류 없이 조회**했습니다. 별도의 반복 검사 100만 회에서는 매회 종료 시 결과용 메모리 할당과 열린 SQLite 구문이 모두 0개였습니다.

| 작업 스레드 | 조회 건수 | 오류 | 초당 조회 건수 | p50 (µs) | p95 (µs) | p99 (µs) |
|---:|---:|---:|---:|---:|---:|---:|
| 1 | 100,000 | 0 | 399,355 | 2.21 | 3.63 | 5.75 |
| 4 | 400,000 | 0 | 415,998 | 4.88 | 41.08 | 62.04 |
| 16 | 1,600,000 | 0 | 143,166 | 66.38 | 365.25 | 599.92 |

Apple M5 Pro, macOS 26.7.3, Zig 0.17.1, ReleaseSafe 환경에서 다른 빌드와 테스트가 진행되는 동안 한 차례 측정했습니다. 스레드마다 연결 4개를 공유하는 풀에서 `SELECT ?`를 10만 번 실행하고 반환값을 확인했습니다. 디스크와 네트워크 입출력은 제외했습니다.

Debug 테스트 48개와 SQLite 텍스트 바인딩 퍼징 10,005회에서 실패가 없었습니다. [측정 재현 방법](https://github.com/companyjupiter/zig-orm/releases/tag/v1.0.0) · [릴리스 검증 및 발행 8개 작업 통과](https://github.com/companyjupiter/zig-orm/actions/runs/50196040974)

## v1.0.1 연결 풀 성능

반환된 연결을 가장 오래 기다린 요청에 예약하도록 수정했습니다. MariaDB 16스레드 재현 검사에서 풀 진입 제한을 100ms로 설정했을 때 **16,000건 중 진입 실패가 391건에서 0건으로 줄었습니다**. 호출 전체의 p99는 100.22ms에서 11.04ms로 줄었습니다. 이전 10초 제한 검사에서 발생했던 오류 1건은 종류가 기록되지 않아 같은 원인인지 확인할 수 없습니다.

기본 10초 제한의 MariaDB 16스레드 측정에서 최대 지연 시간은 이전 7.50초에서 42.17ms로 줄었고, p99는 3.24ms에서 10.34ms로 늘었습니다.

아래 표는 기본 진입 제한 10초로 별도 측정한 결과입니다. SQLite 210만 건과 서버 DB별 21만 건을 모두 오류 없이 조회했습니다. 세 서버 DB는 각각 별도 10만 회 검사에서 매회 Zig 결과 할당기에 남은 메모리가 0바이트였으며, 강제로 연결을 끊은 뒤 다음 요청에서 중단된 작업을 재실행하지 않고 복구했습니다.

| DB | 스레드 | 초당 조회 건수 | p50 (µs) | p95 (µs) | p99 (µs) | 최대 (ms) |
|:---|---:|---:|---:|---:|---:|---:|
| SQLite | 1 | 426,032 | 2.13 | 3.13 | 5.50 | 0.11 |
| SQLite | 4 | 465,887 | 4.67 | 38.46 | 58.83 | 1.35 |
| SQLite | 16 | 140,957 | 107.54 | 165.50 | 204.58 | 14.07 |
| PostgreSQL 17.5 | 1 | 1,700 | 548.00 | 827.00 | 1,475.96 | 18.13 |
| PostgreSQL 17.5 | 4 | 5,392 | 708.88 | 922.38 | 1,198.67 | 9.18 |
| PostgreSQL 17.5 | 16 | 4,890 | 3,102.46 | 3,948.38 | 6,277.71 | 81.58 |
| MySQL 8.4.5 | 1 | 1,085 | 825.29 | 1,359.00 | 2,157.67 | 15.69 |
| MySQL 8.4.5 | 4 | 2,244 | 1,722.96 | 2,346.00 | 3,447.29 | 20.69 |
| MySQL 8.4.5 | 16 | 2,144 | 7,101.46 | 9,601.50 | 17,541.50 | 51.24 |
| MariaDB 11.4.5 | 1 | 721 | 1,216.75 | 2,388.04 | 3,986.46 | 25.19 |
| MariaDB 11.4.5 | 4 | 2,476 | 1,506.96 | 2,064.17 | 2,772.63 | 36.51 |
| MariaDB 11.4.5 | 16 | 3,040 | 4,859.92 | 7,235.79 | 10,336.25 | 42.17 |

연결 4개를 공유하며 스레드마다 매개변수 하나를 반환하는 쿼리를 SQLite에서는 10만 번, 서버에서는 1만 번 실행했습니다. 지연 시간에는 풀 대기와 반환값 검사가 포함됩니다. 서버 DB는 로컬 TCP 통신과 세션 초기화 시간도 포함하므로 메모리 SQLite와 직접 비교하기 어렵습니다. 대기 순서를 보장하면 일부 요청의 장시간 대기를 줄일 수 있지만 다른 요청의 지연 시간은 늘어날 수 있습니다.

Apple M5 Pro · macOS 26.7.3 · Docker Engine 29.4.0 · Zig 0.17.1 ReleaseSafe · 조건별 1회 측정. [서버 측정 방법](docs/performance.md#server-pool-load) · [대기 문제 재현](docs/performance.md#pool-contention-regression)

</details>

[커넥션 풀 연결 복구 실험](docs/performance.md#pool-disconnect-sweep)에서 세 DB의 대여 소켓 중 1%를 끊고 복구 횟수와 지연 시간을 측정했습니다.

</details>

## 로컬 Redis 프로토타입

[키값 예제](examples/integration/redis.zig)는 Redis 8.12.2와 Zig 0.17.1에서 검증했습니다. 스크립트는 TCP와 영구 저장을 끈 임시 서버를 전용 유닉스 소켓으로 실행합니다. 필요하면 REDIS_SERVER에 실행 파일 경로를 지정하세요.

```sh
zig build redis-example -Dsqlite=false
sh examples/check-redis.sh
```

SET, GET, DEL마다 소켓을 새로 엽니다. 클라이언트를 사용하는 동안 소켓 경로 문자열을 유지하세요. GET은 전달한 버퍼에 결과를 쓰고 키가 없는 경우와 빈 값을 구분합니다. 인증, 원격 연결, 연결 풀은 아직 지원하지 않습니다.

`try client.setWith(key, value, .{ .condition = .if_absent, .expiry = .{ .milliseconds = 60000 } })`은 키가 없을 때만 60초 만료와 함께 한 번에 저장합니다. 조건이 맞지 않으면 값과 만료 시각을 유지하고 false를 반환합니다. 기존 키의 만료 시각을 유지하며 갱신하려면 `.if_present`와 `.expiry = .keep`을 사용하세요. 기본 set은 만료를 해제합니다. `try client.ttl(key)`로 키 없음, 만료 없음, 남은 밀리초를 구분합니다.

`try client.getMany(&keys, &values, &storage)`로 여러 키를 한 번의 MGET 요청으로 조회합니다. 키마다 `?[]const u8` 슬롯 하나와 중복 값을 포함한 전체 바이트를 담을 버퍼를 준비하세요. 결과는 입력 순서대로 저장되며 storage를 참조합니다. 키가 없거나 문자열이 아니면 null이고 빈 문자열은 유지됩니다. 오류 시 두 버퍼의 결과를 버리세요. 빈 키 목록은 요청을 보내지 않습니다.

`try client.setMany(entries, .if_absent)`에 비어 있지 않은 `orm.Redis.Entry` 슬라이스를 전달하면 MSETNX로 한 번에 저장합니다. 하나라도 이미 존재하면 아무 키도 변경하지 않고 false를 반환합니다. 조건 없이 덮어쓰려면 `.always`를 사용하세요. 저장에 성공하면 기존 만료 시각이 해제되며 새 만료 시각은 지정하지 않습니다.

## 라이선스

[MIT](LICENSE) © 2026 companyjupiter

[동적 연결 풀](docs/usage.md#elastic-network-pools)과 [RDS 인증 및 Aurora 에뮬레이터 결과](docs/cloud.md)에서 연결 회수, TLS, IAM과 로컬 테스트의 한계를 확인할 수 있습니다.
