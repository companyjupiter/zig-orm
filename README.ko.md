# zig-orm

[v1.0.0 릴리스](https://github.com/companyjupiter/zig-orm/releases/tag/v1.0.0) · [변경 기록](CHANGELOG.md) · [기여 방법](CONTRIBUTING.md) · [보안 제보](SECURITY.md)

[결과 소유권과 DB 운영](docs/usage.md) · [성능 측정](docs/performance.md) · [마이그레이션](docs/migrations.md) · [개발 도구](docs/developer.md) · [관측과 부하 검사](docs/observability.md)

[English](README.md) · [쿼리와 드라이버 사용법](docs/guide.ko.md) · [오류 처리](docs/errors.md) · [설계](docs/design.md) · [로드맵](docs/roadmap.md)

Zig 구조체로 SQL을 생성하고 쿼리 인자와 조회 결과의 타입을 컴파일 시점에 결정합니다. 실제 값은 실행할 때 바인딩합니다. [1.x 호환성과 업그레이드 정책](docs/compatibility.md)을 확인하세요.

## 첫 쿼리 실행하기

[Zig 0.17.1](https://ziglang.org/download/)과 SQLite 3.35.0 이상이 필요합니다. SQLite가 큰따옴표 문자열 해석을 끄는 설정을 지원해야 합니다. 기본 빌드는 SQLite와 libc를 링크합니다. SQLite를 제외하려면 `-Dsqlite=false`를 사용하세요. Ubuntu에서는 `sudo apt install libsqlite3-dev`를, macOS에서는 `xcode-select --install`을 실행하세요.

저장소 접근 권한이 있다면 다음 명령으로 [독립 예제](examples/quickstart)를 실행할 수 있습니다. 별도 DB 서버는 필요 없습니다.

```sh
git clone https://github.com/companyjupiter/zig-orm.git
cd zig-orm/examples/quickstart
zig build run
```

메모리에 테이블을 만들고 사용자 한 명을 저장한 뒤 이름을 조회해 `Hello, Ada!`를 출력합니다. 프로그램이 종료되면 데이터도 사라집니다.

## 내 프로젝트에 추가하기

앱과 `zig-orm` 폴더가 같은 상위 디렉터리에 있다면 앱의 `build.zig.zon`에서 `.dependencies` 안에 다음 항목을 넣으세요. 상대 경로의 기준은 이 파일입니다.

```zig
.zig_orm = .{ .path = "../zig-orm" },
```

Git 의존성으로 고정하려면 위 항목을 직접 추가하는 대신 앱 디렉터리에서 아래 명령을 실행하세요. 옆 폴더에 체크아웃한 커밋이 원격에 푸시돼 있고 Zig에서 저장소에 접근할 수 있어야 합니다. 변경된 `build.zig.zon`도 커밋하세요. 비공개 저장소에서 인증 문제가 생기면 Git으로 복제한 뒤 위의 로컬 경로를 사용하세요.

```sh
commit=$(git -C ../zig-orm rev-parse HEAD)
zig fetch --save=zig_orm "git+https://github.com/companyjupiter/zig-orm.git#$commit"
```

앱의 [build.zig](examples/quickstart/build.zig)에서 `target`, `optimize`를 설정하고 실행 파일 `exe`를 만든 뒤 모듈을 연결하세요.

```zig
const dep = b.dependency("zig_orm", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("orm", dep.module("orm"));
```

이제 `const orm = @import("orm");`으로 불러올 수 있습니다. [전체 main.zig](examples/quickstart/src/main.zig)에서 DB 연결부터 테이블 생성, 저장, 조회, 종료까지 확인하세요.

## 데이터를 다루기 전에

- 모델은 `i64`, `f64`, `bool`, `[]const u8`와 각 타입의 옵셔널을 지원합니다. 삽입은 필드 선언 순서대로, 수정은 새 값 다음에 조건 값을 전달합니다. 조건에 맞는 모든 행이 수정·삭제될 수 있습니다.
- 외부 입력은 파라미터로 바인딩하세요. `exec`에는 신뢰할 수 있는 SQL만 전달하세요. 조회한 문자열을 보관하려면 다음 행으로 넘어가거나 커서를 닫기 전에 복사하세요.
- 모델과 실제 DB가 일치하는지 확인하려면 `db.checkColumns(Users)`를 실행하세요. 컬럼 이름, 선언 타입, NULL 허용 여부를 검사합니다. 키와 인덱스, 고유성은 별도로 확인하세요.
- SQLite에서 문자열 리터럴은 작은따옴표로 감싸세요. [오류 처리와 호환성 변경](docs/errors.md)을 확인하세요.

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

## v1.0.0 안정성 및 성능

메모리 SQLite에서 **210만 건을 오류 없이 조회**했습니다. 별도의 반복 검사 100만 회에서는 매회 종료 시 결과용 메모리 할당과 열린 SQLite 구문이 모두 0개였습니다.

| 작업 스레드 | 조회 건수 | 오류 | 초당 조회 건수 | p50 (µs) | p95 (µs) | p99 (µs) |
|---:|---:|---:|---:|---:|---:|---:|
| 1 | 100,000 | 0 | 399,355 | 2.21 | 3.63 | 5.75 |
| 4 | 400,000 | 0 | 415,998 | 4.88 | 41.08 | 62.04 |
| 16 | 1,600,000 | 0 | 143,166 | 66.38 | 365.25 | 599.92 |

Apple M5 Pro, macOS 26.7.3, Zig 0.17.1, ReleaseSafe 환경에서 다른 빌드와 테스트가 진행되는 동안 한 차례 측정했습니다. 스레드마다 연결 4개를 공유하는 풀에서 `SELECT ?`를 10만 번 실행하고 반환값을 확인했습니다. 디스크와 네트워크 입출력은 제외했습니다.

Debug 테스트 48개와 SQLite 텍스트 바인딩 퍼징 10,005회에서 실패가 없었습니다. [측정 재현 방법](https://github.com/companyjupiter/zig-orm/releases/tag/v1.0.0) · [릴리스 검증 및 발행 8개 작업 통과](https://github.com/companyjupiter/zig-orm/actions/runs/50196040974)

## 서버 DB 안정성 및 성능

PostgreSQL, MySQL, MariaDB에서 **최종 실행 기준 각각 21만 건을 오류 없이 조회**했습니다. 각 DB에서 별도로 10만 회 조회하며 매번 결과를 해제한 뒤 Zig 결과 할당기에 남은 메모리가 0바이트인지 확인했습니다. 세 DB 모두 연결을 강제로 끊은 뒤 다음 요청에서 연결을 복구했고, 중단된 작업은 재실행하지 않았습니다.

| DB | 스레드 | 초당 조회 건수 | p50 (µs) | p95 (µs) | p99 (µs) |
|:---|---:|---:|---:|---:|---:|
| PostgreSQL 17.5 | 1 | 1,430 | 645.75 | 1,059.00 | 1,638.00 |
| PostgreSQL 17.5 | 4 | 4,876 | 783.38 | 1,087.08 | 1,483.75 |
| PostgreSQL 17.5 | 16 | 5,095 | 732.67 | 1,053.08 | 2,240.08 |
| MySQL 8.4.5 | 1 | 946 | 975.17 | 1,564.67 | 2,229.46 |
| MySQL 8.4.5 | 4 | 2,599 | 1,471.92 | 1,930.58 | 2,364.50 |
| MySQL 8.4.5 | 16 | 2,402 | 1,530.46 | 2,249.58 | 3,813.21 |
| MariaDB 11.4.5 | 1 | 798 | 1,001.29 | 2,323.96 | 3,625.33 |
| MariaDB 11.4.5 | 4 | 3,095 | 1,188.63 | 1,819.46 | 2,502.25 |
| MariaDB 11.4.5 | 16 | 2,893 | 1,206.21 | 2,093.88 | 3,235.71 |

MariaDB 첫 실행에서는 16스레드 조회 16만 건 중 1건이 실패했습니다. 당시 오류 종류가 기록되지 않아 원인은 미확인입니다. 오류 기록을 보완한 뒤 같은 조건에서 다시 측정한 값을 표에 실었습니다. 재측정 시 16스레드 최대 지연 시간은 7.50초였습니다.

스레드마다 연결 4개를 공유하는 풀에서 매개변수 하나를 반환하는 쿼리를 1만 번 실행하고 결과를 확인했습니다. 지연 시간에는 풀 대기, 로컬 TCP 통신, 세션 초기화가 포함됩니다. 테이블이나 디스크를 읽는 운영 쿼리와는 부하가 다릅니다.

Apple M5 Pro · macOS 26.7.3 · Docker Engine 29.4.0 · Zig 0.17.1 ReleaseSafe · PostgreSQL·MySQL 각 1회, MariaDB 2회 측정. [서버 검사 재현 방법](docs/performance.md#server-pool-load)

## 로컬 Redis 프로토타입

[키값 예제](examples/redis.zig)는 Redis 8.12.2와 Zig 0.17.1에서 검증했습니다. 스크립트는 TCP와 영구 저장을 끈 임시 서버를 전용 유닉스 소켓으로 실행합니다. 필요하면 REDIS_SERVER에 실행 파일 경로를 지정하세요.

```sh
zig build redis-example -Dsqlite=false
sh examples/check-redis.sh
```

SET, GET, DEL마다 소켓을 새로 엽니다. 클라이언트를 사용하는 동안 소켓 경로 문자열을 유지하세요. GET은 전달한 버퍼에 결과를 쓰고 키가 없는 경우와 빈 값을 구분합니다. 인증, 원격 연결, 연결 풀은 아직 지원하지 않습니다.

## 라이선스

[MIT](LICENSE) © 2026 companyjupiter
