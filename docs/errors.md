# Driver errors / 드라이버 오류

[English quickstart](../README.md) · [한국어 시작하기](../README.ko.md)

## Upgrading from generic errors

Some failures that previously returned `WriteFailed`, `ExecFailed`, `PrepareFailed` or `ExecutionFailed` now return more specific errors. Update exhaustive switches and tests. Unrecognized failures still use the operation's fallback error.

기존에 포괄적인 오류 하나만 처리했다면 아래 분류에 맞게 분기와 테스트를 수정하세요. 분류할 수 없는 오류는 기존 작업별 오류로 반환합니다.

| Zig error | Meaning / 의미 | Sources |
| --- | --- | --- |
| `UniqueViolation` | Duplicate key / 키 중복 | SQLite, PostgreSQL, MySQL, MariaDB |
| `NotNullViolation`, `ForeignKeyViolation`, `CheckViolation` | Constraint failed / 제약 조건 위반 | SQLite, PostgreSQL, MySQL, MariaDB |
| `ConstraintViolation` | Other or unspecified constraint / 상세 분류가 없는 제약 조건 위반 | SQLite, DuckDB |
| `SchemaMismatch` | Missing table or column, or changed schema / 테이블·컬럼 누락 또는 스키마 변경 | SQLite, PostgreSQL, MySQL, MariaDB |
| `DatabaseBusy` | Lock conflict or timeout / 잠금 충돌 또는 시간 초과 | SQLite, PostgreSQL, MySQL, MariaDB |
| `ConnectionLost` | Connection interrupted / 연결 끊김 | PostgreSQL, MySQL, MariaDB |
| `IntegerOutOfRange` | Column value does not fit the field / 필드 범위를 넘는 정수 | All |
| `InvalidEnum` | Stored name is not a tag / 모르는 enum 이름 | All |
| `InvalidDecimal` | NaN, infinity or malformed text / 숫자가 아닌 값 | All |
| `DecimalInexact` | Reading would drop decimals / 소수 자릿수 손실 | All |
| `DecimalOverflow` | More than p digits / 전체 자릿수 초과 | All |
| `InvalidDate`, `InvalidTimestamp` | Zero date, infinity or out of range / 0 날짜, 무한대, 범위 초과 | PostgreSQL, MySQL, MariaDB, DuckDB |
| `UtcSessionRequired` | Timestamp field without `.utc = true`. Nothing was sent / `.utc` 설정 없음, 실행 전 중단 | MySQL, MariaDB |
| `UnsafeSqliteConfiguration` | Cannot disable double-quoted string literals / 큰따옴표 문자열 해석을 끌 수 없음 | SQLite |

SQLite now disables [double-quoted string literals](https://sqlite.org/quirks.html#double_quoted_string_literals_are_accepted) for both DML and DDL on every connection. Missing columns in generated filters must fail before any rows change. Upgrade SQLite if opening fails with `UnsafeSqliteConfiguration`. Use bound values or single-quoted SQL literals. SQLite reports several unrelated errors as `SQLITE_ERROR`, so missing names are recognized from the native message when possible.

SQLite는 모든 연결에서 DML과 DDL의 큰따옴표 문자열 해석을 끕니다. 필터에 지정한 컬럼이 실제 테이블에 없으면 데이터를 변경하기 전에 실패합니다. `UnsafeSqliteConfiguration`으로 연결이 실패하면 SQLite를 업데이트하세요. 값은 바인딩하거나 SQL 문자열에 작은따옴표를 사용하세요. SQLite는 여러 오류에 같은 코드를 사용하므로 테이블·컬럼 누락은 원본 메시지로 식별할 수 있을 때 분류합니다.

Conversion errors end the cursor and leave the connection usable. The Pure Zig TLS clients [close it](native.md#errors-and-session-reuse) if more than 1 MiB of rows follows the failed row. They return `ServerError` for server codes without a name above, and `TransactionAborted` for calls after a rejected statement in a transaction.

변환 오류가 나면 커서만 끝나고 연결은 계속 쓸 수 있습니다. 순수 Zig TLS 클라이언트는 실패한 행 뒤에 남은 행이 1MiB를 넘으면 연결을 닫습니다. 위 표에 없는 서버 오류는 `ServerError`로, 트랜잭션에서 문장이 거절된 뒤의 호출은 `TransactionAborted`로 반환합니다.

## Optional diagnostics / 원본 오류 확인

```zig
var detail: orm.Diagnostic = .{};
var db = try orm.Db.open(":memory:");
defer db.close();
db.diagnostic = &detail;

db.exec("SELECT * FROM missing") catch |err| {
    if (detail.code) |code| {
        std.debug.print("SQLite {d} ({s})\n", .{ code.sqlite, @errorName(err) });
    }
    return err;
};
```

Attach one caller-owned snapshot per connection before issuing queries. Keep it alive while any connection copy or cursor can write to it. The last recorded driver failure survives result cleanup and successful calls. Clear it with `detail = .{};` before an operation if you need to distinguish an older failure. Open failures and local validation errors may leave it unchanged.

`code` is optional. Its tags are `.sqlite` (extended code), `.postgres` (five SQLSTATE bytes), `.mysql` (server or Connector/C number) and `.duckdb` (error type). DuckDB preparation can provide only a message. `detail.message()` borrows up to 512 bytes from the snapshot. Check `detail.truncated` before displaying it. Messages can contain user data or SQL. Avoid exposing them in public logs.

연결마다 별도 변수를 두고 모든 연결 복사본과 커서가 사용을 마칠 때까지 유지하세요. 마지막에 기록한 오류는 결과 해제나 성공한 호출 후에도 남습니다. 연결 실패나 로컬 검증 오류는 새 정보를 기록하지 않을 수 있으므로, 이전 오류와 구별하려면 호출 직전에 `detail = .{};`으로 초기화하세요.

`code`에는 드라이버별 원본 코드가 들어가며 없을 수도 있습니다. PostgreSQL은 SQLSTATE 5바이트를 보관합니다. `detail.message()`는 최대 512바이트를 빌려주며 잘림 여부는 `detail.truncated`로 확인합니다. 메시지에 사용자 데이터나 SQL이 포함될 수 있으므로 공개 로그에 그대로 남기지 마세요.

### Common errors in 3.2

`orm.AdmissionError` and `orm.BufferError` name common subsets. Driver and
callback failures can propagate other errors. Use `orm.classifyError(err)`
for broad reporting while retaining the original value for handling.
For example, `.connection` includes both a busy session and a query timeout.
This category alone cannot determine whether retrying is safe.
