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

## Server pool load

The [shared harness](../examples/load.zig) also runs against disposable Docker fixtures when you set `ORM_ITERATIONS`. Use Zig 0.17.1 with Docker, libpq and MariaDB Connector/C. Set `PREFIX` to the Connector/C installation directory. See the [driver guide](guide.md) for library paths.

서버 부하 검사는 `ORM_ITERATIONS`를 지정하면 실행됩니다. Zig 0.17.1과 Docker, libpq, MariaDB Connector/C가 필요합니다. `PREFIX`는 Connector/C 설치 경로입니다. [드라이버 설정](guide.ko.md)을 참고하세요.

```sh
zig build -Doptimize=ReleaseSafe -Dsqlite=false -Dpostgres=true -Dmariadb-prefix="$PREFIX"
(
  set -e
  export ORM_ITERATIONS=10000 ORM_SOAK_CYCLES=100000
  sh examples/check-postgres.sh
  sh examples/check-client.sh mysql
  sh examples/check-client.sh mariadb
)
```

Each worker checks one bound string per call (`SELECT $1::text` or `SELECT ?`). The timer includes pool wait, connection checks, query execution, result validation and session reset. Pool creation and sorting are outside the timer. Percentiles use the nearest rank across all workers in each run. A separate single-connection loop checks the Zig result allocator after each read. It cannot detect leaks inside native clients or servers. CI runs 50 reads per worker and 100 allocator checks per engine without speed thresholds.

각 스레드는 매번 문자열 하나를 바인딩하고 반환값을 검사합니다. 풀 대기, 연결 확인, 쿼리 실행, 결과 검증, 세션 초기화 시간을 포함하며 풀 생성과 표본 정렬은 제외합니다. 백분위수는 각 실행의 모든 스레드 표본을 합쳐 계산합니다. 별도 연결에서 매회 조회 후 Zig 결과 할당기를 검사합니다. 이 검사는 C 클라이언트나 서버 내부의 메모리 누수까지 감지하지는 않습니다. CI에서는 속도 기준 없이 스레드당 50회 조회와 DB별 100회 할당 검사를 실행합니다.

## Pool contention regression

`Pool.initManaged` used to signal a shared semaphore. A caller returning a slot could acquire the permit again while a queued caller was still waking up. The current implementation reserves the slot for the oldest queued waiter. Only assignment is FIFO. Callbacks on different slots can still finish out of order.

기존 풀은 연결을 돌려준 스레드가 깨어나는 대기자보다 먼저 연결을 다시 얻을 수 있었습니다. 이제 대기열의 첫 요청에 슬롯을 예약합니다. 여러 연결에서 실행되는 쿼리의 완료 순서는 달라질 수 있습니다.

After building the server examples as above, run the following from the repository root. The first command checks ordering without a throughput threshold. The MariaDB stress run shortens **only** the pool admission deadline from 10 seconds to 100 ms. The SQLite command repeats the larger release workload.

위의 서버 예제를 빌드한 뒤 저장소 루트에서 실행하세요. 첫 명령은 속도 기준 없이 대기 순서를 확인합니다. MariaDB 재현 검사는 풀 진입 제한만 10초에서 100ms로 줄입니다. 마지막 명령은 SQLite 릴리스와 같은 횟수로 부하를 줍니다.

```sh
zig test src/root.zig -lc -lsqlite3 --test-filter 'managed pool hands'
ORM_WAIT_MS=100 ORM_ITERATIONS=1000 ORM_SOAK_CYCLES=100 sh examples/check-client.sh mariadb
ORM_ITERATIONS=100000 zig build load -Doptimize=ReleaseSafe
```

MariaDB 11.4.5, 16 workers, four slots, 16,000 attempts per run. Latencies cover the whole pool call including rejected calls. The old run used the pool from `ebbb073` with the same configurable deadline added to the harness.

| Pool | Rejected | Post-admission errors | p99 (ms) | Max (ms) |
|---|---:|---:|---:|---:|
| Shared semaphore | 391 | 0 | 100.22 | 101.03 |
| FIFO | 0 | 0 | 11.04 | 36.79 |

The original failure under the 10-second deadline had no error name. This experiment reproduces a pool admission failure but cannot identify that historical error. Results vary with host scheduling. The short deadline is a stress setting, not a recommended production value.

기존 10초 제한에서 발생한 첫 실패에는 오류 이름이 기록되지 않았습니다. 이 실험으로 풀 진입 실패를 재현했지만 과거 실패의 원인까지 확정할 수는 없습니다. 스케줄링에 따라 결과는 달라지며 100ms는 재현 실험용 설정입니다.

## FIFO handoff latency

The original semaphore let some workers repeatedly reacquire a connection. FIFO spreads queueing across borrowers. With 16 workers and four slots, a call may wait for several earlier calls. Each extra synchronous probe extends the time a slot is occupied. The updated pool uses a successful reset acknowledgement once on a direct handoff within 1 ms. It still checks the driver’s local state. See [pool recovery](usage.md#pool-recovery--연결-복구).

기존 세마포어에서는 일부 스레드가 연결을 연이어 얻을 수 있었습니다. FIFO에서는 대기를 여러 요청이 나누어 부담합니다. 연결 4개를 16개 스레드가 공유할 때 앞선 요청마다 서버에 상태 확인을 보내면 뒤쪽 요청도 그만큼 더 기다립니다. 수정본은 초기화 성공 응답 후 1ms 미만에 인계된 연결에서만 그 응답과 드라이버 상태를 한 번 사용합니다.

Apple M5 Pro, macOS 26.7.3, Docker Engine 29.4.0, Zig 0.17.1 ReleaseSafe. Both builds used the same instrumented `examples/load.zig`. A is v1.0.1 and B is v1.0.2. For each engine, run A/B, B/A, A/B on one local fixture. Each run starts fresh pools at 1, 4 and 16 workers, with 2,000 calls per worker and a 10 s admission deadline. Across both builds, all 756,000 timed calls completed without error. These are new measurements, independent of the historical release runs.

All time columns are milliseconds. The first three p99 columns are end-to-end values in execution order for each build. Checkout includes queueing and health checks. Read includes result verification and cleanup. Return includes session reset and release. Phase values are medians of run means and do not sum to p99. Reads/s is the median throughput. Max is the largest individual latency across all three runs.

두 빌드에 같은 측정 코드를 사용해 DB별로 한 컨테이너에서 기존/수정, 수정/기존, 기존/수정 순으로 실행했습니다. 실행마다 스레드 수별로 새 풀을 만들고 스레드당 2,000건을 조회했습니다. 시간 단위는 ms입니다. 획득(대기 및 연결 확인), 조회(검증 및 결과 해제 포함), 반환(세션 초기화 포함)은 각 실행 평균의 중앙값입니다. 최대값은 세 번의 실행 전체에서 가장 느린 호출입니다.

| Engine | Workers | Build | p99 #1 | #2 | #3 | Median p99 | Checkout | Read | Return | Reads/s | Max |
|:---|---:|:---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| PostgreSQL 17.5 | 1 | v1.0.1 | 1.25 | 1.41 | 1.65 | 1.41 | 0.17 | 0.18 | 0.17 | 1,928 | 6.58 |
| PostgreSQL 17.5 | 1 | v1.0.2 | 0.88 | 1.80 | 0.96 | 0.96 | 0.17 | 0.18 | 0.17 | 1,927 | 11.96 |
| PostgreSQL 17.5 | 4 | v1.0.1 | 1.64 | 1.15 | 1.04 | 1.15 | 0.23 | 0.23 | 0.22 | 5,876 | 11.97 |
| PostgreSQL 17.5 | 4 | v1.0.2 | 1.26 | 1.96 | 0.99 | 1.26 | 0.27 | 0.28 | 0.27 | 4,818 | 12.54 |
| PostgreSQL 17.5 | 16 | v1.0.1 | 9.19 | 11.22 | 5.62 | 9.19 | 2.92 | 0.30 | 0.28 | 4,566 | 38.92 |
| PostgreSQL 17.5 | 16 | v1.0.2 | 2.92 | 4.74 | 4.20 | 4.20 | 1.74 | 0.29 | 0.28 | 6,926 | 34.54 |
| MySQL 8.4.5 | 1 | v1.0.1 | 2.56 | 2.90 | 1.92 | 2.56 | 0.16 | 0.36 | 0.51 | 965 | 17.67 |
| MySQL 8.4.5 | 1 | v1.0.2 | 1.60 | 4.45 | 1.80 | 1.80 | 0.15 | 0.34 | 0.49 | 1,019 | 8.39 |
| MySQL 8.4.5 | 4 | v1.0.1 | 7.38 | 2.78 | 2.39 | 2.78 | 0.29 | 0.66 | 0.94 | 2,111 | 26.28 |
| MySQL 8.4.5 | 4 | v1.0.2 | 2.62 | 2.92 | 3.20 | 2.92 | 0.30 | 0.67 | 0.95 | 2,093 | 24.10 |
| MySQL 8.4.5 | 16 | v1.0.1 | 20.84 | 14.34 | 21.93 | 20.84 | 6.07 | 0.66 | 0.95 | 2,082 | 53.20 |
| MySQL 8.4.5 | 16 | v1.0.2 | 7.54 | 16.46 | 10.69 | 10.69 | 4.11 | 0.56 | 0.80 | 2,922 | 47.63 |
| MariaDB 11.4.5 | 1 | v1.0.1 | 2.87 | 1.91 | 2.55 | 2.55 | 0.18 | 0.43 | 0.59 | 833 | 12.19 |
| MariaDB 11.4.5 | 1 | v1.0.2 | 2.72 | 2.78 | 1.72 | 2.72 | 0.17 | 0.38 | 0.52 | 933 | 8.40 |
| MariaDB 11.4.5 | 4 | v1.0.1 | 5.98 | 2.55 | 3.13 | 3.13 | 0.29 | 0.65 | 0.89 | 2,183 | 17.50 |
| MariaDB 11.4.5 | 4 | v1.0.2 | 4.50 | 2.48 | 3.31 | 3.31 | 0.25 | 0.56 | 0.77 | 2,522 | 26.09 |
| MariaDB 11.4.5 | 16 | v1.0.1 | 18.78 | 17.56 | 18.82 | 18.78 | 5.60 | 0.62 | 0.86 | 2,259 | 61.16 |
| MariaDB 11.4.5 | 16 | v1.0.2 | 9.46 | 10.11 | 10.25 | 10.11 | 4.33 | 0.60 | 0.83 | 2,776 | 42.36 |

The direct handoff path requires a waiting caller. With four or fewer workers and four connections, no one needs to queue in this workload. Even then, run-to-run variation and instrumentation costs affect latency. One of the three MySQL pairs also showed a higher p99 at 16 workers.

Use the [server build instructions](#server-pool-load) for both builds. To instrument the baseline, unpack `git archive v1.0.1` into a separate directory and copy the current `examples/load.zig` into it before building. For a single run per engine with fresh containers, use the following commands. To compare on a shared fixture as above, run both compiled binaries in the indicated order at the binary invocation inside each fixture script, before its cleanup trap runs. Preserve the script’s connection environment, including `ORM_ENGINE` for Connector/C.

기존 버전도 같은 방식으로 측정하려면 별도 디렉터리에 `git archive v1.0.1`을 풀고 현재의 `examples/load.zig`를 복사한 뒤 두 버전을 빌드하세요. 아래 명령은 각 DB를 새 컨테이너로 한 번씩 실행합니다. 컨테이너를 공유하려면 각 스크립트에서 실행 파일을 호출하는 부분에 두 빌드를 위 순서로 배치하고 연결 환경 변수를 유지하세요.

```sh
(
  set -e
  export ORM_ITERATIONS=2000 ORM_SOAK_CYCLES=100 ORM_WAIT_MS=10000
  sh examples/check-postgres.sh
  sh examples/check-client.sh mysql
  sh examples/check-client.sh mariadb
)
```

### Longer verification run

A separate run of the updated pool with 10,000 calls per worker and the 10 s deadline completed 210,000 calls per engine across 1, 4 and 16 workers. Each engine also passed 100,000 result-allocation checks. No timed call failed. The table covers only the 16-worker portion. A separate MariaDB check at the 100 ms deadline had zero rejections in 16,000 calls at 16 workers (p99 7.98 ms, maximum 46.42 ms).

수정본에서 스레드당 1만 회로 늘린 별도 검사도 DB별 21만 건 모두 성공했습니다. 각 DB에서 결과 메모리 해제 검사도 10만 회 통과했습니다. 아래는 16스레드 구간만 집계한 값입니다. MariaDB의 진입 제한을 100ms로 낮춘 별도 검사에서도 16스레드 16,000건 중 거절된 요청은 없었습니다.

| Engine | Reads/s | p99 (ms) | Max (ms) |
|:---|---:|---:|---:|
| PostgreSQL 17.5 | 7,184 | 3.76 | 25.05 |
| MySQL 8.4.5 | 3,037 | 11.56 | 45.54 |
| MariaDB 11.4.5 | 3,712 | 8.73 | 64.39 |
