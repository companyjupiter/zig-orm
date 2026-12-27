# 쿼리와 드라이버 사용법

[설치 방법](../README.ko.md) · [English](guide.md) · [오류 처리](errors.md)

명령은 저장소 루트에서 실행하세요. 컴파일 시점에는 Zig 모델을 기준으로 필드를 검사합니다. 실제 DB의 컬럼은 `db.checkColumns(Model)`로 별도 확인하세요.

### 복합 조건과 트랜잭션

[조건 조회 예제](../examples/filters.zig)는 나이와 ID로 필터링한 뒤 나이가 가장 많은 한 명을 조회합니다. `find`는 기본적으로 AND를 사용하며 `.combine = .any`로 OR를 선택할 수 있습니다. 조건이 없으면 전체를 조회합니다. 값은 필터 순서대로 넣되 `.is_null`과 `.is_not_null`은 건너뜁니다.

[송금 예제](../examples/transfer.zig)는 수취인이 없으면 출금을 취소합니다. `db.transaction(context, callback)`은 콜백이나 커밋이 실패하면 롤백합니다. 콜백에서 연결을 독점하고 반환 전에 커서를 닫으세요. 중첩 트랜잭션은 지원하지 않습니다.

### 호출자가 제공하는 버퍼로 조회

[일괄 조회 예제](../examples/batch.zig)는 `try db.fetchInto(Plan, args, &rows, &text)`로 결과 전체를 읽습니다. 문자열은 다음 행으로 이동하기 전에 바이트 버퍼에 복사하므로 DB를 닫은 뒤에도 읽을 수 있습니다. 결과를 사용하는 동안 두 버퍼를 유지하고 덮어쓰지 마세요. 공간이 부족하면 `RowBufferTooSmall` 또는 `TextBufferTooSmall`이 발생합니다. 오류 시 부분 결과는 버리고, 크기를 예측하기 어려운 조회에는 커서를 사용하세요.

### PostgreSQL

시스템 libpq가 있으면 `zig build -Dpostgres=true`로 빌드하세요. 필요한 경우 `-Dpq-lib=/절대경로/lib`를 추가하세요. `sh examples/check-postgres.sh`는 임시 Docker 컨테이너에서 [예제](../examples/integration/postgres.zig)를 검증한 뒤 컨테이너를 삭제합니다.

`orm.Postgres.open(conninfo)`로 연결하고 `.postgres` 쿼리를 `run` 또는 `query`에 전달하세요. BIGINT, DOUBLE PRECISION, BOOLEAN, TEXT와 각 타입의 NULL을 지원하며 VARCHAR도 읽습니다. 문자열 안의 0 바이트는 거부합니다. libpq가 결과 전체를 메모리에 보관하므로 커서를 닫기 전에 필요한 문자열을 복사하세요. 직접 준비한 버퍼로 읽으려면 `fetchInto`를 사용하세요.

PostgreSQL에서도 `try db.transaction(context, callback)`을 사용할 수 있습니다. 중첩 호출은 `NestedTransaction`으로 거부합니다. 콜백에서 SQL 오류를 잡아도 서버의 트랜잭션이 실패 상태라면 롤백하고 `TransactionAborted`를 반환합니다. 커밋 중 연결이 끊겨 `CommitOutcomeUnknown`이 발생하면 재시도 전에 저장 여부를 확인하세요. 예제에서 커밋 시점의 제약 조건 위반도 검증합니다.

### 페이지 제한 전 전체 개수

`Users.find`와 `Users.count`에 같은 옵션을 전달할 수 있습니다. [공통 예제](../examples/integration/totals.zig)에서 조건과 값의 순서는 유지하고 정렬과 개수 제한을 제외한 전체 건수를 조회합니다. 일치하는 행이 없어도 `total`이 0인 행 하나를 반환합니다. 두 쿼리 사이에 데이터가 바뀌면 결과가 달라질 수 있습니다.

### MySQL과 MariaDB 중복 키 처리

`Users.onDuplicateUpdate(.mariadb, .name)`은 선언 순서대로 삽입 값을 받고 마지막에 충돌 시 사용할 이름을 받습니다. 기본 키나 고유 키 중 하나라도 충돌하면 지정한 필드를 갱신합니다. 아래 명령으로 [예제](../examples/integration/prepared.zig)를 빌드하고 격리된 Docker 컨테이너에서 각 서버의 준비된 문장을 검증할 수 있습니다.

```sh
zig build mysql-plans mariadb-plans
sh examples/check-mysql.sh mysql
sh examples/check-mysql.sh mariadb
```

### SQLite, PostgreSQL, DuckDB의 충돌 처리

`Users.onConflict(.postgres, &.{.id}, &.{.name, .active})`는 insert와 같은 인자를 받습니다. ID가 이미 있으면 이름과 활성 상태만 갱신합니다. 갱신 목록이 비면 해당 충돌을 건너뜁니다. 충돌 대상은 DB의 기본 키 또는 고유 제약 조건과 일치해야 하며 복합 키도 지원합니다.

### 페이지 이동과 정렬

20개씩 조회할 때 두 번째 페이지에는 `.{ .order_by = .name, .tie_breaker = .id, .limit = 20, .offset = 20 }`을 사용합니다. 이름이 같은 행의 순서가 일정하도록 고유한 ID를 보조 정렬 키로 지정하세요. 두 필드의 정렬 방향은 같습니다. 0이 아닌 offset에는 order_by와 limit이 필요합니다. 실행 시 값을 전달하려면 bind_limit과 bind_offset을 사용하세요. count는 페이지 제한을 무시합니다.

### MySQL과 MariaDB 직접 연결

MariaDB Connector/C 설치 경로를 `PREFIX`로 지정하고 아래 명령을 실행하세요. [클라이언트 예제](../examples/integration/mysql_client.zig)는 임시 서버에 연결해 매개변수를 바인딩하고 변경된 행 수를 검증합니다. MySQL 인증 플러그인 경로가 기본값과 다르면 `MARIADB_PLUGIN_DIR`을 설정하세요. `exec`에는 신뢰할 수 있는 스키마 SQL만 전달하세요.

```sh
zig build -Dmariadb-prefix="$PREFIX"
sh examples/check-client.sh mysql
sh examples/check-client.sh mariadb
```

Connector/C를 별도 경로에 설치한 뒤 MySQL 8 인증이 실패하면 `$PREFIX/lib/mariadb/plugin`에 `caching_sha2_password.so`가 있는지 확인하세요. 파일이 있으면 클라이언트 검사 시 `MARIADB_PLUGIN_DIR="$PREFIX/lib/mariadb/plugin"`을 지정하세요. 신뢰할 수 있는 설치 디렉터리만 사용하세요.

`db.query(Plan, args)`로 선택한 필드와 전체 건수를 조회합니다. Connector/C가 결과 전체를 메모리에 보관합니다. 문자열은 다음 행을 읽거나 커서를 닫기 전에 복사하고, 연결보다 커서를 먼저 닫으세요. 모든 폭의 정수, f64로 읽는 FLOAT과 DOUBLE, bool로 읽는 TINYINT의 0과 1, 바이트 슬라이스로 읽는 문자열과 BLOB을 지원합니다. 나머지는 [필드 타입](usage.md#field-types)을 확인하세요. NULL을 허용하는 필드는 옵셔널로 선언하세요.

MySQL과 MariaDB에서도 InnoDB 같은 트랜잭션 지원 테이블에 `try db.transaction(context, callback)`을 사용하세요. 콜백에서 SQL 오류를 처리한 뒤 성공을 반환하면 일부 변경이 커밋될 수 있으므로 롤백이 필요하면 `try`로 오류를 전달하세요. 중첩 호출은 거부됩니다. DDL과 직접적인 트랜잭션 제어는 콜백 밖에서 실행하세요. 서버가 먼저 트랜잭션을 끝내면 `TransactionEnded`를 반환하며 롤백 여부는 보장되지 않습니다. 커밋 결과가 불명확하면 재시도 전에 저장 상태를 확인하세요.

### 두 모델 조인

[저자와 책 예제](../examples/integration/joins.zig)는 `Authors.join(.sqlite, Books, .left, .id, .author_id, &.{.id}, &.{ .id, .title })`로 책이 없는 저자도 조회합니다. 결과의 `left_id`와 `right_id`로 각 테이블의 ID를 구분합니다. LEFT JOIN의 오른쪽 필드는 모두 옵셔널이며, 일치하는 행만 필요하면 `.inner`를 사용하세요. 옵셔널을 제외한 조인 키 타입이 같아야 합니다. 현재 셀프 조인을 포함해 두 대상 사이의 동등 조건 하나를 지원합니다.

`Authors.joinWhere`는 마지막 인자로 필터, 정렬, LIMIT을 받습니다. 필터와 정렬 필드는 `.left`나 `.right`로 테이블을 고릅니다. `on`은 조인 조건이라 LEFT JOIN에서 맞는 책이 없는 저자도 남고, `filters`의 오른쪽 조건은 그런 저자를 뺍니다. 값은 `on`, `filters`, limit, offset 순서로 바인딩하세요. LIMIT은 결합된 행의 수입니다. 부모 수로 제한하려면 [관계 조회](usage.md#filter-and-limit-relations)를 쓰세요. NULL의 정렬 위치는 DB마다 다릅니다.

### 모델에서 테이블 만들기

`Users.createTable(.sqlite, .{ .primary_key = &.{.id} })`로 생성한 SQL을 확인한 뒤 `db.run(Create, .{})`으로 실행하세요. 옵셔널 필드에만 NULL을 허용합니다. 기본 키 목록에 여러 필드를 넣으면 복합 키가 됩니다. MySQL과 MariaDB의 TEXT 기본 키에는 별도 DDL이 필요합니다. [조인 예제](../examples/integration/joins.zig)는 임시 테이블을 사용합니다. 기존 테이블이 있으면 오류를 반환하며 스키마를 자동 변경하지 않습니다.

### 기존 테이블에 옵셔널 컬럼 추가

같은 테이블의 이전 모델과 새 모델을 `Authors.addColumnFrom(.sqlite, Original)`로 비교합니다. 생성된 SQL과 실제 DB가 이전 모델에 맞는지 확인한 뒤 한 번만 실행하세요. [예제](../examples/integration/joins.zig)는 기존 저자의 소개를 NULL로 보존하고 새 저자의 소개를 저장합니다. 필드 삭제와 타입 변경, 필수 필드 추가, 여러 컬럼의 동시 추가는 컴파일 단계에서 거부합니다. 실제 DB 제약 조건 확인과 마이그레이션 이력 관리는 포함하지 않습니다.

### 실제 컬럼 확인

MySQL과 MariaDB는 같은 연결에서 SHOW COLUMNS로 임시 테이블까지 검사합니다. TINYINT(1)은 BOOLEAN으로, BIGINT(20)은 BIGINT로 인식합니다. PostgreSQL은 현재 연결의 검색 경로에서 임시 테이블을 포함해 모델 이름에 해당하는 테이블을 찾습니다.

[예제](../examples/integration/joins.zig)처럼 변경 전에 `try db.checkColumns(Original)`, 변경 후에 `try db.checkColumns(Authors)`를 호출합니다. 컬럼 순서와 무관하게 이름, 선언 타입, NOT NULL 여부를 비교합니다. createTable이 만든 선언을 기준으로 하므로 INTEGER와 BIGINT를 구별합니다. SQLite의 숨김 컬럼, DuckDB 외 DB의 생성 컬럼과 키, 인덱스, 기본값은 검사하지 않습니다. 두 호출 사이의 스키마 변경을 막지는 않습니다.

### SELECT 컴파일 시점 검사

[공통 예제](../examples/integration/joins.zig)의 `Books.checkedSelect`는 하나의 모델에서 명시한 필드만 조회합니다. WHERE에서 `=`, `<>`, `<`, `<=`, `>`, `>=` 비교와 `IS NULL`, `IS NOT NULL`을 지원합니다. AND와 OR를 함께 쓰면 AND가 우선합니다. `(bio IS NULL OR id = ?) AND id <> ?`처럼 괄호로 묶으면 두 조건 모두에 ID 제외 조건이 적용됩니다. NULL 검사에는 인자를 전달하지 않습니다. IN은 괄호 안에 하나 이상의 물음표를 넣고 BETWEEN은 양 끝값을 포함합니다. LIKE는 문자열 패턴 하나를 받습니다. 제외 조건은 `NOT IN`, `NOT BETWEEN`, `NOT LIKE` 또는 필터의 `.negate = true`로 지정합니다. NULL인 행도 포함하려면 `OR bio IS NULL`처럼 명시하세요. 목록 길이는 컴파일 시점에 결정하며 패턴 비교는 DB의 정렬 규칙을 따릅니다. PostgreSQL에서도 값은 `?`로 표시합니다. 컴파일러가 모델과 대조해 결과와 인자 타입을 추론하고 DB에 맞는 SQL을 생성합니다. 키워드는 대소문자를 구분하지 않지만 테이블과 필드 이름은 모델과 일치해야 합니다. `ORDER BY id DESC LIMIT 20 OFFSET 20`처럼 한 필드로 정렬하고 페이지를 지정할 수 있습니다. LIMIT과 OFFSET에는 음수가 아닌 10진 정수 상수 또는 u32 인자 `?`를 사용할 수 있습니다. `WHERE id >= ? ORDER BY id LIMIT ? OFFSET ?`에는 `.{ min_id, page_size, offset }`을 전달하세요. find에서는 `.bind_limit`과 `.bind_offset`으로 지정합니다. OFFSET에는 ORDER BY와 LIMIT이 필요합니다. 별표, WHERE의 리터럴 값, 주석, 세미콜론, JOIN은 지원하지 않습니다. 실제 DB 스키마 검사는 `checkColumns`로 별도 실행합니다.

### 여러 행을 한 문장으로 삽입

[공통 예제](../examples/integration/joins.zig)에서 `Books.insertMany(d, books.len)`은 INSERT 한 문장을 만들고 `Books.batchArgs(books.len, &books)`는 각 행의 값을 필드 선언 순서대로 묶습니다. 행 수는 컴파일 시점에 정합니다. 컴파일 비용과 스택 사용량을 줄이려면 작은 배치로 나누세요. 빈 배치와 매개변수 65,535개 초과는 거부하며 DB에 따라 더 낮은 한도가 적용됩니다.

### 여러 조건으로 수정·삭제

`Books.updateFields(d, &.{ .author_id, .title }, &.{ .id, .author_id })`에는 새 저자와 제목을 먼저 전달하고 책 ID와 기존 저자를 순서대로 전달합니다. 모든 조건이 일치하는 행만 바뀝니다. [공통 예제](../examples/integration/joins.zig)는 저자가 바뀐 뒤 이전 저자 조건으로 수정하거나 삭제하면 대상이 0건임을 확인합니다. 조건에는 NULL을 허용하지 않는 필드가 하나 이상 필요하며 고유 제약이 없으면 여러 행이 일치할 수 있습니다.

### 인덱스 생성

[공통 예제](../examples/integration/joins.zig)는 `Books.createIndex`로 저자 ID는 오름차순, 책 ID는 내림차순인 복합 인덱스를 생성합니다. 마지막 인자에 `.{ .unique = true }`를 지정하면 고유 인덱스를 만들며 기존 데이터에 중복이 있으면 실패할 수 있습니다. MySQL과 MariaDB의 TEXT 인덱스에는 `.{ .field = .label, .prefix = 3 }`처럼 양의 정수로 문자 수를 지정하세요. [클라이언트 예제](../examples/integration/mysql_client.zig)에서 고유 인덱스는 앞 세 글자가 같은 `abc-one`과 `abc-two`의 중복 저장을 거부합니다. 문자셋에 따른 바이트 한도는 서버가 검사합니다. 인덱스 생성이 암묵적 커밋을 일으킬 수 있으므로 트랜잭션 콜백 밖에서 실행하세요. `checkColumns`는 인덱스를 검사하지 않습니다.

### CockroachDB 호환성 예제

PostgreSQL 옵션으로 빌드한 뒤 CockroachDB 23.1.30 실행 파일을 PATH에 두거나 `COCKROACH`에 경로를 지정하고 `sh examples/check-cockroach.sh`를 실행하세요. 이 스크립트는 로컬 임의 포트에서 인증과 TLS 없이 메모리 전용 노드를 실행한 뒤 종료하므로 격리된 개발 환경에서 사용하세요.

[예제](../examples/integration/cockroach.zig)는 기존 PostgreSQL 어댑터와 쿼리를 재사용합니다. 임시 테이블에서 일괄 삽입, NULL 조회, 수정, 삭제, 롤백을 검증합니다. 다중 노드 트랜잭션과 카탈로그 검사는 검증하지 않았습니다.

### PostgreSQL과 CockroachDB 직렬화 실패 재시도

`try db.transactionRetry(3, context, callback)`은 첫 실행을 포함해 최대 세 번 시도합니다. SQLSTATE 40001에 해당하는 `error.SerializationFailure`가 전달되고 연결이 유휴 상태일 때만 콜백 전체를 즉시 다시 실행합니다. 0회는 허용하지 않으며 커밋 결과가 불확실하거나 다른 오류가 발생하면 재시도하지 않습니다. 기존 `transaction`은 한 번만 실행합니다.

콜백에서는 DB 오류를 그대로 전달하고 직접 `SerializationFailure`를 반환하지 마세요. 롤백해도 Zig 변수의 변경이나 메일 발송은 취소되지 않으므로 외부 작업은 성공 후에 실행하세요. [재시도 예제](../examples/integration/retry.zig)에서 횟수 소진, 재시도 성공, 중복 키 오류를 검증합니다.

### 내장 DuckDB

DuckDB 1.4.3 공유 라이브러리가 있는 디렉터리를 지정해 `zig build duckdb -Dduckdb-lib=/절대경로`를 실행하세요. [메모리 DB 예제](../examples/integration/duckdb.zig)는 `orm.DuckDb.open(":memory:")`와 `.duckdb` 쿼리로 일괄 삽입, 페이지 조회, 수정, 삭제, 5천 행 읽기를 검증합니다. 결과는 메모리에 보관합니다. 문자열을 유지하려면 다음 행을 읽기 전에 복사하고 DB보다 커서를 먼저 닫으세요. `db.checkColumns(Items)`로 이름, 타입, NULL 허용 여부를 비교합니다. 문자열은 VARCHAR에 대응합니다. 예제는 옵셔널 컬럼 추가 전후를 검사하고 LEFT JOIN을 실행합니다. 테이블이 없으면 드라이버 오류가 발생할 수 있습니다. 여러 변경을 함께 처리하려면 `try db.transaction(context, callback)`을 사용하세요. 콜백에 전달된 연결만 사용하고 오류를 전파하며 반환 전에 커서를 닫으세요. 전달된 연결로 중첩 호출하면 `NestedTransaction`이 발생합니다. 콜백 실패 시 롤백합니다. 제약 조건 오류를 잡은 뒤에도 DuckDB가 중단 상태라면 커밋 전 검사에서 이를 감지해 롤백하고 `TransactionAborted`를 반환합니다. [일괄 저장 예제](../examples/integration/upsert.zig)에서 충돌 시 일부 필드만 갱신하거나 해당 행을 건너뛰는 방법을 확인할 수 있습니다.

### 여러 행의 충돌 처리

SQLite, PostgreSQL, DuckDB에서 `Stock.onConflictMany(d, batch.len, &.{ .shop, .item }, &.{.qty})`를 사용할 수 있습니다. [재고 예제](../examples/integration/upsert.zig)는 새 행을 추가하고 매장과 상품이 일치하면 수량만 갱신합니다. 갱신 필드 목록을 비우면 충돌한 행을 건너뜁니다. 한 문장 안의 중복 키는 DB마다 처리 방식이 다르므로 배치 안에서 같은 키는 한 번만 전달하세요.

### MySQL과 MariaDB의 일괄 갱신

[재고 예제](../examples/integration/upsert.zig)에서 `Stock.onDuplicateMany(d, batch.len, &.{.qty})`는 기본 키나 고유 키가 충돌하면 입력 행마다 해당 수량을 반영합니다. MySQL 8.4는 행 별칭, MariaDB 11.4는 VALUES를 사용하므로 서버에 맞는 방언을 선택하세요. 예제 연결에서 기존 행 하나를 변경하면 영향받은 행 수는 2로 계산됩니다.

### 조회와 쓰기 규칙

SQLite의 `run`과 `prepareWrite`는 삽입 직후에도 테이블이나 인덱스를 생성하면 변경 행 수로 0을 반환합니다. 트리거가 별도로 쓴 행은 집계에서 제외합니다. [SQLite 통합 테스트](../examples/integration/users.zig)에서 두 반환값을 확인할 수 있습니다.

SQLite, PostgreSQL, DuckDB, MySQL, MariaDB에서 사용자 정의 SQL 문장에 NUL 바이트가 포함되면 `error.InvalidSql`을 반환합니다. MySQL과 MariaDB에서는 exec에 전달한 SQL 주석 안의 NUL도 거부합니다. Connector/C로 바인딩한 바이너리 값에는 0 바이트를 사용할 수 있습니다. [회귀 예제](../examples/integration/plan_text.zig)는 DELETE의 WHERE 조건이 잘려 전체 행이 삭제되는 문제를 검증합니다. 이 검사는 SQL 문장에 적용되며 데이터는 매개변수로 전달하세요.

SQLite 사용자 정의 쿼리에는 문장 하나만 넣으세요. 이전에는 첫 문장만 실행하고 뒤의 명령을 무시할 수 있었습니다. 이제 추가 명령이 있으면 첫 문장을 실행하기 전에 `error.MultipleStatements`를 반환합니다. 관련 쓰기 작업은 트랜잭션 안에서 각각 바인딩하고, `db.exec`는 신뢰할 수 있는 스크립트에만 사용하세요. [SQLite 통합 테스트](../examples/integration/users.zig)에서 확인할 수 있습니다.

- 모델은 정수, `f64`, `bool`, `[]const u8`, enum, `orm.Uuid`, `orm.Date`, `orm.Timestamp`, `orm.Decimal(p, s)`, `orm.Json`, `orm.Blob`, 사용자 정의 타입과 각 타입의 옵셔널을 지원합니다. 컬럼 대응과 한계는 [필드 타입](usage.md#field-types)을 확인하세요. 서버 DB에서 `i64`, `f64`, `bool`, 문자열 외의 타입은 3.6부터 쓸 수 있습니다. 삽입은 필드 선언 순서대로, 수정은 새 값 다음에 조건 값을 전달합니다. 조건에 맞는 모든 행이 수정·삭제될 수 있습니다.
- 외부 입력은 파라미터로 바인딩하세요. `exec`에는 신뢰할 수 있는 SQL만 전달하세요. 조회한 문자열을 보관하려면 다음 행으로 넘어가거나 커서를 닫기 전에 복사하세요.
- 모델과 실제 DB가 일치하는지 확인하려면 `db.checkColumns(Users)`를 실행하세요. 컬럼 이름, 선언 타입, NULL 허용 여부를 검사합니다. 키와 인덱스, 고유성은 별도로 확인하세요.
- SQLite에서 문자열 리터럴은 작은따옴표로 감싸세요. [오류 처리와 호환성 변경](errors.md)을 확인하세요.

`try Users.exists(db, .sqlite, .{ .filters = &.{.{ .field = .id }} }, .{id})`로 일치하는 행이 있는지 확인합니다. [공통 예제](../examples/integration/joins.zig)는 NULL 조건과 ID를 조합합니다. count처럼 정렬과 페이지 제한은 무시하며 상수 하나만 LIMIT 1로 조회한 뒤 커서를 닫습니다. 이후 별도 쓰기 작업의 일관성은 제약 조건이나 트랜잭션으로 보장하세요.

[checkedSelect 예제](../examples/integration/joins.zig)에서 `IN (?, ?)`, `BETWEEN ? AND ?`, `LIKE ?`를 조합할 수 있습니다. 제외 조건은 `NOT IN`, `NOT BETWEEN`, `NOT LIKE` 또는 필터의 `.negate = true`로 지정합니다. NULL인 행도 포함하려면 `OR bio IS NULL`처럼 명시하세요. 물음표마다 왼쪽부터 값을 하나씩 전달하세요. 예를 들어 `id IN (?, ?) AND name LIKE ?`에는 `.{ 1, 2, "A%" }`을 전달합니다.

[커서 페이지 조회](../examples/integration/joins.zig)는 find에 정렬과 개수 제한을 설정하고 두 번째 페이지부터 `.bind_after = true`를 지정합니다. 필터 값, 이전 페이지의 마지막 정렬값, 보조 정렬값이 있다면 그 값, 실행 시 지정하는 개수 제한 순으로 전달하세요. NULL을 허용하지 않고 조합이 고유한 정렬 키를 선택하세요. offset과 함께 사용할 수 없습니다.

[낙관적 잠금 예제](../examples/integration/versioned.zig)의 `Docs.updateVersioned(d, &.{.title}, &.{.id}, .revision)`에 새 제목, ID, 예상 버전을 순서대로 전달하세요. 일치하면 같은 SQL 문장에서 i64 버전을 1 증가시킵니다. 고유 키를 사용하고 모든 쓰기 경로에서 동일한 버전 규칙을 따르세요. 변경 행이 0개이면 행이 없거나 버전이 다르거나 i64 최댓값에 도달한 경우입니다.

삭제 시에도 버전을 확인하려면 `Docs.deleteVersioned(d, &.{.id}, .revision)`에 `.{ id, expected_revision }`을 전달하세요. [예제](../examples/integration/versioned.zig)는 이전 버전의 삭제 요청을 거부하고 현재 버전만 삭제합니다. 변경 행이 0개이면 키 또는 버전이 일치하지 않은 경우입니다. 다른 레코드에 같은 키와 버전 조합을 재사용하지 마세요.

SQLite, PostgreSQL, MySQL, MariaDB 트랜잭션 안에서 `try tx.savepoint("optional_step", context, callback)`으로 일부 작업만 롤백할 수 있습니다. [예제](../examples/integration/savepoints.zig)는 실패한 작업만 취소하고 나머지를 커밋합니다. 외부 트랜잭션이 롤백되면 성공한 작업도 취소됩니다. 서로 다른 이름을 사용하고 암묵적 커밋을 피하며 정리 오류는 상위로 전달하세요.

[런타임 검색](developer.md#runtime-filters)에서 페이지 크기, 오프셋, 커서 값을 실행 시 전달할 수 있습니다. 옵셔널 필터 값을 먼저 모두 넣고 설정에 따라 커서 값, 페이지 크기, 오프셋을 차례로 전달하세요. null은 해당 필터만 생략합니다.

`Books.findDistinct(d, &.{.author_id}, options)` 또는 [SELECT DISTINCT](../examples/integration/joins.zig)로 페이지를 나누기 전에 선택한 컬럼 조합의 중복을 제거합니다. 정렬에는 조회하는 컬럼만 사용하세요. `Books.countDistinct(d, &.{.author_id}, options)`는 페이지 제한을 무시하고 NULL도 한 행으로 포함해 고유한 결과 수를 셉니다.
