# 타입 지원 확대 설계 (목표 버전 3.6.0)

상태: 승인됨 (2026-12-27)

## 의도

기존 PostgreSQL·MySQL·MariaDB 테이블을 SQL 캐스팅 없이 Zig 모델로 읽고 쓰게 한다.
지금은 모든 드라이버에서 쓸 수 있는 타입이 `i64`, `f64`, `bool`, `[]const u8`뿐이고
컬럼 타입이 정확히 같아야 해서 `integer` 컬럼조차 `i64`로 읽지 못한다.

## 목표

- 정수 `i16 i32 i64 u8 u16 u32`, enum, `Uuid`, `Date`, `Timestamp`, `Blob`, `Decimal(p, s)`, `Json`, 사용자 정의 타입과 각각의 optional
- 여섯 드라이버(SQLite, libpq, MySQL C, DuckDB, 순수 Zig PostgreSQL·MySQL)에서 같은 의미
- ORM의 변환 과정에서 값이 조용히 잘리거나 반올림되거나 시간대만큼 어긋나지 않음 (서버가 쓰기 때 하는 반올림은 '쓰기의 한계' 참고)
- 타입 선택은 컴파일 타임에 끝나고 ORM이 새 힙 할당을 하지 않음

## 목표가 아닌 것

- 배열, `u64`, `f32`, 지리 타입, interval, 시간대를 보존하는 타입
- JSON 내부 경로 조회, Decimal 산술 연산
- PostgreSQL `CREATE TYPE ... AS ENUM` 생성
- 조인 필터, 순수 Zig 드라이버의 오류 분류와 32KiB 제한

## 실패로 보는 결과

- 기존 3.x 모델이 컴파일되지 않거나 SQLite 저장 형식이 바뀜
- Decimal이 어느 경로에서든 `f64`를 거침
- 드라이버마다 같은 모델의 의미가 다름

## 검토한 방식

| 방식 | 장단점 | 결정 |
|---|---|---|
| 공통 변환 계층 | 규칙이 한 곳에 있음. 드라이버 6개를 함께 수정해야 함 | 선택 |
| 드라이버마다 타입 추가 | 순차 출시가 쉬움. 규칙이 6번 반복되어 어긋남 | 제외 |
| 사용자 정의 변환만 제공 | 변경이 작음. 기본 타입까지 사용자 몫 | 제외 |

공통 변환 계층과 numeric·JSON 포함은 사용자가 정했다. 아래 세부 규칙은 작성자의 제안이다.

## 구조

`src/types.zig`가 필드 타입을 저장 타입으로 바꾸는 유일한 곳이다.
사용자 정의 타입은 먼저 `Sql` 타입으로 풀고, enum은 이름 문자열로 푼다.
드라이버는 저장 타입의 전송 형식만 안다.
libpq와 순수 Zig PostgreSQL은 바이너리 인코딩을 `src/pg_codec.zig`로 공유한다.
MySQL 계열의 날짜·Decimal 텍스트 변환도 공유 함수로 둔다.

## 타입별 규칙

### 정수

읽을 때는 서버의 모든 정수 폭을 받고 필드 범위를 검사한다. 벗어나면 `IntegerOutOfRange`.
MySQL의 unsigned 컬럼도 같은 방식으로 읽는다. `bool`은 기존 규칙을 유지한다.
`float4` 컬럼은 `f64` 필드로 읽는다.

| Zig | PostgreSQL | MySQL·MariaDB | DuckDB | SQLite |
|---|---|---|---|---|
| i16, u8 | SMALLINT | SMALLINT | SMALLINT | BIGINT |
| i32, u16 | INTEGER | INT | INTEGER | BIGINT |
| i64, u32 | BIGINT | BIGINT | BIGINT | BIGINT |

`identity`와 `insertGenerated`는 `i32`와 `i64`를 받는다. 관계 키는 양쪽 타입이 같은 정수 또는 Uuid를 받는다.
`summarize`는 모든 지원 정수를 받고 Decimal은 컴파일 오류로 막는다.

### enum

태그 이름을 저장한다. 모르는 이름을 읽으면 `InvalidEnum`.
DDL은 PostgreSQL·SQLite `TEXT`, DuckDB `VARCHAR`, MySQL 계열은 가장 긴 이름 길이의 `VARCHAR(n)`.
PostgreSQL은 매개변수 타입을 지정하지 않아 TEXT와 기존 enum 컬럼 모두에 쓸 수 있게 한다.
필터는 `eq`, `ne`, `in_list`, NULL 검사만 허용하고 대소 비교, LIKE, 정렬, 커서는 컴파일 오류로 막는다.
TEXT는 이름순, DB 고유 enum은 선언순이라 같은 모델의 결과가 달라지기 때문이다.
비완전(non-exhaustive) enum은 컴파일 오류다. 정수로 저장하려면 사용자 정의 타입을 쓴다.

### Uuid, Blob, Date

| Zig | PostgreSQL | MySQL·MariaDB | DuckDB | SQLite (변경 없음) |
|---|---|---|---|---|
| Uuid | UUID | BINARY(16) | UUID | BLOB |
| Blob | BYTEA | LONGBLOB | BLOB | BLOB |
| Date | DATE | DATE | DATE | BIGINT |

MySQL의 `CHAR(36)` UUID는 문자열 필드나 사용자 정의 타입으로 읽는다. MariaDB 고유 `UUID` 컬럼은 지원하지 않는다.
MySQL의 0000-00-00과 PostgreSQL·DuckDB의 infinity는 `InvalidDate`.

### Timestamp

UTC 기준 Unix 마이크로초. DDL은 PostgreSQL `TIMESTAMPTZ`, MySQL 계열 `DATETIME(6)`, DuckDB `TIMESTAMP`, SQLite `BIGINT`.

- PostgreSQL `timestamp`(시간대 없음)는 UTC로 간주한다. 매개변수 타입을 지정하지 않아 세션 시간대 변환을 막는다.
- MySQL 계열의 `TIMESTAMP` 컬럼은 세션 시간대로 변환된다. 쓰는 시점에는 컬럼 타입을 알 수 없으므로,
  연결 설정 `.utc = true` 없이 Timestamp 필드를 읽거나 쓰면 실행 전에 `UtcSessionRequired`를 반환한다.
  이 설정은 연결 직후와 세션 초기화 후에 `time_zone = '+00:00'`을 적용한다. 기본값은 false라 기존 앱에 영향이 없다.
- DuckDB의 `TIMESTAMPTZ` 컬럼은 지원하지 않는다. 읽으면 `ColumnType`이고 `checkColumns`도 거부한다.
  쓰기에서는 컬럼을 알 수 없어 세션 시간대로 변환될 수 있음을 문서에 경고한다.
- `.utc`는 MySQL C, 순수 Zig MySQL, RDS IAM 설정에 모두 두고, 초기화를 건너뛰는 경로를 포함해 모든 세션 초기화 뒤에 다시 적용한다.
- 표현할 수 없는 값과 infinity는 `InvalidTimestamp`.

### Decimal(p, s)

`orm.Decimal(10, 2)`는 `{ unscaled: i128 }`인 타입이다. 1 ≤ p ≤ 38, 0 ≤ s ≤ p이며 어기면 컴파일 오류다.
MySQL 계열에서는 서버 한계에 맞춰 s > 30도 컴파일 오류다.
`parse([]const u8)`와 `format`을 제공한다. `f64` 변환은 제공하지 않는다.

- DDL은 서버 DB에서 `DECIMAL(p,s)`(PostgreSQL은 `NUMERIC(p,s)`), SQLite에서 `TEXT`.
- 컬럼의 소수 자릿수가 다르면 정확히 바꿀 수 있을 때만 읽고, 아니면 `DecimalInexact`.
- p자리를 넘으면 읽기와 쓰기 모두 `DecimalOverflow`. NaN과 infinity는 `InvalidDecimal`.
- PostgreSQL은 바이너리 numeric, MySQL 계열은 `NEWDECIMAL` 타입으로 표시한 10진 텍스트, DuckDB는 decimal 값으로 전송한다.
- SQLite의 TEXT 비교는 숫자 순서가 아니므로 `eq`, `ne`, `in_list`, NULL 검사만 허용한다. 대소 비교와 정렬은 컴파일 오류다.
  MySQL 계열에서 일반 문자열로 보내면 비교가 double로 처리될 수 있으므로, 유효 숫자 17자리를 넘는 값의 WHERE 비교를 두 서버와 두 드라이버에서 시험한다.
  SQLite에서 같은 값이 항상 같은 문자열이 되도록 소수 자릿수를 s로 고정하고 음의 0은 쓰지 않는다.

### Json

`orm.Json`은 `{ text: []const u8 }`이며 `Blob`처럼 커서에서 빌려오고 소유 결과에서는 복사된다.
`json.parse(T, allocator)`는 `std.json.Parsed(T)`를 돌려준다. 할당자를 받는 곳은 여기뿐이다.
쓰기 전 문법은 검사하지 않는다. PostgreSQL, MySQL, DuckDB의 JSON 컬럼과 MariaDB의 `JSON` 컬럼은 서버가 검증한다.
SQLite와 MariaDB의 일반 `LONGTEXT` 컬럼은 검증하지 않는다고 문서에 적는다.

- DDL은 PostgreSQL `JSONB`, MySQL `JSON`, MariaDB `JSON`(검증 조건이 붙은 LONGTEXT 별칭), DuckDB `JSON`, SQLite `TEXT`.
- PostgreSQL은 `json`과 `jsonb`를 모두 읽는다. 매개변수만 텍스트 형식으로 보내고 타입은 지정하지 않는다.
  순수 Zig 드라이버도 매개변수별 형식 지정이 필요하다.
- DB마다 동등 비교 의미가 달라 NULL 검사 외의 필터, 정렬, DISTINCT, 키 사용은 컴파일 오류다.
- jsonb는 공백과 키 순서를 보존하지 않는다.

### 사용자 정의 타입

struct 또는 enum이 `Sql`, `toSql`, `fromSql(Sql) !Self`를 선언하면 사용자 정의 타입이다.
`Sql`은 기본 지원 타입이어야 한다(optional과 다른 사용자 정의 타입은 불가). 셋 중 일부만 선언하면 컴파일 오류다.
`fromSql`의 오류는 그대로 전달한다. 필터·정렬 규칙은 `Sql` 타입의 규칙을 따른다.

`toSql`은 두 형태다.

- `toSql(self: Self) Sql`: 값이거나 이미 들고 있는 슬라이스를 돌려준다.
- `pub const sql_buffer_len = N`을 선언하면 `toSql(self: Self, buf: *[N]u8) Sql`: 문자열을 새로 만들 때 쓴다.
  예를 들어 `CHAR(36)` UUID는 N = 36이다. 버퍼는 드라이버의 바인딩 저장 공간에 있고 실행이 끝날 때까지 유효하다.
  이 형태의 타입은 슬라이스를 담을 수 없으며 어기면 컴파일 오류다.

슬라이스를 담는 타입은 소유 결과로 복사할 때 `toSql`, 슬라이스 복사, `fromSql` 순서로 다시 만든다.
따라서 두 함수는 왕복해도 값이 같아야 한다. 슬라이스가 없는 타입은 값으로 복사한다.

## 쓰기의 한계

PostgreSQL, MySQL 계열, DuckDB는 소수 자릿수나 시각 정밀도가 더 작은 컬럼에 쓰면 값을 반올림할 수 있다.
쓰기 때마다 컬럼 정보를 조회하지는 않는다. 이 차이는 `checkColumns`가 찾아내며, 문서에 배포 전 실행을 권한다.

## 그 밖의 영향

- `checkColumns`: DDL과 똑같은지가 아니라 이 모델로 값 손실 없이 읽고 쓸 수 있는지를 검사하도록 바꾼다.
  - 정수: 컬럼이 필드보다 좁으면 쓰기가 실패할 뿐 값은 바뀌지 않으므로 허용한다. MySQL 비엄격 모드의 잘림은 문서에 경고한다.
  - Decimal: 컬럼의 소수 자릿수가 s와 같고 정수부 자릿수가 필드 이상이어야 한다.
  - Timestamp: 마이크로초 정밀도가 필요하다. PostgreSQL `timestamp`, MySQL `TIMESTAMP(6)`도 허용한다.
  - enum: 충분히 긴 문자열 컬럼과 DB 고유 enum을 허용한다. 고유 enum의 태그 목록까지 비교하지는 않는다.
  - Json: PostgreSQL `json`·`jsonb`, MariaDB `LONGTEXT`를 허용한다. MariaDB 여부는 서버 버전으로 판단한다.
  - 기존 타입도 넓은 필드로 좁은 정수 컬럼을 읽는 경우 이제 통과한다.
- `one()`: Decimal과 enum은 값으로 반환할 수 있다. Json, Blob, 슬라이스를 담는 사용자 정의 타입은 계속 막는다.
- AWS Emulator: 정수, enum, 이를 쓰는 사용자 정의 타입만 지원하고 나머지는 컴파일 오류다.
- 전에 `ColumnType`이던 일부 조회가 성공한다. 오류 집합이 늘어난다. 둘 다 CHANGELOG와 errors.md에 적는다.

## 검증

1. 변환 계층: 최솟값, 최댓값, NULL, 범위 초과, 잘못된 전송 길이를 서버 없이 시험한다.
2. 실제 서버: PostgreSQL 17.5, MySQL 8.4.5, MariaDB 11.4.5, DuckDB 1.4.3에서 같은 모델을 왕복한다.
   C 드라이버와 순수 Zig 드라이버를 모두 돌리고, 서버 세션 시간대를 UTC가 아닌 값으로 두고도 확인한다.
3. ORM이 만들지 않은 테이블(serial, timestamptz, uuid, numeric, jsonb, enum 컬럼)을 캐스팅 없이 읽는다.
4. 잘못된 모델이 의도한 메시지로 컴파일에 실패하는지 `check-types.sh`에 추가한다.
5. 기존 테스트 112개, 타입 검사 96개, 소비자 계약과 SQLite 성능 비교를 다시 통과한다.

## 구현자에게 맡기는 것

내부 함수 이름, 파일 안의 배치, 드라이버 작업 순서, 테스트 파일 구성.
