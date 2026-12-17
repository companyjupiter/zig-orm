# SQLite baseline / SQLite 성능 측정

Run `zig build bench -Doptimize=ReleaseFast` from the repository root. To measure the binary separately on macOS use the commands below.

```sh
/usr/bin/time -l zig build bench-bin -Doptimize=ReleaseFast
wc -c zig-out/bin/bench
/usr/bin/time -l zig-out/bin/bench
```

Apple M5 Pro, macOS 26.7.3, system SQLite 3.51.0, Zig 0.17.1. Each run inserts 100,000 two-integer rows into a fresh in-memory table with a primary key. Timing includes preparation, binding, execution and commit in one transaction. Table setup and verification are outside the timer. The [benchmark](../examples/bench.zig) checks every value, row count and sum.

| ns per insert | Run 1 | Run 2 | Run 3 | Median |
| --- | ---: | ---: | ---: | ---: |
| SQLite C API, reused | 269 | 272 | 265 | 269 |
| prepareWrite | 270 | 265 | 275 | 270 |
| run | 725 | 706 | 719 | 719 |

The first local benchmark build took 7.09 seconds with the existing Zig cache. The binary was 400,376 bytes. Peak resident memory for the combined process was 5,799,936 bytes. This includes SQLite and runtime memory. It does not isolate per-query allocations. Tests separately inject allocator failures into owned reads and run 4,000 transactions on four threads sharing two independent SQLite memory connections.

이 결과는 메모리 DB의 단일 트랜잭션 기준입니다. 구문을 재사용한 두 방식의 차이는 측정 편차 이내였습니다. 파일 쓰기, 동일 파일의 잠금 경합, 네트워크 DB의 처리량은 측정하지 않았습니다. CI는 결과의 정확성을 검사하며 실행 시간으로 실패를 판정하지 않습니다.

## Server point reads / 서버 단건 조회

Local Docker on the same Apple M5 Pro, Zig 0.17.1 ReleaseFast, libpq and MariaDB Connector/C 3.4.12. Each server used a temporary table with 64 rows and a BIGINT primary key. Each sample measured 500 sequential loopback reads on an open connection, cycling through keys and checking both row value and cardinality. The ordinary path ran first in each pair. The prepared path includes one prepare and close per 500 reads. Connection setup, pool checks, recovery and fixture creation were outside the timer.

| Server | query, ns/read (3 runs) | prepareRead, ns/read (3 runs) | Median µs/read, ordinary → cached |
| --- | --- | --- | --- |
| PostgreSQL 17.5 | 178526, 185893, 169641 | 179130, 157469, 155620 | 178.5 → 157.5 |
| MySQL 8.4.5 | 320662, 299656, 364687 | 133825, 141990, 201558 | 320.7 → 142.0 |
| MariaDB 11.4.5 | 559280, 373423, 352919 | 191672, 140140, 160506 | 373.4 → 160.5 |

각 값은 500건의 평균이고 표의 마지막 열은 세 평균의 중앙값입니다. 일반 조회와 구문 재사용을 같은 DB 안에서 비교하세요. 네트워크 지연, 실행 순서, 서버 부하에 따라 달라지며 동시 사용자 처리량이나 운영 환경의 지연 시간을 예측하지 않습니다.

Run with Docker, libpq and MariaDB Connector/C installed. Set PREFIX to the Connector/C prefix, and specify the libpq path if needed as described in the [guide](guide.md). CI uses the same correctness checks without a timing threshold.

```sh
zig build -Doptimize=ReleaseFast -Dsqlite=false -Dpostgres=true -Dmariadb-prefix="$PREFIX"
sh examples/check-postgres.sh
sh examples/check-client.sh mysql
sh examples/check-client.sh mariadb
```
