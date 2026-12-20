# Architecture decision 001 · Typed relational core

Use Zig 0.17.1. Model(table, Row) derives a field enum from the struct. Static statements compile into sentinel-terminated SQL literals. Each operation returns a plan type exposing SQL, parameter tuple and result type. Values only enter the driver at bind time. Validate identifiers with a conservative ASCII grammar. Quote identifiers per dialect and number PostgreSQL parameters in binding order.

Start with equality on one required field for reads and targeted writes. Projection types are anonymous named-field structs. No implicit primary keys, joins, lazy fetches or global allocator. The SQLite adapter owns connections and prepared statements. Text inputs are copied by SQLite and text results are borrowed through the next cursor step or close. Drivers can allocate. Only statement generation promises no runtime allocation.

Keep database capabilities explicit. SQL rendering does not imply tested connectivity. Transactions belong to one connection. Add migration review before destructive DDL. A future document adapter can share field metadata and codecs but needs its own filters, atomicity and consistency model.

Acceptance requires a real in-memory CRUD round trip, projection and null handling, bound hostile text, dialect snapshots and compile rejection of invalid field/value pairs. Measure build time and binary size alongside latency and allocations before claiming zero overhead.

## Connection and result ownership in 3.x

The model owns field selection and the SQL builder derives placeholder
order and statement kind at compile time. A raw application plan remains
valid without kind metadata. The driver binds values at runtime.

Both direct and callback leases reserve a slot through the same queue.
A returned slot stays busy through session cleanup. Failed resets close the
connection before handoff. Manual release cannot infer the outcome of a
query. Use finish to observe reset errors and handle query errors separately.
Never replay an ambiguous commit. A scheduled TLS read reserves the stream
before dispatch. Await or cancel before releasing borrowed buffers.

A cursor borrows its current row. An owned result copies slices into an arena
and a buffer-backed query copies into caller memory. Both paths use the same
field traversal. For fetchOne an empty result needs no row storage. A libpq
result already reports the row count so the collector reserves that many rows.

## 설계 결정

모델은 조회 필드를 결정하고 SQL 빌더는 컴파일 시점에 쿼리 종류와 매개변수
순서를 정합니다. 직접 대여와 콜백은 같은 FIFO 대기열을 사용합니다.
세션 초기화에 실패하면 연결을 닫고 슬롯을 넘깁니다. 커서에서 얻은 문자열은
다음 행을 읽기 전까지만 사용하고, 더 오래 보관하려면 소유 결과나 호출자가
준비한 버퍼를 사용합니다. 비동기 작업을 종료한 뒤 버퍼를 해제하세요.
