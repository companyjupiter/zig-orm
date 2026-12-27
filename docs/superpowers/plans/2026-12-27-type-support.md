# 타입 지원 확대 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 기존 서버 DB 테이블을 캐스팅 없이 Zig 모델로 읽고 쓰도록 정수, enum, UUID, 날짜, 시각, Blob, Decimal, JSON, 사용자 정의 타입을 여섯 드라이버에서 지원한다.

**Architecture:** `src/types.zig`가 모델 필드를 드라이버용 저장 값으로 바꾸고 되돌린다. 드라이버는 저장 값의 전송 형식만 다룬다. PostgreSQL 두 드라이버는 `src/pg_codec.zig`를 공유하고, MySQL 두 드라이버는 `src/calendar.zig`의 날짜 계산을 공유한다.

**Tech Stack:** Zig 0.17.1, SQLite, libpq, MariaDB Connector/C, DuckDB 1.4 C API

**Spec:** `docs/superpowers/specs/2026-12-27-type-support-design.md`

## Global Constraints

- Zig 0.17.1(`~/.local/opt/zig-0.17.1/zig`)만 쓴다. PATH의 0.14.1로는 빌드되지 않는다.
- 기존 3.x 모델, 매개변수 순서, SQLite 저장 형식은 바뀌지 않는다. 기존 테스트의 기대값을 고쳐 통과시키지 않는다.
- Decimal은 어느 경로에서도 `f64`를 거치지 않는다.
- ORM은 새 힙 할당을 하지 않는다. 예외는 기존 소유 결과와 `Json.parse`뿐이다.
- 새 오류: `IntegerOutOfRange`, `InvalidEnum`, `InvalidDate`, `InvalidTimestamp`, `DecimalInexact`, `DecimalOverflow`, `InvalidDecimal`, `UtcSessionRequired`.
- `src/native_transport.zig`를 고치면 `src/vendor/tls-review.json`의 `local` 해시도 같은 커밋에서 갱신한다.
- 작업은 `feat/type-support` 브랜치에서 하고 푸시하지 않는다.
- 독립적인 검사는 한 번에 병렬로 돌린다. 성능 측정은 다른 작업 없이 단독으로 돌린다.

## 로컬 준비물

- Docker Desktop 실행: Task 4~6의 서버 검사에 필요하다. 이미지는 PostgreSQL 17.5, MySQL 8.4.5, MariaDB 11.4.5다.
- MariaDB Connector/C: Task 5. 현재 Mac에 없다. `brew install mariadb-connector-c`는 사용자 승인 뒤에 실행한다.
- DuckDB 1.4.3 라이브러리와 헤더: Task 7. 현재 Mac에 없다. CI가 쓰는 공식 릴리스를 사용자 승인 뒤에 받는다.
- 준비되지 않은 검사는 통과로 적지 않는다. 해당 Task를 미완료로 두고 남은 검사를 보고한다.

## Review Focus

1. 유효 범위를 넘는 `BIGINT UNSIGNED` 값: 음수로 바뀌지 않고 `IntegerOutOfRange` (Task 5, 6)
2. 1970년과 2000년 이전 시각의 소수 초: 하루나 1초가 밀리지 않음 (Task 1, 4)
3. 0, 음수, `0.0001`, `10000`처럼 PostgreSQL numeric의 4자리 묶음 경계에 걸린 Decimal: 정확히 왕복 (Task 4)
4. 풀에서 연결을 반납했다가 다시 빌린 뒤의 MySQL 시각: 여전히 UTC (Task 5, 6)
5. 코드에 없는 값이 DB enum에 추가된 경우: 커서만 오류로 끝나고 연결은 계속 사용 가능 (Task 4)

## 파일 구조

| 파일 | 역할 |
|---|---|
| `src/types.zig` | 공개 타입, 분류, 인코딩·디코딩, 필터 허용 규칙 |
| `src/decimal.zig` (신규) | `Decimal(p, s)` |
| `src/calendar.zig` (신규) | 날짜와 Unix 일수 변환 |
| `src/pg_codec.zig` (신규) | PostgreSQL OID와 바이너리 형식 |
| `src/model.zig`, `src/sql.zig`, `src/relation.zig` | DDL, 필터 제한, 키 타입 |
| `src/owned.zig`, `src/columns.zig` | 슬라이스 복사, 스키마 호환성 검사 |
| `src/type_tests.zig` (신규) | 서버 없는 타입 테스트. `src/root.zig`에서 참조 |
| `examples/integration/types.zig` (신규) | 모든 드라이버가 함께 쓰는 왕복 검사 |

---

### Task 1: 공통 변환 계층

**Files:** Create `src/decimal.zig`, `src/calendar.zig`, `src/type_tests.zig`. Modify `src/types.zig`, `src/root.zig`.

**Interfaces — Produces:**

```zig
// types.zig. T는 optional을 벗긴 모델 필드 타입이다.
pub const Family = enum { int, float, boolean, text, tag, uuid, blob, date, timestamp, decimal, json };
pub const Json = struct { text: []const u8, pub fn parse(self: Json, comptime T: type, a: Allocator) !std.json.Parsed(T) };
pub fn isCustom(comptime T: type) bool;
pub fn family(comptime T: type) Family;          // 사용자 정의 타입은 Sql 기준
pub fn Encoded(comptime T: type) type;           // int→i64, text·tag→[]const u8, 나머지는 자기 자신
pub fn Buffer(comptime T: type) type;            // [sql_buffer_len]u8 또는 [0]u8
pub fn encode(comptime T: type, value: T, buf: *Buffer(T)) Encoded(T);
pub fn decode(comptime T: type, value: Encoded(T)) !T;
pub fn holdsSlice(comptime T: type) bool;
pub fn uses(comptime P: type, comptime f: Family) bool; // Args 또는 Row에 f가 있는지
// decimal.zig
pub fn Decimal(comptime p: comptime_int, comptime s: comptime_int) type; // unscaled: i128, precision, scale
//   parse([]const u8) !Self, fromScaled(i128, scale: u16) !Self, write(Self, *[41]u8) []const u8, format(Self, *std.Io.Writer) !void
//   check(Self) !void — p자리를 넘으면 DecimalOverflow. 모든 드라이버가 바인딩 전에 부른다.
// calendar.zig
pub const Civil = struct { year: i32, month: u8, day: u8 };
pub fn fromDays(days: i64) Civil;
pub fn toDays(c: Civil) !i64;                    // 잘못된 날짜는 InvalidDate
```

- [ ] **Step 1:** `src/type_tests.zig`에 실패하는 테스트를 쓴다.

```zig
const Role = enum { admin, member };
test "integers are range checked" {
    try t.expectEqual(@as(i16, -32768), try types.decode(i16, -32768));
    try t.expectError(error.IntegerOutOfRange, types.decode(i16, 32768));
    try t.expectError(error.IntegerOutOfRange, types.decode(u32, -1));
}
test "enum uses names" {
    var none: [0]u8 = .{};
    try t.expectEqualStrings("member", types.encode(Role, .member, &none));
    try t.expectError(error.InvalidEnum, types.decode(Role, "owner"));
}
test "decimal is exact" {
    const D = orm.Decimal(10, 2);
    try t.expectEqual(@as(i128, -5), (try D.parse("-0.05")).unscaled);
    try t.expectEqual(@as(i128, 150), (try D.parse("1.5000")).unscaled);
    try t.expectError(error.DecimalInexact, D.parse("1.005"));
    try t.expectError(error.DecimalOverflow, D.parse("100000000.00"));
    try t.expectError(error.InvalidDecimal, D.parse("NaN"));
    var buf: [41]u8 = undefined;
    try t.expectEqualStrings("0.00", (try D.parse("-0")).write(&buf));
    const Max = orm.Decimal(38, 38);
    try t.expectEqual(41, (try Max.parse("-0." ++ "9" ** 38)).write(&buf).len);
}
test "calendar handles leap days and dates before 1970" {
    try t.expectEqual(calendar.Civil{ .year = 1969, .month = 12, .day = 31 }, calendar.fromDays(-1));
    try t.expectEqual(11016, try calendar.toDays(.{ .year = 2000, .month = 2, .day = 29 }));
    try t.expectError(error.InvalidDate, calendar.toDays(.{ .year = 1900, .month = 2, .day = 29 }));
}
```

  같은 파일에 `Email`(슬라이스 보관)과 `HexId`(`sql_buffer_len = 36`, `[16]u8` 보관) 사용자 정의 타입의 왕복 테스트, `Json.parse`로 `{"n":3}`을 읽는 테스트를 넣는다.
- [ ] **Step 2:** `zig build test` 실행. Expected: `Decimal`, `decode`가 없다는 컴파일 오류.
- [ ] **Step 3:** 위 시그니처를 구현하고 `orm.Decimal`, `orm.Json`을 `root.zig`에 공개한다. 다음은 컴파일 오류로 만든다. 문구는 그대로 쓴다.
  - `custom type requires Sql, toSql and fromSql`
  - `Sql must be a built-in non-optional type`
  - `buffered custom type cannot hold slices`
  - `enum must be exhaustive`
  - `invalid Decimal precision or scale`
- [ ] **Step 4:** `zig build test` 실행. Expected: 기존 112개와 새 테스트 모두 통과.
- [ ] **Step 5:** 커밋 `feat: add shared field conversion and exact decimals`.

### Task 2: DDL과 필터 규칙

**Files:** Modify `src/model.zig`, `src/sql.zig`, `src/relation.zig`, `check-types.sh`. Test `src/type_tests.zig`.

**Interfaces — Consumes:** `family`, `Decimal`. **Produces:** `types.requireFilter(comptime d: Dialect, comptime T: type, comptime op: anytype) void`, `types.requireOrder(comptime d: Dialect, comptime T: type) void`. 둘 다 허용되지 않으면 컴파일 오류를 낸다.

- [ ] **Step 1:** 설계의 타입 표에 있는 모든 필드를 가진 모델 `Everything`을 만들고, 다섯 방언의 `createTable` SQL 전체를 문자열로 비교하는 테스트를 쓴다. enum `{admin, member}`는 MySQL에서 `VARCHAR(6)`, `Decimal(10,2)`는 PostgreSQL에서 `NUMERIC(10,2)`, SQLite에서 `TEXT`다. `i32` identity와 `insertGenerated`, 같은 타입의 `i32`·`Uuid` 키를 쓰는 `Relation` 계획도 시험한다.
- [ ] **Step 2:** `check-types.sh`에 실패해야 하는 경우와 문구를 추가한다.

| 경우 | 문구 |
|---|---|
| enum의 `gt`, `like`, 정렬, 커서 | `enum fields support equality only` |
| SQLite Decimal의 `lt`, 정렬 | `SQLite decimals support equality only` |
| Json의 `eq`, 정렬, DISTINCT, 기본 키, 인덱스 | `JSON fields support null checks only` |
| MySQL `Decimal(38, 31)` | `MySQL decimals support scale up to 30` |
| Decimal의 `summarize` | `expected an integer or f64 aggregate field` |
| Task 1의 컴파일 오류 다섯 가지 | Task 1의 문구 |

- [ ] **Step 3:** 두 검사를 실행해 새 항목이 실패하는지 확인한다.
- [ ] **Step 4:** `columnType`, `readPlan`, `findDistinct`, `writePlan`, `join`, `identity`, `summarize`, `Relation`에 규칙을 적용한다. 관계 키 비교는 `std.meta.eql`로 한다. `check-types.sh`의 기존 문구 `expected a numeric aggregate field`는 문자열 필드에 대해 그대로 유지한다.
- [ ] **Step 5:** `check-types.sh`에 환경 변수 `SHARD=k/n`을 추가한다. 없으면 전체를 돌린다. 네 조각을 동시에 돌려 모두 통과하고 출력 합계가 전체 검사 수와 같은지 확인한다. `zig build test`도 통과해야 한다.
- [ ] **Step 6:** 커밋 `feat: map field types to DDL and safe filters`.

### Task 3: SQLite, 소유 결과, AWS Emulator

**Files:** Modify `src/sqlite.zig`, `src/owned.zig`, `src/columns.zig`, `src/emulator.zig`. Create `examples/integration/types.zig`. Modify `examples/integration/users.zig`.

**Interfaces — Consumes:** Task 1의 `encode`, `decode`, `holdsSlice`. **Produces:**

```zig
// examples/integration/types.zig
pub fn verify(db: anytype, gpa: std.mem.Allocator, comptime d: orm.Dialect) !void;
// columns.zig: 모델 필드를 값 손실 없이 저장할 수 있는 컬럼인지
pub fn compatible(comptime d: Dialect, comptime T: type, decl: []const u8) bool;
```

- [ ] **Step 1:** `verify`를 쓴다. 임시 테이블을 만들고 `checkColumns`를 통과한 뒤 세 행을 왕복한다. 1행은 최솟값(시각 `1969-12-31T23:59:59.999999Z`, Decimal `-99999999.99`), 2행은 최댓값, 3행은 모든 optional이 NULL이다. enum, UUID, Decimal로 각각 `WHERE` 조회해 정확히 한 행이 나오는지 확인하고, `fetchAll` 결과가 커서를 닫은 뒤에도 유효한지 확인한다.
- [ ] **Step 2:** `users.zig`의 테스트에서 SQLite로 `verify`를 부른다. 다음도 추가한다: `i16` 필드로 40000을 읽으면 `IntegerOutOfRange`, `Email`을 포함한 `fetchAll`의 `checkAllAllocationFailures`, `one()`으로 enum과 Decimal 읽기.
- [ ] **Step 3:** `zig build test` 실행. Expected: `unsupported SQLite parameter` 컴파일 오류.
- [ ] **Step 4:** 바인딩 전에 `encode`, 컬럼을 읽은 뒤 `decode`를 적용한다. 바인딩 버퍼는 매개변수마다 스택에 둔다. `copyRow`는 `holdsSlice`인 사용자 정의 타입을 `toSql` → 복사 → `fromSql`로 다시 만든다. Emulator는 정수와 enum만 추가하고 나머지는 `unsupported emulator field`를 유지한다.
- [ ] **Step 5:** `compatible`을 구현한다. SQLite 규칙과 설계의 `checkColumns` 항목 전부를 방언별 표 형태의 테스트로 고정한다. 예: PostgreSQL `i64`에 `integer`는 참, `Decimal(10,2)`에 `numeric(10,1)`은 거짓, `Timestamp`에 `timestamp(0) without time zone`은 거짓, MySQL `Timestamp`에 `timestamp(6)`은 참.
- [ ] **Step 6:** `zig build test`와 `zig build example board`를 동시에 실행. Expected: 모두 통과.
- [ ] **Step 7:** 커밋 `feat: support extended field types in SQLite`.

### Task 4: PostgreSQL 두 드라이버

**Files:** Create `src/pg_codec.zig`. Modify `src/postgres.zig`, `src/native.zig`, `examples/integration/postgres.zig`, `examples/integration/remote.zig`.

**Interfaces — Produces:**

```zig
pub fn parameterOid(comptime T: type) u32;      // enum, timestamp, json은 0
pub fn parameterFormat(comptime T: type) u16;   // json만 0(텍스트)
pub fn accepts(comptime T: type, oid: u32) bool;
/// 고정 크기 값은 scratch에 쓰고, 문자열과 바이트는 원본을 빌려준다.
pub fn write(comptime T: type, value: types.Encoded(T), scratch: *[64]u8) ![]const u8;
pub fn read(comptime T: type, oid: u32, bytes: []const u8) !types.Encoded(T);
```

받는 OID: 정수 20·21·23, 실수 700·701, 문자열 25·1042·1043, enum은 문자열 OID와 16384 이상, bytea 17, uuid 2950, date 1082, timestamp 1114·1184, numeric 1700, json 114, jsonb 3802. 정수 매개변수는 모두 int8로 보낸다. jsonb 결과의 첫 바이트는 버전 1이어야 한다.

- [ ] **Step 1:** 서버 없는 테스트를 쓴다. Decimal `0.00`, `-0.01`, `0.0001`, `10000`, 38자리 최댓값의 왕복. 고정 벡터로 `12345.67`이 `0003 0001 0000 0002 0001 0929 1a2c`인지 확인한다. NaN(sign `c000`)은 `InvalidDecimal`, 시각 `i64` 최솟값·최댓값은 `InvalidTimestamp`, 짧은 uuid와 버전 2 jsonb는 `ColumnType`이다. PostgreSQL 기준일(2000-01-01) 직전 1마이크로초도 왕복한다.
- [ ] **Step 2:** `postgres.zig` 예제에 `verify`를 연결하고, ORM이 만들지 않은 다음 테이블을 캐스팅 없이 읽고 쓰는 검사를 추가한다. 세션은 `SET TIME ZONE 'Asia/Seoul'`로 둔다.

```sql
CREATE TYPE pg_temp.mood AS ENUM ('happy', 'sad', 'later');
CREATE TEMP TABLE legacy(id serial PRIMARY KEY, at timestamptz(6) NOT NULL, local_at timestamp NOT NULL,
  uid uuid NOT NULL, amount numeric(10,2) NOT NULL, meta json NOT NULL, mood pg_temp.mood NOT NULL);
```

  `at`과 `local_at`에 쓴 같은 값을 `extract(epoch from ...)`로 비교해 9시간 차이가 없는지 확인한다. Zig enum에 없는 `later`를 읽으면 `InvalidEnum`이 나고, 같은 연결의 다음 쿼리는 성공해야 한다.
- [ ] **Step 3:** `remote.zig`에서 같은 모델을 `run`과 `fetchInto`로 왕복한다. 순수 Zig 드라이버는 결과를 끝까지 읽지 못하면 연결을 닫는 기존 규칙을 유지하므로, `later` 검사는 libpq에서만 한다.
- [ ] **Step 4:** 새 테스트가 실패하는지 확인한 뒤 구현한다. libpq는 결과의 OID를 행마다 다시 조회하지 않도록 커서에 저장한다. 순수 Zig 드라이버는 매개변수별 형식 코드를 보내고, 행 설명에서 받은 OID를 `dataRow`에 넘긴다. `u32` 매개변수(`bind_limit`)도 이 경로로 처리되어 컴파일된다.
- [ ] **Step 5:** `zig build test`를 통과시킨 뒤 `check-postgres.sh`와 `check-remote.sh postgres`를 동시에 실행. Expected: 둘 다 종료 코드 0.
- [ ] **Step 6:** 커밋 `feat: read native PostgreSQL column types`.

### Task 5: MySQL·MariaDB C 드라이버

**Files:** Modify `src/mysql.zig`, `src/mysql_bind.c`, `src/rds.zig`, `examples/integration/mysql_client.zig`.

**Interfaces — Consumes:** `calendar`, `types.uses`. **Produces:** `orm.MySql.Config.utc: bool = false`, `orm.Rds.Config.utc: bool = false`, `orm.MySql.utc: bool`(연결 상태).

```zig
// mysql_bind.c와 공유. MYSQL_TIME 배치는 C 쪽에서만 다룬다.
const Time = extern struct { year: c_uint, month: c_uint, day: c_uint, hour: c_uint, minute: c_uint, second: c_uint, micros: c_ulong };
```

- [ ] **Step 1:** `mysql_client.zig`에 검사를 추가한다.
  - `utc = true` 연결로 두 방언의 `verify`를 통과한다.
  - `utc = false` 연결에서 Timestamp를 읽거나 쓰면 `UtcSessionRequired`이고 행은 바뀌지 않는다.
  - `SET GLOBAL` 없이 세션 시간대가 `+09:00`인 다른 연결과 `TIMESTAMP(6)`, `DATETIME(6)` 값을 비교한다. 저장한 UTC 시각은 같아야 한다.
  - 풀에서 연결을 빌려 `SET time_zone='+09:00'`을 실행하고 반납한 뒤 다시 빌리면 `@@session.time_zone`이 `+00:00`이다.
  - `BIGINT UNSIGNED`의 18446744073709551615는 `IntegerOutOfRange`, `INT UNSIGNED`의 4294967295는 `u32`로 읽힌다.
  - `Decimal(38, 0)` 컬럼에 `90071992547409930`과 `90071992547409931`을 넣고 뒤의 값으로 조회하면 정확히 한 행이다.
  - MariaDB의 `JSON` 컬럼에 `{`를 쓰면 `CheckViolation`이고, `checkColumns`는 서버가 보고하는 `longtext`를 허용한다.
- [ ] **Step 2:** `libmariadb`가 있는 환경에서 빌드해 컴파일 오류로 실패하는지 확인한다.
- [ ] **Step 3:** 바인딩 종류에 Blob, NEWDECIMAL, DATE, DATETIME, JSON(문자열)을 추가한다. 정수 결과는 모두 LONGLONG으로 받고 원래 컬럼의 unsigned 여부를 함께 돌려준다. 연결 직후와 `resetSession`의 모든 성공 경로(일찍 반환하는 `match == 1` 포함)에서 `SET time_zone='+00:00'`을 실행한다. `checkColumns`는 `mysql_get_server_info`로 MariaDB를 구분한다.
- [ ] **Step 4:** `check-client.sh mysql`과 `check-client.sh mariadb`를 동시에 실행. Expected: 둘 다 종료 코드 0.
- [ ] **Step 5:** 커밋 `feat: support extended field types in Connector/C`.

### Task 6: 순수 Zig MySQL 드라이버

**Files:** Modify `src/native_mysql.zig`, `src/native_transport.zig`, `src/native.zig`, `src/vendor/tls-review.json`, `examples/integration/remote.zig`, `examples/integration/native.zig`.

**Interfaces — Produces:** `orm.Native.Config.utc: bool = false`, `orm.Native.MySql.utc: bool = false`(로컬 소켓).

받는 컬럼 코드: 정수 1·2·3·8·9·13, 실수 4·5, 문자열 15·249~254, 날짜 10, 시각 7·12, NEWDECIMAL 246, JSON 245. flags의 32가 unsigned다.

- [ ] **Step 1:** 서버 없는 테스트를 쓴다. unsigned BIGINT 최댓값은 `IntegerOutOfRange`, 길이 0 날짜는 `InvalidDate`, 길이 4·7·11 시각은 정상, 그 밖의 길이는 `InvalidPacket`이다. Decimal 매개변수의 타입 코드는 246이다.
- [ ] **Step 2:** `remote.zig`에서 Task 5의 UTC, 풀 초기화, unsigned, 큰 Decimal 조회 검사를 순수 Zig 드라이버로 반복한다.
- [ ] **Step 3:** 실패를 확인한 뒤 구현한다. 검증된 컬럼 코드와 flags를 배열에 담아 `rowData`에 넘긴다. `login`과 `reset` 뒤, 그리고 로컬 소켓 연결 뒤에 시간대를 설정한다.
- [ ] **Step 4:** `python3 tools/tls_watch.py`가 출력한 새 해시로 `local`만 갱신한다. `upstream` 항목은 건드리지 않는다. 다시 실행하면 종료 코드 0이어야 한다.
- [ ] **Step 5:** `check-remote.sh mysql`, `check-remote.sh mariadb`를 동시에 돌리고, 이어서 `ORM_TLS12=1`로 둘을 동시에 돌린다. Expected: 모두 종료 코드 0.
- [ ] **Step 6:** 커밋 `feat: support extended field types in native MySQL`.

### Task 7: DuckDB

**Files:** Modify `src/duckdb.zig`, `examples/integration/duckdb.zig`.

- [ ] **Step 1:** `duckdb.zig` 예제에서 `verify`를 부른다. DuckDB 고유 `ENUM` 컬럼, `UTINYINT`, 폭이 다른 네 Decimal(4, 9, 18, 38자리), `UBIGINT` 최댓값의 `IntegerOutOfRange`, `TIMESTAMPTZ` 읽기의 `ColumnType`도 확인한다.
- [ ] **Step 2:** 실패를 확인한 뒤 구현한다. 타입 번호는 1.4.3의 `duckdb.h`와 대조한다. UUID는 `duckdb_create_uuid`와 `duckdb_bind_value`로, Decimal은 `duckdb_bind_decimal`로 보낸다. UUID 결과는 최상위 비트가 뒤집힌 hugeint다. enum 이름은 읽은 즉시 태그로 바꾸고 `duckdb_free`로 해제한다.
- [ ] **Step 3:** `zig build duckdb -Dduckdb-lib=DIR` 실행. Expected: `DuckDB CRUD passed`.
- [ ] **Step 4:** 커밋 `feat: support extended field types in DuckDB`.

### Task 8: 문서, 버전, 전체 검증

**Files:** Modify `README.md`, `README.ko.md`, `CHANGELOG.md`, `docs/usage.md`, `docs/errors.md`, `docs/compatibility.md`, `docs/native.md`, `docs/roadmap.md`, `build.zig.zon`, `src/root.zig`, `examples/quickstart/src/compat.zig`. Create `examples/types.zig`. Modify `build.zig`.

- [ ] **Step 1:** 설계의 `Users` 모델을 SQLite로 실행하는 `examples/types.zig`를 만들고 `zig build example`에 넣는다. `compat.zig`에 새 타입의 소비자 계약 테스트를 추가한다.
- [ ] **Step 2:** `docs/usage.md`에 타입 표와 한계를 적는다: 서버 반올림, `.utc`, DuckDB `TIMESTAMPTZ`, SQLite Decimal, JSON을 검증하지 않는 컬럼, MySQL 비엄격 모드. `errors.md`에 새 오류 8개를 적는다. README의 "Model fields support" 문장을 새 목록과 링크로 바꾼다.
- [ ] **Step 3:** `build.zig.zon`과 `orm.version`을 3.6.0으로 올린다. 태그와 릴리스는 만들지 않는다. README의 설치 URL은 릴리스 전까지 3.5.0으로 둔다.
- [ ] **Step 4:** 동시에 실행한다: `zig build test`, `SHARD=1/4`~`4/4 sh check-types.sh`, `zig build example board`, `zig fmt --check build.zig build.zig.zon src examples`, `python3 tools/tls_watch.py`, 퀵스타트의 `zig build run test`. Expected: 모두 종료 코드 0.
- [ ] **Step 5:** 다른 작업 없이 `python3 -B tools/regression.py <cd202c0의 src>`와 `zig build bench -Doptimize=ReleaseFast`를 차례로 실행한다. Expected: regression 종료 코드 0, 준비된 INSERT 중앙값이 raw 대비 10% 이내.
- [ ] **Step 6:** 커밋 `docs: describe extended field types (v3.6.0)`.
