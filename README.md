# zig-orm

[한국어](#한국어) · [Design](docs/design.md) · [Roadmap](docs/roadmap.md)

Build SQL from Zig structs at compile time. Bind values separately and stream only the fields you select. Early development, targeting [Zig 0.17.1](https://ziglang.org/download/) and system SQLite 3 with development headers.

| Engine | Execution | SQL generation |
| --- | --- | --- |
| SQLite | In-memory CRUD tested | Yes |
| PostgreSQL | Pending | Numbered parameters |
| MySQL / MariaDB | Pending | Backticks and positional parameters |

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

## 한국어

Zig 구조체에서 컴파일 시점에 SQL을 만들고 실행할 때 값을 바인딩합니다. 조회할 필드를 선택하면 해당 필드만 담은 결과 타입이 생성됩니다. 초기 개발 단계이며 Zig 0.17.1과 SQLite 3 개발 헤더 및 라이브러리가 필요합니다.

현재 SQLite에서 CRUD를 실행할 수 있습니다. PostgreSQL, MySQL, MariaDB는 SQL 생성까지만 지원합니다. [로드맵](docs/roadmap.md)에 관계형 DB 드라이버를 먼저 추가하고 이후 MongoDB와 Redis를 별도 API로 실험하는 계획을 정리했습니다.

저장소 루트에서 `zig build test`로 테스트하고 `zig build example`로 [예제](examples/users.zig)를 실행하세요. 메모리 DB에 Ada를 등록하고 나이를 수정한 뒤 이름과 나이만 조회합니다. 데이터를 삭제한 다음 PostgreSQL용 SQL을 출력합니다.

- 삽입 값은 구조체 선언 순서대로 전달합니다. 수정할 때는 새 값과 조건 값을 차례로 전달합니다.
- 조건은 필수 필드 하나에 대한 동등 비교입니다. 조건과 일치하는 모든 행이 수정되거나 삭제될 수 있습니다.
- i64, f64, bool, []const u8 및 각 타입의 옵셔널을 지원합니다. 실제 DB 스키마와 일치하는지는 실행 시 확인합니다.
- SQLite가 입력 문자열을 복사합니다. 조회한 문자열을 계속 사용하려면 다음 행으로 이동하거나 커서를 닫기 전에 복사하세요. exec에는 신뢰할 수 있는 SQL만 전달하세요.
