# zig-orm

[한국어](#한국어) · [Design](docs/design.md) · [Roadmap](docs/roadmap.md)

Build SQL from Zig structs at compile time. Bind values separately and stream only the fields you select. Early development, targeting [Zig 0.17.1](https://ziglang.org/download/) and system SQLite 3 with development headers.

| Engine | Execution | SQL generation |
| --- | --- | --- |
| SQLite | In-memory CRUD tested | Yes |
| DuckDB | Experimental embedded CRUD (1.4.3) | Positional parameters |
| PostgreSQL | Optional libpq CRUD (17.5) | Numbered parameters |
| CockroachDB | Experimental single-node CRUD (23.1.30) | PostgreSQL plans via libpq |
| MySQL / MariaDB | Prepared CRUD via Connector/C | CRUD and duplicate-key update |

Run from the repository root.

```sh
zig build test
sh check-types.sh
zig build example
```

The [users example](examples/users.zig) creates an in-memory table, inserts Ada, updates her age, reads a projection, deletes the record and prints a PostgreSQL preview.

```zig
const Users = orm.Model("users", struct { id: i64, name: []const u8, age: ?i64 });
const Find = Users.select(.sqlite, &.{ .name, .age }, .id);
var rows = try db.query(Find, .{1});
defer rows.close();
while (try rows.next()) |user| {
    std.debug.print("{s} age {?d}\\n", .{ user.name, user.age });
}
```

Insert arguments follow struct declaration order. Updates take the new value then the filter value. Equality filters require a non-optional field and may match multiple rows. Supported types are i64, f64, bool, []const u8 and their optionals. SQLite copies bound text. Copy returned text before advancing or closing the cursor if you need it later. Use exec only for trusted SQL. Schema matching is checked at execution time.

### Filters and transactions

[Filtered reads](examples/filters.zig) use `find` with a projection and options. Filters combine with AND by default or OR with `.combine = .any`. Bind in filter order, skipping `.is_null` and `.is_not_null`. An empty filter list reads all rows. Use `.order_by`, `.direction` and `.limit` for a bounded result.

[Transfers](examples/transfer.zig) use `try db.transaction(context, callback)`. The callback receives the connection and context. Close cursors before returning. A callback or commit error triggers rollback. Reserve the connection for the callback and avoid nested transactions.

### Caller-owned results

[Batch example](examples/batch.zig) uses `try db.fetchInto(Plan, args, &rows, &text)` to read the entire result. Text (including optional fields) is copied into the byte buffer before each cursor step. Keep both buffers alive and unchanged while reading. Insufficient capacity returns `RowBufferTooSmall` or `TextBufferTooSmall`. Discard partial contents on error. Use a cursor for unbounded results.

### PostgreSQL

Enable system libpq with `-Dpostgres=true`. Pass `-Dpq-lib=/absolute/path/to/lib` if it is outside the linker search path. The [integration example](examples/postgres.zig) runs against a disposable Docker container using a temporary table.

```sh
zig build -Dpostgres=true
sh examples/check-postgres.sh
```

Use `orm.Postgres.open(conninfo)` and `.postgres` plans with `run` and `query`. Binary bindings support BIGINT (i64), DOUBLE PRECISION (f64), BOOLEAN, TEXT and nullable values. VARCHAR results are accepted. Embedded zero bytes in text are rejected. libpq buffers the full result. Close the cursor to free it and invalidate text slices. Only SQLite provides fetchInto.

PostgreSQL supports `try db.transaction(context, callback)`. Nested calls fail with `NestedTransaction`. If a callback catches a server error but leaves the transaction failed, the helper rolls back and returns `TransactionAborted`. A lost connection during commit can return `CommitOutcomeUnknown`. Check persisted state before retrying. The example also exercises deferred constraints.

### Count matches before pagination

Pass the same options to `Users.find` and `Users.count`. The [shared example](examples/totals.zig) reads one row with `total: i64`, including zero for no matches. Filters and binding order stay the same. Sorting and limits apply only to the page. These are separate queries and concurrent writes can change the total.

For the second page of 20 rows, use `.{ .order_by = .name, .tie_breaker = .id, .limit = 20, .offset = 20 }`. Choose a unique tie-breaker for equal names. Both fields use the same direction. A nonzero offset requires an order and a limit. For runtime values use bind_limit and bind_offset. Count ignores the offset.

### MySQL and MariaDB prepared SQL

`Users.onDuplicateUpdate(.mysql, .name)` takes the insert fields in declaration order followed by the name to use on conflict. Any primary or unique key can trigger the update. The [fixture](examples/prepared.zig) runs generated SQL via the server CLI inside isolated Docker containers. Direct CRUD uses the optional MariaDB Connector/C adapter.

```sh
zig build mysql-plans mariadb-plans
sh examples/check-mysql.sh mysql
sh examples/check-mysql.sh mariadb
```

### SQLite, PostgreSQL and DuckDB upserts

`Users.onConflict(.sqlite, &.{.id}, &.{.age})` takes the same arguments as insert. If the ID already exists, only the age changes. Use an empty update list to skip a conflicting insert. The target must match a database primary key or unique constraint. Composite targets are supported. See the [SQLite](examples/users.zig) and [PostgreSQL](examples/postgres.zig) examples.

### Direct MySQL and MariaDB queries

With MariaDB Connector/C installed, set `PREFIX` to its installation directory containing `include/mariadb/mysql.h` and `lib/libmariadb`. The [client example](examples/mysql_client.zig) opens a UTF-8 connection, binds values with prepared statements and checks affected rows. Use `exec` for trusted schema SQL only. The scripts create temporary servers on random loopback ports. For nonstandard installs, set `MARIADB_PLUGIN_DIR` to the directory containing the MySQL authentication plugin.

```sh
zig build -Dmariadb-prefix="$PREFIX"
sh examples/check-client.sh mysql
sh examples/check-client.sh mariadb
```

Use `db.query(Plan, args)` for typed projections and counts. Connector/C buffers the complete result. Close the cursor before closing its connection. Copy text before the next fetch or cursor close. The adapter reads BIGINT into i64, DOUBLE into f64, TINYINT values 0 and 1 into bool, and string or blob columns into byte slices. Nullable fields use Zig optionals.

Use `try db.transaction(context, callback)` with transactional tables such as InnoDB. Propagate statement errors with `try` to roll back the callback. A handled statement error may still allow a commit. Keep DDL and manual transaction control outside the callback. Nested calls return `NestedTransaction`. If the server already ended the transaction, `TransactionEnded` does not guarantee rollback. Check persisted state before retrying an unknown commit outcome.

### Joining two models

The [authors and books example](examples/joins.zig) keeps authors without books.

```zig
const List = Authors.join(.sqlite, Books, .left, .id, .author_id,
    &.{.id}, &.{ .id, .title });
var rows = try db.query(List, .{});
defer rows.close();
```

Both sides may select the same column name. The result exposes `left_id`, `right_id` and `right_title`. A left join makes every right field optional. Use `.inner` for matching rows only. Keys must have the same Zig type after removing optionality. This API currently supports one equality condition across two sources, including self joins.

### Create tables from models

```zig
const Create = Users.createTable(.sqlite, .{ .primary_key = &.{.id} });
_ = try db.run(Create, .{});
```

Review `Create.sql` before execution. Fields map to BIGINT, DOUBLE (DOUBLE PRECISION on PostgreSQL), BOOLEAN and TEXT. Optional fields allow NULL. List several required fields for a composite key. MySQL and MariaDB TEXT keys need custom DDL. The [join example](examples/joins.zig) uses temporary tables. Existing tables cause an error. This operation does not migrate existing schemas.

### Add one nullable column

Compare two declarations of the same table with `const Add = Authors.addColumnFrom(.sqlite, Original);`. Review `Add.sql` and verify the live schema matches Original before calling `try db.run(Add, .{})`. The [example](examples/joins.zig) preserves an existing author with a NULL bio. Compilation rejects dropped or retyped fields, required additions and multiple additions. This check compares Zig fields only. It does not inspect database constraints, record migration history or make repeated execution safe.

### Check live columns before migration

Use `try db.checkColumns(Original)` before applying the change and `try db.checkColumns(Authors)` afterward. MySQL and MariaDB use SHOW COLUMNS on the same connection, including temporary tables. TINYINT(1) matches BOOLEAN and BIGINT(20) matches BIGINT. PostgreSQL resolves the quoted table name through the current search path, including temporary tables. The [example](examples/joins.zig) checks live column names, declared SQL types and NOT NULL flags against the model. Column order is ignored. This strict check expects the declarations produced by createTable, so SQLite INTEGER and BIGINT are distinct. It excludes SQLite hidden columns and, outside DuckDB, generated columns and does not validate keys, indexes, defaults or constraints beyond nullability. It does not lock the schema across calls.

### Compile-time SELECT checks

```zig
const Find = Books.checkedSelect(.postgres,
    "SELECT title, id FROM books WHERE author_id = ? AND id >= ?");
var matches = try db.query(Find, .{ 1, 10 });
defer matches.close();
```

The [shared example](examples/joins.zig) uses a literal SELECT on one model. List fields explicitly. Optional WHERE comparisons support `=`, `<>`, `<`, `<=`, `>` and `>=` plus `IS NULL` and `IS NOT NULL`. Combine AND and OR with parentheses. AND binds more tightly than OR by default. For example, `(bio IS NULL OR id = ?) AND id <> ?` applies the exclusion to both alternatives. NULL checks consume no arguments. Bind each value with `?` even on PostgreSQL. The compiler checks model names, infers the result and argument types, and generates quoted SQL with driver-specific placeholders. Keywords ignore case. Identifiers match the model exactly. Add `ORDER BY id DESC LIMIT 20 OFFSET 20` for an ordered page. One sort field is supported. LIMIT and OFFSET accept unsigned decimal constants or bound u32 values. For `WHERE id >= ? ORDER BY id LIMIT ? OFFSET ?`, pass `.{ min_id, page_size, offset }`. With find, set `.bind_limit = true` or `.bind_offset = true` to bind the corresponding value. OFFSET requires ORDER BY and LIMIT. Wildcards, inline filter values, comments, semicolons and joins are outside this subset. Use checkColumns separately to check the live schema.

### Insert several rows in one statement

```zig
const books = [_]Books.Row{
    .{ .id = 10, .author_id = 1, .title = "Zig" },
    .{ .id = 11, .author_id = 2, .title = null },
};
const Add = Books.insertMany(.sqlite, books.len);
_ = try db.run(Add, Books.batchArgs(books.len, &books));
```

The [shared example](examples/joins.zig) binds each row in field declaration order. The size is fixed at compile time. Use small batches to limit compiler and stack usage. The plan rejects empty batches and more than 65,535 parameters. Your database may impose a lower limit.

### Conditional updates and deletes

```zig
const Move = Books.updateFields(d, &.{ .author_id, .title }, &.{ .id, .author_id });
const changed = try db.run(Move, .{ new_author, title, book_id, previous_author });
```

Bind new values first, then the required equality conditions in order. All conditions must match. The [shared example](examples/joins.zig) also uses `Books.deleteBy(d, &.{ .id, .author_id })` to avoid deleting a reassigned book. These APIs require at least one non-nullable condition field. Multiple rows can match unless the database enforces uniqueness.

### Create an index

```zig
const ByAuthor = Books.createIndex(d, "books_by_author", &.{
    .{ .field = .author_id },
    .{ .field = .id, .direction = .desc },
}, .{});
_ = try db.run(ByAuthor, .{});
```

The [shared example](examples/joins.zig) creates a composite index. Use `.{ .unique = true }` for a unique index. Existing duplicate values may prevent creation. For MySQL and MariaDB TEXT columns, specify a positive character count such as `.{ .field = .label, .prefix = 3 }`. A unique prefix rejects both `abc-one` and `abc-two` coexisting, as the [client example](examples/mysql_client.zig) demonstrates. The server enforces byte limits for the selected character set. Index creation can implicitly commit a transaction on those engines. Run it outside transaction callbacks. `checkColumns` does not inspect indexes.

### CockroachDB compatibility example

Build with the PostgreSQL option above. With the CockroachDB 23.1.30 binary on PATH, run `sh examples/check-cockroach.sh`. Alternatively set `COCKROACH` to its executable path. The script starts an ephemeral in-memory node on random loopback ports without TLS or authentication and stops it on exit. Use an isolated development machine.

The [example](examples/cockroach.zig) uses `orm.Postgres` and `.postgres` plans for batch insertion, nullable reads, updates, deletes and callback rollback. It enables temporary tables for its session. Multi-node transactions and catalog checks are unverified.

### PostgreSQL and CockroachDB serialization retries

Use `try db.transactionRetry(3, context, callback)` for up to three attempts including the first. The adapter maps SQLSTATE 40001 to `error.SerializationFailure`. Only this error triggers immediate replay of the entire callback on an idle connection. Zero attempts is invalid. Other failures, including uncertain commits, return immediately. Plain `transaction` still runs once.

Propagate database errors and reserve `SerializationFailure` for the driver. Keep external effects such as sending email outside the callback. Database rollback does not undo changes to Zig state. The [retry example](examples/retry.zig) tests exhaustion, eventual success and a non-retryable duplicate key using server-generated failures.

### Embedded DuckDB

Point `zig build duckdb -Dduckdb-lib=/absolute/library/directory` at the directory containing the DuckDB 1.4.3 shared library. The [in-memory example](examples/duckdb.zig) opens `orm.DuckDb.open(":memory:")` and uses `.duckdb` plans. Prepared inserts, checked pagination, updates, deletes and a 5,000-row scan are covered. Query results are materialized. Copy text before advancing the cursor and close cursors before the database. Use `db.checkColumns(Items)` to compare names, types and nullability via DuckDB's table metadata. Text maps to VARCHAR. The example checks both sides of a nullable-column migration and runs a left join. Missing tables may surface as driver errors. Use `try db.transaction(context, callback)` for atomic writes. Inside the callback use only its connection argument, propagate errors and close cursors before returning. Nested calls on the callback handle return `NestedTransaction`. A failed callback triggers rollback. If a caught constraint error leaves DuckDB in an aborted state, a pre-commit probe detects it and returns `TransactionAborted` after rollback. The [batch upsert example](examples/upsert.zig) covers both selective updates and skipped duplicates.

### Batch upserts

```zig
const Save = Stock.onConflictMany(d, batch.len, &.{ .shop, .item }, &.{.qty});
_ = try db.run(Save, Stock.batchArgs(batch.len, &batch));
```

On SQLite, PostgreSQL and DuckDB, the [stock example](examples/upsert.zig) inserts new rows and updates only the quantity for an existing shop and item. An empty update list skips conflicts. Supply each key at most once per batch because engines handle repeated keys within one statement differently.

For MySQL 8.4 and MariaDB 11.4, use `Stock.onDuplicateMany(d, batch.len, &.{.qty})` with the same batch arguments. Each collision uses that row's incoming quantity. Any unique key may trigger the update. Select the matching dialect because MySQL uses an incoming row alias and MariaDB uses VALUES. A changed row counts as two affected rows on the example connection.

## 한국어

Zig 구조체에서 컴파일 시점에 SQL을 만들고 실행할 때 값을 바인딩합니다. 조회할 필드를 선택하면 해당 필드만 담은 결과 타입이 생성됩니다. 초기 개발 단계이며 Zig 0.17.1과 SQLite 3 개발 헤더 및 라이브러리가 필요합니다.

SQLite와 PostgreSQL에서 CRUD를 실행할 수 있습니다. MySQL과 MariaDB에서는 MariaDB Connector/C를 통해 Zig에서 직접 삽입, 조회, 수정, 삭제할 수 있습니다. [로드맵](docs/roadmap.md)에 관계형 DB 드라이버를 먼저 추가하고 이후 MongoDB와 Redis를 별도 API로 실험하는 계획을 정리했습니다.

저장소 루트에서 `zig build test`로 테스트하고 `zig build example`로 [예제](examples/users.zig)를 실행하세요. 메모리 DB에 Ada를 등록하고 나이를 수정한 뒤 이름과 나이만 조회합니다. 데이터를 삭제한 다음 PostgreSQL용 SQL을 출력합니다.

- 삽입 값은 구조체 선언 순서대로 전달합니다. 수정할 때는 새 값과 조건 값을 차례로 전달합니다.
- 조건은 필수 필드 하나에 대한 동등 비교입니다. 조건과 일치하는 모든 행이 수정되거나 삭제될 수 있습니다.
- i64, f64, bool, []const u8 및 각 타입의 옵셔널을 지원합니다. 실제 DB 스키마와 일치하는지는 실행 시 확인합니다.
- SQLite가 입력 문자열을 복사합니다. 조회한 문자열을 계속 사용하려면 다음 행으로 이동하거나 커서를 닫기 전에 복사하세요. exec에는 신뢰할 수 있는 SQL만 전달하세요.

### 복합 조건과 트랜잭션

[조건 조회 예제](examples/filters.zig)는 나이와 ID로 필터링한 뒤 나이가 가장 많은 한 명을 조회합니다. `find`는 기본적으로 AND를 사용하며 `.combine = .any`로 OR를 선택할 수 있습니다. 조건이 없으면 전체를 조회합니다. 값은 필터 순서대로 넣되 `.is_null`과 `.is_not_null`은 건너뜁니다.

[송금 예제](examples/transfer.zig)는 수취인이 없으면 출금을 취소합니다. `db.transaction(context, callback)`은 콜백이나 커밋이 실패하면 롤백합니다. 콜백에서 연결을 독점하고 반환 전에 커서를 닫으세요. 중첩 트랜잭션은 지원하지 않습니다.

### 호출자가 제공하는 버퍼로 조회

[일괄 조회 예제](examples/batch.zig)는 `try db.fetchInto(Plan, args, &rows, &text)`로 결과 전체를 읽습니다. 문자열은 다음 행으로 이동하기 전에 바이트 버퍼에 복사하므로 DB를 닫은 뒤에도 읽을 수 있습니다. 결과를 사용하는 동안 두 버퍼를 유지하고 덮어쓰지 마세요. 공간이 부족하면 `RowBufferTooSmall` 또는 `TextBufferTooSmall`이 발생합니다. 오류 시 부분 결과는 버리고, 크기를 예측하기 어려운 조회에는 커서를 사용하세요.

### PostgreSQL

시스템 libpq가 있으면 `zig build -Dpostgres=true`로 빌드하세요. 필요한 경우 `-Dpq-lib=/절대경로/lib`를 추가하세요. `sh examples/check-postgres.sh`는 임시 Docker 컨테이너에서 [예제](examples/postgres.zig)를 검증한 뒤 컨테이너를 삭제합니다.

`orm.Postgres.open(conninfo)`로 연결하고 `.postgres` 쿼리를 `run` 또는 `query`에 전달하세요. BIGINT, DOUBLE PRECISION, BOOLEAN, TEXT와 각 타입의 NULL을 지원하며 VARCHAR도 읽습니다. 문자열 안의 0 바이트는 거부합니다. libpq가 결과 전체를 메모리에 보관하므로 커서를 닫기 전에 필요한 문자열을 복사하세요. fetchInto는 현재 SQLite 전용입니다.

PostgreSQL에서도 `try db.transaction(context, callback)`을 사용할 수 있습니다. 중첩 호출은 `NestedTransaction`으로 거부합니다. 콜백에서 SQL 오류를 잡아도 서버의 트랜잭션이 실패 상태라면 롤백하고 `TransactionAborted`를 반환합니다. 커밋 중 연결이 끊겨 `CommitOutcomeUnknown`이 발생하면 재시도 전에 저장 여부를 확인하세요. 예제에서 커밋 시점의 제약 조건 위반도 검증합니다.

### 페이지 제한 전 전체 개수

`Users.find`와 `Users.count`에 같은 옵션을 전달할 수 있습니다. [공통 예제](examples/totals.zig)에서 조건과 값의 순서는 유지하고 정렬과 개수 제한을 제외한 전체 건수를 조회합니다. 일치하는 행이 없어도 `total`이 0인 행 하나를 반환합니다. 두 쿼리 사이에 데이터가 바뀌면 결과가 달라질 수 있습니다.

### MySQL과 MariaDB 중복 키 처리

`Users.onDuplicateUpdate(.mariadb, .name)`은 선언 순서대로 삽입 값을 받고 마지막에 충돌 시 사용할 이름을 받습니다. 기본 키나 고유 키 중 하나라도 충돌하면 지정한 필드를 갱신합니다. 위의 세 명령으로 [예제](examples/prepared.zig)를 빌드하고 격리된 Docker 컨테이너에서 각 서버의 준비된 문장을 검증할 수 있습니다.

### SQLite, PostgreSQL, DuckDB의 충돌 처리

`Users.onConflict(.postgres, &.{.id}, &.{.name, .active})`는 insert와 같은 인자를 받습니다. ID가 이미 있으면 이름과 활성 상태만 갱신합니다. 갱신 목록이 비면 해당 충돌을 건너뜁니다. 충돌 대상은 DB의 기본 키 또는 고유 제약 조건과 일치해야 하며 복합 키도 지원합니다.

### 페이지 이동과 정렬

20개씩 조회할 때 두 번째 페이지에는 `.{ .order_by = .name, .tie_breaker = .id, .limit = 20, .offset = 20 }`을 사용합니다. 이름이 같은 행의 순서가 일정하도록 고유한 ID를 보조 정렬 키로 지정하세요. 두 필드의 정렬 방향은 같습니다. 0이 아닌 offset에는 order_by와 limit이 필요합니다. 실행 시 값을 전달하려면 bind_limit과 bind_offset을 사용하세요. count는 페이지 제한을 무시합니다.

### MySQL과 MariaDB 직접 연결

MariaDB Connector/C 설치 경로를 `PREFIX`로 지정하고 위의 직접 연결 명령을 실행하세요. [클라이언트 예제](examples/mysql_client.zig)는 임시 서버에 연결해 매개변수를 바인딩하고 변경된 행 수를 검증합니다. MySQL 인증 플러그인 경로가 기본값과 다르면 `MARIADB_PLUGIN_DIR`을 설정하세요. `exec`에는 신뢰할 수 있는 스키마 SQL만 전달하세요.

`db.query(Plan, args)`로 선택한 필드와 전체 건수를 조회합니다. Connector/C가 결과 전체를 메모리에 보관합니다. 문자열은 다음 행을 읽거나 커서를 닫기 전에 복사하고, 연결보다 커서를 먼저 닫으세요. BIGINT는 i64, DOUBLE은 f64, TINYINT의 0과 1은 bool, 문자열과 BLOB은 바이트 슬라이스로 읽습니다. NULL을 허용하는 필드는 옵셔널로 선언하세요.

MySQL과 MariaDB에서도 InnoDB 같은 트랜잭션 지원 테이블에 `try db.transaction(context, callback)`을 사용하세요. 콜백에서 SQL 오류를 처리한 뒤 성공을 반환하면 일부 변경이 커밋될 수 있으므로 롤백이 필요하면 `try`로 오류를 전달하세요. 중첩 호출은 거부됩니다. DDL과 직접적인 트랜잭션 제어는 콜백 밖에서 실행하세요. 서버가 먼저 트랜잭션을 끝내면 `TransactionEnded`를 반환하며 롤백 여부는 보장되지 않습니다. 커밋 결과가 불명확하면 재시도 전에 저장 상태를 확인하세요.

### 두 모델 조인

[저자와 책 예제](examples/joins.zig)는 `Authors.join(.sqlite, Books, .left, .id, .author_id, &.{.id}, &.{ .id, .title })`로 책이 없는 저자도 조회합니다. 결과의 `left_id`와 `right_id`로 각 테이블의 ID를 구분합니다. LEFT JOIN의 오른쪽 필드는 모두 옵셔널이며, 일치하는 행만 필요하면 `.inner`를 사용하세요. 옵셔널을 제외한 조인 키 타입이 같아야 합니다. 현재 셀프 조인을 포함해 두 대상 사이의 동등 조건 하나를 지원합니다.

### 모델에서 테이블 만들기

`Users.createTable(.sqlite, .{ .primary_key = &.{.id} })`로 생성한 SQL을 확인한 뒤 `db.run(Create, .{})`으로 실행하세요. 옵셔널 필드에만 NULL을 허용합니다. 기본 키 목록에 여러 필드를 넣으면 복합 키가 됩니다. MySQL과 MariaDB의 TEXT 기본 키에는 별도 DDL이 필요합니다. [조인 예제](examples/joins.zig)는 임시 테이블을 사용합니다. 기존 테이블이 있으면 오류를 반환하며 스키마를 자동 변경하지 않습니다.

### 기존 테이블에 옵셔널 컬럼 추가

같은 테이블의 이전 모델과 새 모델을 `Authors.addColumnFrom(.sqlite, Original)`로 비교합니다. 생성된 SQL과 실제 DB가 이전 모델에 맞는지 확인한 뒤 한 번만 실행하세요. [예제](examples/joins.zig)는 기존 저자의 소개를 NULL로 보존하고 새 저자의 소개를 저장합니다. 필드 삭제와 타입 변경, 필수 필드 추가, 여러 컬럼의 동시 추가는 컴파일 단계에서 거부합니다. 실제 DB 제약 조건 확인과 마이그레이션 이력 관리는 포함하지 않습니다.

### 실제 컬럼 확인

MySQL과 MariaDB는 같은 연결에서 SHOW COLUMNS로 임시 테이블까지 검사합니다. TINYINT(1)은 BOOLEAN으로, BIGINT(20)은 BIGINT로 인식합니다. PostgreSQL은 현재 연결의 검색 경로에서 임시 테이블을 포함해 모델 이름에 해당하는 테이블을 찾습니다.

[예제](examples/joins.zig)처럼 변경 전에 `try db.checkColumns(Original)`, 변경 후에 `try db.checkColumns(Authors)`를 호출합니다. 컬럼 순서와 무관하게 이름, 선언 타입, NOT NULL 여부를 비교합니다. createTable이 만든 선언을 기준으로 하므로 INTEGER와 BIGINT를 구별합니다. SQLite의 숨김 컬럼, DuckDB 외 DB의 생성 컬럼과 키, 인덱스, 기본값은 검사하지 않습니다. 두 호출 사이의 스키마 변경을 막지는 않습니다.

### SELECT 컴파일 시점 검사

[공통 예제](examples/joins.zig)의 `Books.checkedSelect`는 하나의 모델에서 명시한 필드만 조회합니다. WHERE에서 `=`, `<>`, `<`, `<=`, `>`, `>=` 비교와 `IS NULL`, `IS NOT NULL`을 지원합니다. AND와 OR를 함께 쓰면 AND가 우선합니다. `(bio IS NULL OR id = ?) AND id <> ?`처럼 괄호로 묶으면 두 조건 모두에 ID 제외 조건이 적용됩니다. NULL 검사에는 인자를 전달하지 않습니다. PostgreSQL에서도 값은 `?`로 표시합니다. 컴파일러가 모델과 대조해 결과와 인자 타입을 추론하고 DB에 맞는 SQL을 생성합니다. 키워드는 대소문자를 구분하지 않지만 테이블과 필드 이름은 모델과 일치해야 합니다. `ORDER BY id DESC LIMIT 20 OFFSET 20`처럼 한 필드로 정렬하고 페이지를 지정할 수 있습니다. LIMIT과 OFFSET에는 음수가 아닌 10진 정수 상수 또는 u32 인자 `?`를 사용할 수 있습니다. `WHERE id >= ? ORDER BY id LIMIT ? OFFSET ?`에는 `.{ min_id, page_size, offset }`을 전달하세요. find에서는 `.bind_limit`과 `.bind_offset`으로 지정합니다. OFFSET에는 ORDER BY와 LIMIT이 필요합니다. 별표, WHERE의 리터럴 값, 주석, 세미콜론, JOIN은 지원하지 않습니다. 실제 DB 스키마 검사는 `checkColumns`로 별도 실행합니다.

### 여러 행을 한 문장으로 삽입

[공통 예제](examples/joins.zig)에서 `Books.insertMany(d, books.len)`은 INSERT 한 문장을 만들고 `Books.batchArgs(books.len, &books)`는 각 행의 값을 필드 선언 순서대로 묶습니다. 행 수는 컴파일 시점에 정합니다. 컴파일 비용과 스택 사용량을 줄이려면 작은 배치로 나누세요. 빈 배치와 매개변수 65,535개 초과는 거부하며 DB에 따라 더 낮은 한도가 적용됩니다.

### 여러 조건으로 수정·삭제

`Books.updateFields(d, &.{ .author_id, .title }, &.{ .id, .author_id })`에는 새 저자와 제목을 먼저 전달하고 책 ID와 기존 저자를 순서대로 전달합니다. 모든 조건이 일치하는 행만 바뀝니다. [공통 예제](examples/joins.zig)는 저자가 바뀐 뒤 이전 저자 조건으로 수정하거나 삭제하면 대상이 0건임을 확인합니다. 조건에는 NULL을 허용하지 않는 필드가 하나 이상 필요하며 고유 제약이 없으면 여러 행이 일치할 수 있습니다.

### 인덱스 생성

[공통 예제](examples/joins.zig)는 `Books.createIndex`로 저자 ID는 오름차순, 책 ID는 내림차순인 복합 인덱스를 생성합니다. 마지막 인자에 `.{ .unique = true }`를 지정하면 고유 인덱스를 만들며 기존 데이터에 중복이 있으면 실패할 수 있습니다. MySQL과 MariaDB의 TEXT 인덱스에는 `.{ .field = .label, .prefix = 3 }`처럼 양의 정수로 문자 수를 지정하세요. [클라이언트 예제](examples/mysql_client.zig)에서 고유 인덱스는 앞 세 글자가 같은 `abc-one`과 `abc-two`의 중복 저장을 거부합니다. 문자셋에 따른 바이트 한도는 서버가 검사합니다. 인덱스 생성이 암묵적 커밋을 일으킬 수 있으므로 트랜잭션 콜백 밖에서 실행하세요. `checkColumns`는 인덱스를 검사하지 않습니다.

### CockroachDB 호환성 예제

PostgreSQL 옵션으로 빌드한 뒤 CockroachDB 23.1.30 실행 파일을 PATH에 두거나 `COCKROACH`에 경로를 지정하고 `sh examples/check-cockroach.sh`를 실행하세요. 이 스크립트는 로컬 임의 포트에서 인증과 TLS 없이 메모리 전용 노드를 실행한 뒤 종료하므로 격리된 개발 환경에서 사용하세요.

[예제](examples/cockroach.zig)는 기존 PostgreSQL 어댑터와 쿼리를 재사용합니다. 임시 테이블에서 일괄 삽입, NULL 조회, 수정, 삭제, 롤백을 검증합니다. 다중 노드 트랜잭션과 카탈로그 검사는 검증하지 않았습니다.

### PostgreSQL과 CockroachDB 직렬화 실패 재시도

`try db.transactionRetry(3, context, callback)`은 첫 실행을 포함해 최대 세 번 시도합니다. SQLSTATE 40001에 해당하는 `error.SerializationFailure`가 전달되고 연결이 유휴 상태일 때만 콜백 전체를 즉시 다시 실행합니다. 0회는 허용하지 않으며 커밋 결과가 불확실하거나 다른 오류가 발생하면 재시도하지 않습니다. 기존 `transaction`은 한 번만 실행합니다.

콜백에서는 DB 오류를 그대로 전달하고 직접 `SerializationFailure`를 반환하지 마세요. 롤백해도 Zig 변수의 변경이나 메일 발송은 취소되지 않으므로 외부 작업은 성공 후에 실행하세요. [재시도 예제](examples/retry.zig)에서 횟수 소진, 재시도 성공, 중복 키 오류를 검증합니다.

### 내장 DuckDB

DuckDB 1.4.3 공유 라이브러리가 있는 디렉터리를 지정해 `zig build duckdb -Dduckdb-lib=/절대경로`를 실행하세요. [메모리 DB 예제](examples/duckdb.zig)는 `orm.DuckDb.open(":memory:")`와 `.duckdb` 쿼리로 일괄 삽입, 페이지 조회, 수정, 삭제, 5천 행 읽기를 검증합니다. 결과는 메모리에 보관합니다. 문자열을 유지하려면 다음 행을 읽기 전에 복사하고 DB보다 커서를 먼저 닫으세요. `db.checkColumns(Items)`로 이름, 타입, NULL 허용 여부를 비교합니다. 문자열은 VARCHAR에 대응합니다. 예제는 옵셔널 컬럼 추가 전후를 검사하고 LEFT JOIN을 실행합니다. 테이블이 없으면 드라이버 오류가 발생할 수 있습니다. 여러 변경을 함께 처리하려면 `try db.transaction(context, callback)`을 사용하세요. 콜백에 전달된 연결만 사용하고 오류를 전파하며 반환 전에 커서를 닫으세요. 전달된 연결로 중첩 호출하면 `NestedTransaction`이 발생합니다. 콜백 실패 시 롤백합니다. 제약 조건 오류를 잡은 뒤에도 DuckDB가 중단 상태라면 커밋 전 검사에서 이를 감지해 롤백하고 `TransactionAborted`를 반환합니다. [일괄 저장 예제](examples/upsert.zig)에서 충돌 시 일부 필드만 갱신하거나 해당 행을 건너뛰는 방법을 확인할 수 있습니다.

### 여러 행의 충돌 처리

SQLite, PostgreSQL, DuckDB에서 `Stock.onConflictMany(d, batch.len, &.{ .shop, .item }, &.{.qty})`를 사용할 수 있습니다. [재고 예제](examples/upsert.zig)는 새 행을 추가하고 매장과 상품이 일치하면 수량만 갱신합니다. 갱신 필드 목록을 비우면 충돌한 행을 건너뜁니다. 한 문장 안의 중복 키는 DB마다 처리 방식이 다르므로 배치 안에서 같은 키는 한 번만 전달하세요.

### MySQL과 MariaDB의 일괄 갱신

[재고 예제](examples/upsert.zig)에서 `Stock.onDuplicateMany(d, batch.len, &.{.qty})`는 기본 키나 고유 키가 충돌하면 입력 행마다 해당 수량을 반영합니다. MySQL 8.4는 행 별칭, MariaDB 11.4는 VALUES를 사용하므로 서버에 맞는 방언을 선택하세요. 예제 연결에서 기존 행 하나를 변경하면 영향받은 행 수는 2로 계산됩니다.
