# zig-orm

[English](README.md) · [공식 문서](https://companyjupiter.github.io/zig-orm/ko.html) · [API](https://companyjupiter.github.io/zig-orm/api/) · [v3.8.0 릴리스](https://github.com/companyjupiter/zig-orm/releases/tag/v3.8.0) · [변경 기록](CHANGELOG.md)

Zig 구조체로 SQLite, PostgreSQL, MySQL, MariaDB, DuckDB를 조회합니다. SQL과 인자 타입, 결과 타입이 컴파일할 때 정해지므로 필드 이름이나 인자 타입이 틀리면 컴파일되지 않습니다.

```zig
const std = @import("std");
const orm = @import("orm");

const Users = orm.Model("users", struct { id: i64, name: []const u8 });

pub fn main() !void {
    const db = try orm.Db.open(":memory:");
    defer db.close();

    const Create = Users.createTable(.sqlite, .{ .primary_key = &.{.id} });
    _ = try db.run(Create, .{});
    _ = try db.run(Users.insert(.sqlite), .{ 1, "Ada" });

    const Find = Users.select(.sqlite, &.{.name}, .id);
    var rows = try db.query(Find, .{1});
    defer rows.close();
    const user = (try rows.next()) orelse return error.UserNotFound;
    std.debug.print("Hello, {s}!\n", .{user.name});
}
```

[퀵스타트](examples/quickstart)의 전체 코드입니다. 실행하면 `Hello, Ada!`를 출력합니다.

## 퀵스타트 실행하기

[Zig 0.17.1](https://ziglang.org/download/)과 SQLite 3.35.0 이상이 필요합니다. DB 서버는 필요 없습니다.

- **macOS:** `xcode-select --install`로 명령줄 도구를 설치하세요.
- **Ubuntu:** `sudo apt install libsqlite3-dev`를 실행하세요.
- **Windows:** `-Dsqlite-source=경로`로 SQLite amalgamation 소스를 지정해 함께 빌드하세요.

```sh
git clone https://github.com/companyjupiter/zig-orm.git
cd zig-orm/examples/quickstart
zig build run
```

빌드되지 않으면 저장소 루트에서 `python3 tools/doctor.py`를 실행하고 [설치 문제 해결](docs/feedback.md)을 확인하세요.

## 내 프로젝트에 추가하기

프로젝트 루트에서 실행하고 변경된 `build.zig.zon`을 커밋하세요.

```sh
zig fetch --save=zig_orm https://github.com/companyjupiter/zig-orm/releases/download/v3.8.0/zig-orm-3.8.0.tar.gz
```

`build.zig`에서 `target`, `optimize`로 실행 파일 `exe`를 만든 뒤 모듈을 연결하세요.

```zig
const dep = b.dependency("zig_orm", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("orm", dep.module("orm"));
```

SQLite는 기본으로 링크됩니다. 빼려면 `.sqlite = false`를 전달하세요. 다른 C 드라이버에는 [빌드 옵션](docs/guide.ko.md#postgresql)이 필요합니다.

## 지원 범위

| DB | 드라이버 | 상태 | CI 검사 |
| --- | --- | --- | --- |
| SQLite | 시스템 라이브러리 | 안정 | Linux, macOS, Windows |
| PostgreSQL | [순수 Zig(TLS)](docs/native.md) 또는 libpq | 안정 | Linux, 17.5 |
| MySQL | [순수 Zig(TLS)](docs/native.md) 또는 MariaDB Connector/C | 안정 | Linux, 8.4.5 |
| MariaDB | [순수 Zig(TLS)](docs/native.md) 또는 MariaDB Connector/C | 안정 | Linux, 11.4.5 |
| DuckDB | 공유 라이브러리 | 실험적 | Linux, 1.4.3 |
| CockroachDB | libpq와 PostgreSQL 쿼리 | 실험적 | CI 없음. 단일 노드 수동 예제 |

모델은 모든 드라이버에서 똑같이 씁니다. 드라이버마다 다른 기능은 다음과 같습니다.

| 기능 | SQLite | libpq | Connector/C | DuckDB | 순수 Zig |
| --- | --- | --- | --- | --- | --- |
| `run`, `transaction`, `fetchOne`, `fetchAll` | 지원 | 지원 | 지원 | 지원 | 지원 |
| `query` 커서, `checkColumns` | 지원 | 지원 | 지원 | 지원 | 미지원 |
| `fetchInto` 직접 준비한 버퍼 | 지원 | 지원 | 지원 | 미지원 | 지원 |
| `savepoint` | 지원 | 지원 | 지원 | 미지원 | 미지원 |
| `returning` | 지원 | 지원 | 미지원 | 지원 | PostgreSQL만 |
| `fetchAsync` | 미지원 | 미지원 | 미지원 | 미지원 | 지원 |

- **[필드 타입](docs/usage.md#field-types):** 정수, 실수, 불리언, 문자열, enum, Decimal, JSON, UUID, 날짜, 시각, Blob, 사용자 정의 타입과 각 타입의 옵셔널
- **조회:** [필터](docs/guide.ko.md#복합-조건과-트랜잭션), [선택적 필터](docs/developer.md#runtime-filters), [조인](docs/guide.ko.md#두-모델-조인), [관계 조회](docs/usage.md#eager-loading), [집계](docs/usage.md#filters-subqueries-and-grouping), 오프셋·커서 페이지
- **쓰기:** [여러 행 삽입](docs/guide.ko.md#여러-행을-한-문장으로-삽입), [충돌 처리](docs/guide.ko.md#여러-행의-충돌-처리), [버전 확인 수정](docs/guide.ko.md#조회와-쓰기-규칙), 트랜잭션
- **운영:** [연결 풀](docs/usage.md#elastic-network-pools), [마이그레이션](docs/migrations.md), [지표](docs/observability.md), [RDS IAM 로그인](docs/native.md#automatic-iam-login)

## 먼저 알아둘 한계

- Zig 0.17.1에서만 검증했습니다.
- 쿼리의 모양은 고정됩니다. 런타임 검색은 선택적 필터를 호출당 6개까지 생략할 수 있습니다.
- 조인은 두 모델까지입니다. 관계 조회에서 부모마다 자식 수를 제한할 수 없습니다.
- libpq, Connector/C, DuckDB는 결과 전체를 메모리에 올리므로 큰 조회에는 LIMIT을 거세요.
- `u64`, `f32`, 배열, 간격(interval), MariaDB `UUID` 컬럼은 [지원하지 않습니다](docs/usage.md#limits-to-check-before-deploying).
- `insertBatched`는 트랜잭션을 직접 시작하므로 다른 트랜잭션 안에서는 실패합니다. 그때는 `insertMany`를 쓰세요.
- 마이그레이션은 별도의 Python 도구를 사용합니다. `createTable`은 기존 테이블을 바꾸지 않습니다.

## 실제 데이터에 쓰기 전에

- 기존 테이블마다 `db.checkColumns(Users)`를 실행하세요. 값이 손실될 컬럼을 찾습니다. 키와 인덱스는 검사하지 않습니다.
- 사용자 입력은 인자로 전달하세요. `exec`에는 신뢰할 수 있는 SQL만 넣으세요.
- 커서의 문자열은 다음 행을 읽기 전에 복사하거나, `fetchAll`로 [결과를 보관](docs/usage.md)하세요.
- 수정과 삭제는 조건에 맞는 모든 행에 적용됩니다. [조회와 쓰기 규칙](docs/guide.ko.md#조회와-쓰기-규칙)을 읽어 보세요.
- [드라이버 오류](docs/errors.md)를 처리하세요. `CommitOutcomeUnknown`이 나오면 저장된 데이터를 확인한 뒤 다시 시도하세요.

## 예제

앞의 여섯 개는 `zig build example`로 실행합니다.

[CRUD](examples/users.zig) · [필터](examples/filters.zig) · [트랜잭션](examples/transfer.zig) · [직접 준비한 버퍼](examples/batch.zig) · [필드 타입](examples/types.zig) · [연결 대여](examples/lease.zig) · [REST API](examples/board/README.md)

## 성능

Mac 한 대에서 준비된 SQLite 정수 조회는 56.88ns, zig-sqlite는 62.50ns였습니다. 매번 새로 준비하면 각각 351.46ns와 350.21ns였습니다. 결과는 하드웨어와 작업에 따라 달라집니다.

[측정 방법과 비교](docs/performance.md) · 느려진 결과와 중단된 검사까지 담은 [릴리스별 기록](docs/performance-history.ko.md)

## 문서

[쿼리와 드라이버](docs/guide.ko.md) · [결과 수명과 운영](docs/usage.md) · [순수 Zig 드라이버](docs/native.md) · [오류](docs/errors.md) · [클라우드와 RDS](docs/cloud.md) · [개발 도구](docs/developer.md) · [부하 검사](docs/reliability.md) · [Redis 프로토타입](docs/redis.md) · [설계](docs/design.md) · [로드맵](docs/roadmap.md)

업그레이드하기 전에 [3.x 호환성 정책](docs/compatibility.md)과 버전별 안내를 확인하세요.

## 기여하기

[CONTRIBUTING.md](CONTRIBUTING.md)를 읽고, 보안 문제는 [SECURITY.md](SECURITY.md)에 따라 제보하세요. 저장소 루트에서 다음 검사를 실행하세요.

```sh
zig fmt --check build.zig build.zig.zon src examples
zig build test
sh check-types.sh
zig build example
```

## 라이선스

[MIT](LICENSE) © 2026 companyjupiter
