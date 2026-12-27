# 조인과 관계 조회의 필터·정렬·LIMIT 설계

상태: 구현 중. 사용자가 설계 후 바로 구현하고 PR까지 만들도록 요청함 (2026-12-27)

## 목적

목록 화면처럼 일부 행만 필요한 조인과 관계 조회를 원시 SQL 없이, 테이블 전체를 읽지 않고 처리한다.

## 접근 방식

| 방식 | 장점 | 단점 |
| --- | --- | --- |
| **A. 조건을 받는 새 함수 추가 (선택)** | 기존 호출과 SQL이 그대로이고 단일 테이블 필터를 재사용 | 함수가 세 개 늘어남 |
| B. 기존 `join`, `load`에 인자 추가 | 이름이 늘지 않음 | 3.x 호출이 모두 깨짐 |
| C. 부모와 자식을 두 번에 나눠 조회 | SQL이 단순함 | 부모 수만큼 바인딩이 필요하고 두 조회 사이에 데이터가 바뀔 수 있음 |

## API

```zig
const List = Authors.joinWhere(d, Books, .left, .id, .author_id, &.{.id}, &.{ .id, .title }, .{
    .on = &.{.{ .field = .title, .op = .like }},
    .filters = &.{ .{ .left = .{ .field = .id, .op = .gte } }, .{ .right = .{ .field = .id, .op = .is_not_null } } },
    .order_by = &.{ .{ .left = .{ .field = .id } }, .{ .right = .{ .field = .id, .direction = .desc } } },
    .bind_limit = true,
});
var teams = try Roster.loadWhere(db, gpa, d, .{
    .parents = .{ .filters = &.{.{ .field = .label, .op = .like }}, .order_by = .label, .limit = 20 },
    .children = .{ .filters = &.{.{ .field = .name, .op = .is_not_null }}, .order_by = &.{.{ .field = .id }} },
}, .{"r%"});
```

## 동작 규칙

1. **기존 API:** `join`, `joinVia`, `Relation.plan`, `Relation.load`가 만드는 SQL은 한 글자도 바꾸지 않는다.
2. **조인 필터:** 각 필터는 `.left` 또는 `.right`로 테이블을 고른다. 연산자, 괄호, `combine`, 컴파일 검사는 `find`와 같다.
3. **`on`과 `filters`:** `on`은 오른쪽 테이블의 조인 조건이라 LEFT JOIN에서 왼쪽 행이 남는다. `filters`는 WHERE라서
   오른쪽 조건에 맞지 않으면 행이 빠진다.
4. **바인딩 순서:** SQL에 나오는 순서다. 조인은 `on`, `filters`, limit, offset. 관계는 부모 조회의 인자, 자식 필터.
5. **조인의 LIMIT:** 결합된 행의 수다. OFFSET에는 LIMIT과 정렬이 필요하다. 같은 정렬 필드를 두 번 쓰면 컴파일 오류다.
6. **관계의 LIMIT:** 부모의 수다. 부모를 서브쿼리로 고른 뒤 자식을 조인한다. 부모 옵션은 `find`와 같아 `bind_after`도 된다.
   서브쿼리도 부모 키를 마지막 정렬 기준으로 써서, 정렬값이 같은 부모가 페이지 사이에서 빠지거나 반복되지 않게 한다.
7. **관계의 정렬:** 부모 정렬, 부모 키, 자식 정렬 순서다. 부모 키를 항상 넣어 정렬값이 같은 부모가 섞이지 않게 한다.
8. **자식 필터:** 조인 조건이므로 맞는 자식이 없는 부모도 빈 목록으로 남는다. `.one`의 중복 검사는 필터를 통과한 자식만 센다.

## 제외

- 부모마다 자식 수를 제한하기: 윈도 함수가 필요해 별도 설계가 맞다.
- 자식 조건으로 부모 고르기: 지금의 `whereIn`으로 부모를 고를 수 있다.
- 세 테이블 이상 조인, 조인의 집계, 커서 페이지, 실행 중에 켜고 끄는 필터.

## 검증

- 방언별 SQL 전체 비교, 기존 SQL이 그대로인지 비교, 잘못된 옵션의 컴파일 오류
- SQLite, DuckDB, PostgreSQL, MySQL, MariaDB에서 실제 결과 비교. 순수 Zig TLS 드라이버 포함
- 정렬값이 같은 부모, 자식이 없는 부모, NULL, 다대다, 80개 컬럼 모델
