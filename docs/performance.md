# SQLite baseline / SQLite 성능 측정

[Results by release](performance-history.md) · [릴리스별 기록](performance-history.ko.md)

Run `zig build bench -Doptimize=ReleaseFast` from the repository root. To measure the binary separately on macOS use the commands below.

```sh
/usr/bin/time -l zig build bench-bin -Doptimize=ReleaseFast
wc -c zig-out/bin/bench
/usr/bin/time -l zig-out/bin/bench
```

Apple M5 Pro, macOS 26.7.3, system SQLite 3.51.0, Zig 0.17.1. Each run inserts 100,000 two-integer rows into a fresh in-memory table with a primary key. Timing includes preparation, binding, execution and commit in one transaction. Table setup and verification are outside the timer. The [benchmark](../examples/integration/bench.zig) checks every value, row count and sum.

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

The [shared harness](../examples/integration/load.zig) also runs against disposable Docker fixtures when you set `ORM_ITERATIONS`. Use Zig 0.17.1 with Docker, libpq and MariaDB Connector/C. Set `PREFIX` to the Connector/C installation directory. See the [driver guide](guide.md) for library paths.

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

The original semaphore let some workers repeatedly reacquire a connection. FIFO spreads queueing across borrowers. With 16 workers and four slots, a call may wait for several earlier calls. Each extra synchronous probe extends the time a slot is occupied. The v1.0.2 pool uses a successful reset acknowledgement once on a direct handoff within 1 ms. It still checks the driver’s local state. See [pool recovery](usage.md#pool-recovery--연결-복구).

기존 세마포어에서는 일부 스레드가 연결을 연이어 얻을 수 있었습니다. FIFO에서는 대기를 여러 요청이 나누어 부담합니다. 연결 4개를 16개 스레드가 공유할 때 앞선 요청마다 서버에 상태 확인을 보내면 뒤쪽 요청도 그만큼 더 기다립니다. v1.0.2는 초기화 성공 응답 후 1ms 미만에 인계된 연결에서만 그 응답과 드라이버 상태를 한 번 사용합니다.

Apple M5 Pro, macOS 26.7.3, Docker Engine 29.4.0, Zig 0.17.1 ReleaseSafe. Both builds used the same instrumented `examples/integration/load.zig`. A is v1.0.1 and B is v1.0.2. For each engine, run A/B, B/A, A/B on one local fixture. Each run starts fresh pools at 1, 4 and 16 workers, with 2,000 calls per worker and a 10 s admission deadline. Across both builds, all 756,000 timed calls completed without error. These are new measurements, independent of the historical release runs.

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

In v1.0.2 the direct handoff path requires a waiting caller. With four or fewer workers and four connections, no one needs to queue in this workload. Even then, run-to-run variation and instrumentation costs affect latency. One of the three MySQL pairs also showed a higher p99 at 16 workers.

Use the [server build instructions](#server-pool-load) for both builds. To instrument the baseline, unpack `git archive v1.0.1` into a separate directory and copy the current `examples/integration/load.zig` to `examples/load.zig` in that checkout before building. For a single run per engine with fresh containers, use the following commands. To compare on a shared fixture as above, run both compiled binaries in the indicated order at the binary invocation inside each fixture script, before its cleanup trap runs. Preserve the script’s connection environment, including `ORM_ENGINE` for Connector/C.

기존 버전도 같은 방식으로 측정하려면 별도 디렉터리에 `git archive v1.0.1`을 풀고 현재의 `examples/integration/load.zig`를 해당 버전의 `examples/load.zig`로 복사한 뒤 두 버전을 빌드하세요. 아래 명령은 각 DB를 새 컨테이너로 한 번씩 실행합니다. 컨테이너를 공유하려면 각 스크립트에서 실행 파일을 호출하는 부분에 두 빌드를 위 순서로 배치하고 연결 환경 변수를 유지하세요.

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

## Immediate reuse and FIFO

With four workers and four connections, the pool normally has no queue. Both v1.0.1 and v1.0.2 sent a server probe on every checkout in this case. v1.0.2 also recorded the reset timestamp and immediately cleared it if nobody was waiting. The earlier 0.11–0.18 ms increase came from three variable runs. Those runs cannot isolate the cost of that timestamp or establish a systematic regression.

The new path retains the reset acknowledgement on the slot until its next checkout. It can replace one server probe only within the existing 1 ms awake-time limit. Local driver checks and session resets still run. An older acknowledgement expires even if the connection is idle. This change neither reorders queued callers nor retries a callback. A network failure after the acknowledgement can still surface on the first query.

연결 4개와 스레드 4개인 검사에서는 대기자가 거의 없습니다. v1.0.1과 v1.0.2는 모두 이 경우 대여할 때마다 서버에 연결 상태를 확인했습니다. v1.0.2는 초기화 시각도 기록한 직후 버렸습니다. 이전 3회 측정에서 관찰한 0.11~0.18ms 차이가 시각 기록 때문인지는 확인할 수 없습니다. 수정본은 대기자 유무와 관계없이 1ms 미만인 초기화 응답을 한 번만 활용합니다. 연결 초기화와 FIFO 인계는 그대로 유지합니다.

### Focused comparison

Apple M5 Pro, macOS 26.7.3, Docker Engine 29.4.0, Zig 0.17.1 ReleaseSafe. All builds used the same instrumented `examples/integration/load.zig`, one container per engine per experiment, four connections, a 10 s admission deadline and [the same bound read](#server-pool-load). Times are in ms. Each p99 uses the nearest rank. Columns after the list of runs are medians across runs. Phase percentiles describe separate distributions and cannot be added to obtain end-to-end p99.

4스레드에서는 실행당 2만 건씩 각 빌드를 6번 측정했습니다. 16스레드에서는 실행당 32,000건씩 세 버전을 3번씩 실행한 뒤 v1.0.2와 수정본을 4번씩 추가 측정했습니다. 시간 단위는 ms입니다. 개별 실행 목록 오른쪽은 실행별 수치의 중앙값입니다. 획득, 조회, 반환 구간의 p99를 더해 전체 p99를 구할 수는 없습니다.

**4 workers.** Each run made 20,000 calls. A = v1.0.2, B = 191b1a9. Order AB, BA, AB, BA, AB, BA.

| Engine | Build | Individual p99 values | p99 | Reads/s | Checkout p99 | Read p99 | Return p99 |
|:---|:---|:---|---:|---:|---:|---:|---:|
| PostgreSQL 17.5 | v1.0.2 | 1.085, 1.218, 1.103, 1.188, 1.431, 0.976 | 1.146 | 5,732 | 0.4286 | 0.4387 | 0.4182 |
| PostgreSQL 17.5 | 191b1a9 | 0.819, 0.771, 0.808, 0.915, 0.956, 0.734 | 0.814 | 8,246 | 0.0003 | 0.4519 | 0.4220 |
| MySQL 8.4.5 | v1.0.2 | 2.789, 2.015, 1.822, 1.862, 1.857, 3.249 | 1.938 | 3,328 | 0.3652 | 0.7281 | 1.0108 |
| MySQL 8.4.5 | 191b1a9 | 2.528, 2.187, 1.777, 1.457, 1.568, 1.376 | 1.673 | 3,940 | 0.0002 | 0.7391 | 1.0220 |
| MariaDB 11.4.5 | v1.0.2 | 2.574, 3.438, 3.122, 2.922, 3.039, 1.979 | 2.981 | 2,498 | 0.5139 | 1.0764 | 1.4367 |
| MariaDB 11.4.5 | 191b1a9 | 1.807, 1.708, 1.746, 1.970, 2.018, 2.519 | 1.889 | 3,106 | 0.0004 | 0.8631 | 1.1491 |

**16 workers.** Each run made 32,000 calls. C = v1.0.1, A = v1.0.2, B = 191b1a9. First pass CAB, ABC, BCA. The v1.0.1 build provides historical context only.

| Engine | Build | Individual p99 values | p99 | Reads/s | Checkout p99 | Read p99 | Return p99 |
|:---|:---|:---|---:|---:|---:|---:|---:|
| PostgreSQL 17.5 | v1.0.1 | 8.068, 7.588, 5.310 | 7.588 | 4,365 | 6.0663 | 0.6203 | 0.6111 |
| PostgreSQL 17.5 | v1.0.2 | 3.298, 2.660, 6.740 | 3.298 | 7,242 | 2.4995 | 0.4964 | 0.4761 |
| PostgreSQL 17.5 | 191b1a9 | 5.407, 3.780, 3.070 | 3.780 | 6,863 | 2.8935 | 0.5608 | 0.5303 |
| MySQL 8.4.5 | v1.0.1 | 11.038, 13.796, 18.012 | 13.796 | 2,107 | 9.4454 | 1.0828 | 1.5061 |
| MySQL 8.4.5 | v1.0.2 | 9.510, 8.318, 8.970 | 8.970 | 2,633 | 6.4633 | 1.0175 | 1.4108 |
| MySQL 8.4.5 | 191b1a9 | 10.132, 9.435, 13.736 | 10.132 | 2,539 | 7.1694 | 1.0800 | 1.4885 |
| MariaDB 11.4.5 | v1.0.1 | 19.166, 9.784, 11.894 | 11.894 | 2,361 | 8.5112 | 1.0179 | 1.3641 |
| MariaDB 11.4.5 | v1.0.2 | 34.197, 20.912, 11.575 | 20.912 | 2,742 | 12.4705 | 1.2485 | 1.7030 |
| MariaDB 11.4.5 | 191b1a9 | 18.392, 11.992, 8.569 | 11.992 | 2,869 | 7.9269 | 1.0895 | 1.4662 |

For the final comparison, we repeated BA, AB, BA, AB on fresh fixtures. The next table includes all seven focused runs per build (three above and four repeats). The only pool change affects slots returned without a waiter. Direct handoff under sustained contention follows the v1.0.2 path. We excluded a separate experiment that skipped scans when waiters were present. That variant raised MySQL median p99 from 7.60 to 10.03 ms over four 64,000-call runs per build and was reverted.

16스레드 최종 비교에는 첫 3회와 이후 4회를 모두 포함했습니다. 대기자가 있는 인계 경로는 v1.0.2와 같습니다. 대기열이 있을 때 슬롯 검색을 생략한 별도 실험은 MySQL p99 중앙값이 7.60ms에서 10.03ms로 늘어 변경을 되돌렸으며 이 표에 포함하지 않았습니다.

| Engine | Build | Individual p99 values | p99 | Reads/s | Checkout p99 | Read p99 | Return p99 |
|:---|:---|:---|---:|---:|---:|---:|---:|
| PostgreSQL 17.5 | v1.0.2 | 3.298, 2.660, 6.740, 5.517, 2.744, 2.702, 2.740 | 2.744 | 7,504 | 2.0922 | 0.4139 | 0.4052 |
| PostgreSQL 17.5 | 191b1a9 | 5.407, 3.780, 3.070, 2.621, 2.624, 2.655, 2.638 | 2.655 | 7,605 | 2.0234 | 0.4466 | 0.4095 |
| MySQL 8.4.5 | v1.0.2 | 9.510, 8.318, 8.970, 8.211, 11.789, 15.730, 9.978 | 9.510 | 2,574 | 6.9787 | 1.0461 | 1.4365 |
| MySQL 8.4.5 | 191b1a9 | 10.132, 9.435, 13.736, 8.041, 13.631, 13.741, 14.654 | 13.631 | 2,539 | 8.9097 | 1.2349 | 1.7202 |
| MariaDB 11.4.5 | v1.0.2 | 34.197, 20.912, 11.575, 9.477, 12.648, 14.977, 14.468 | 14.468 | 2,698 | 9.3798 | 1.1933 | 1.6450 |
| MariaDB 11.4.5 | 191b1a9 | 18.392, 11.992, 8.569, 7.706, 9.042, 12.695, 10.199 | 10.199 | 2,735 | 6.7176 | 0.9770 | 1.3291 |

### MySQL follow-up

With 16 workers, 1,000 calls per worker and the same four connections, we alternated AB and BA six times on a fresh MySQL fixture. Median end-to-end p99 was 8.0% higher on 191b1a9. Checkout p99 was higher while read and return p99 were similar. The measurements do not establish why this difference persisted under contention. FIFO order is tested separately.

별도 MySQL 컨테이너에서 스레드당 1,000건씩 AB, BA 순서를 6번 반복했습니다. 수정본의 전체 p99 중앙값은 8.0% 높았습니다. 획득 구간 p99가 늘었고 조회와 반환 구간 p99는 비슷했습니다. 이 결과만으로 차이가 발생한 원인을 확정할 수는 없습니다.

| Engine | Build | Individual p99 values | p99 | Reads/s | Checkout p99 | Read p99 | Return p99 |
|:---|:---|:---|---:|---:|---:|---:|---:|
| MySQL 8.4.5 | v1.0.2 | 6.730, 8.458, 7.345, 6.685, 6.706, 6.644, 7.734, 6.343, 6.925, 7.225, 6.715, 6.646 | 6.723 | 3,100 | 5.0280 | 0.8251 | 1.1227 |
| MySQL 8.4.5 | 191b1a9 | 7.257, 7.600, 6.495, 6.969, 6.652, 10.358, 7.262, 6.472, 6.783, 7.983, 8.030, 8.076 | 7.259 | 3,074 | 5.2248 | 0.8216 | 1.1169 |

### Original mixed workload

Before profiling individual phases we ran the unmodified v1.0.2 harness on both pools, in order AB, BA, AB, BA. Each run used 2,000 calls per worker, cycling through 1, 4 and 16 workers. The four-worker MariaDB p99 increased in this shorter sample despite faster checkout. Scheduling, query and reset times vary. The focused results above cannot guarantee lower p99 on every run.

기존 검사에서도 같은 두 풀을 번갈아 실행했습니다. 4스레드 구간은 한 번에 8천 건으로, MariaDB의 연결 획득 시간은 줄었지만 전체 p99는 늘었습니다. 집중 검사 결과가 모든 환경에서 같은 개선을 보장하지는 않습니다.

| Engine (4 workers) | Build | Individual p99 values | p99 | Reads/s |
|:---|:---|:---|---:|---:|
| PostgreSQL 17.5 | v1.0.2 | 1.044, 1.027, 1.021, 1.183 | 1.035 | 5,500 |
| PostgreSQL 17.5 | 191b1a9 | 0.709, 0.767, 0.798, 0.773 | 0.770 | 7,584 |
| MySQL 8.4.5 | v1.0.2 | 2.205, 3.860, 3.804, 2.144 | 3.004 | 2,320 |
| MySQL 8.4.5 | 191b1a9 | 2.761, 3.298, 1.962, 2.483 | 2.622 | 2,630 |
| MariaDB 11.4.5 | v1.0.2 | 3.030, 2.399, 2.405, 2.171 | 2.402 | 2,477 |
| MariaDB 11.4.5 | 191b1a9 | 8.238, 4.975, 1.888, 4.106 | 4.541 | 2,820 |

| Engine (16 workers) | Build | Individual p99 values | p99 | Reads/s |
|:---|:---|:---|---:|---:|
| PostgreSQL 17.5 | v1.0.2 | 2.828, 2.677, 2.626, 2.611 | 2.652 | 7,618 |
| PostgreSQL 17.5 | 191b1a9 | 3.121, 2.605, 2.669, 3.228 | 2.895 | 7,587 |
| MySQL 8.4.5 | v1.0.2 | 12.665, 13.311, 7.755, 6.844 | 10.210 | 2,614 |
| MySQL 8.4.5 | 191b1a9 | 14.365, 10.831, 8.366, 16.631 | 12.598 | 2,675 |
| MariaDB 11.4.5 | v1.0.2 | 14.962, 11.248, 11.469, 9.881 | 11.358 | 2,811 |
| MariaDB 11.4.5 | 191b1a9 | 10.084, 12.304, 9.248, 10.868 | 10.476 | 2,856 |

### Reproduce a focused run

Use the [server build instructions](#server-pool-load). For each tag, unpack its Git archive into a separate directory and copy the current `examples/integration/load.zig` to `examples/load.zig` in that checkout before building. Set `ORM_LOAD_WORKERS` to 1–16 to select a single concurrency and record phase percentiles. Omitting it preserves the default sweep without extra phase arrays. To alternate binaries on a shared fixture, invoke them in the indicated order inside the fixture script before cleanup with the same connection environment.

비교할 태그마다 별도 디렉터리에 소스를 풀고 현재 `examples/integration/load.zig`를 해당 버전의 `examples/load.zig`로 복사한 뒤 빌드하세요. `ORM_LOAD_WORKERS`를 1~16으로 지정하면 해당 스레드 수에서 구간별 p99를 측정합니다. 생략하면 기존 1·4·16스레드 순회 검사가 실행됩니다. 같은 컨테이너에서 비교하려면 각 스크립트에서 정리 전에 동일한 연결 환경으로 빌드별 실행 파일을 위 순서대로 호출하세요.

```sh
(
  set -e
  export ORM_WAIT_MS=10000 ORM_SOAK_CYCLES=100
  export ORM_LOAD_WORKERS=4 ORM_ITERATIONS=5000
  # For 16 workers use ORM_LOAD_WORKERS=16 and ORM_ITERATIONS=2000.
  sh examples/check-postgres.sh
  sh examples/check-client.sh mysql
  sh examples/check-client.sh mariadb
)
```

## MySQL session reset

With four connections and 16 workers, a slot stays busy through session cleanup. The previous implementation issued a reset, a database selection and a character set command on each return. On MySQL 8.0.11 through 8.x with a configured database, the new path checks the selected database, client, connection and result character sets and connection collation in one query after reset. A match saves one round trip. A mismatch or unsupported collation variable takes the original restoration path and costs an extra check. Other verification errors discard the slot. MariaDB still used unconditional restoration in v1.0.3.

연결 4개에 스레드 16개로 부하를 주면 세션 복구가 끝날 때까지 뒤의 요청이 기다립니다. 매번 세션을 초기화한 뒤 서버에서 DB, 문자셋과 정렬 규칙을 함께 확인합니다. 설정이 맞으면 서버 왕복이 한 번 줄고, 다르면 기존 복구 절차에 확인 비용이 추가됩니다. FIFO 대기 순서는 바뀌지 않습니다.

### MySQL 8.4.5 results

Apple M5 Pro, macOS 26.7.3, Docker Engine 29.4.0, MariaDB Connector/C 3.4.12, Zig 0.17.1 ReleaseSafe. All builds used the same instrumented load harness and a shared MySQL fixture with a tmpfs data directory. One bound parameter per read over loopback TCP. Each row lists the six end-to-end p99 values in milliseconds, followed by medians. Phase percentiles cannot be added. Reductions use unrounded values.

| Workers | Build | Individual p99 (ms) | p99 (ms) | Checkout p99 (ms) | Read p99 (ms) | Return p99 (ms) | Reads/s |
|---:|:---|:---|---:|---:|---:|---:|---:|
| 4 | v1.0.2 | 3.169, 2.496, 2.950, 4.419, 3.841, 2.230 | 3.059 | 0.5478 | 1.136 | 1.573 | 2,482 |
| 4 | 191b1a9 | 3.236, 2.234, 2.083, 2.538, 2.778, 3.205 | 2.658 | 0.0004 | 1.157 | 1.582 | 2,836 |
| 4 | v1.0.3 | 2.307, 1.909, 1.677, 1.585, 1.708, 1.568 | 1.692 | 0.0003 | 0.906 | 0.901 | 3,678 |
| 16 | v1.0.2 | 14.101, 8.023, 11.016, 8.214, 7.920, 10.977 | 9.596 | 7.0226 | 1.012 | 1.415 | 2,929 |
| 16 | 191b1a9 | 7.706, 12.821, 8.189, 7.931, 10.466, 10.779 | 9.327 | 6.7466 | 0.987 | 1.352 | 2,934 |
| 16 | v1.0.3 | 6.554, 9.009, 8.763, 5.588, 11.031, 7.139 | 7.951 | 5.7467 | 1.005 | 1.007 | 3,552 |

The earlier 16-worker regression against v1.0.2 did not repeat consistently. In this comparison 191b1a9 already had a slightly lower median than v1.0.2. We isolated an avoidable round trip during return. At 16 workers, the median of mean return times fell from 0.796 to 0.555 ms and checkout p99 fell from 6.75 to 5.75 ms. The updated build had a lower end-to-end p99 than 191b1a9 in four of six 16-worker rounds. The measurements do not establish the cause of every historical spike.

이전 16스레드 검사에서 관찰한 v1.0.2 대비 지연 증가는 이번에는 일관되게 재현되지 않았습니다. 연결 반환 시 불필요한 왕복을 줄인 뒤 반환 시간 평균의 중앙값은 0.796ms에서 0.555ms, 획득 p99는 6.75ms에서 5.75ms로 줄었습니다. 16스레드 전체 p99는 여섯 번 중 네 번 개선됐습니다. 각 구간 p99의 합은 전체 p99가 아닙니다.

### Repeat the comparison

Use the [server build](#server-pool-load) and [focused harness](#reproduce-a-focused-run) with the current `examples/integration/load.zig` copied to `examples/load.zig` in both older builds. Set `ORM_WAIT_MS=10000` and `ORM_SOAK_CYCLES=100`. Run 16 workers first with 2,000 calls per worker, then four workers with 4,000 calls each. For the shared fixture add `--tmpfs /var/lib/mysql:rw,size=1g` to the Docker command in `examples/check-client.sh`. Before cleanup, run the three binaries in each order ABC, BCA, CAB, CBA, BAC and ACB with the script’s connection variables. A is v1.0.2, B is 191b1a9, C is the updated MySQL driver in v1.0.3. Logs use nanoseconds.

세 빌드에 같은 측정 코드를 사용하고 위 순서로 교차 실행했습니다. 실행당 16스레드는 32,000건, 4스레드는 16,000건이며, 36회 총 864,000건에서 오류와 풀 진입 거절은 없었습니다. 임시 메모리 디렉터리를 쓴 로컬 측정으로 운영 DB의 디스크 부하를 포함하지 않습니다.

### Additional checks

The final MySQL build completed a separate 210,000 timed reads (1, 4 and 16 workers, 10,000 per worker) without errors, pool rejections or reconnects. The 16-worker phase measured 8.62 ms p99 at 3,494 reads/s. The subsequent 100,000 single-connection reads left zero outstanding Zig result bytes after each read.

별도 검사에서 최종 빌드는 21만 건을 오류, 진입 거절, 재연결 없이 처리했습니다. 16스레드 구간은 초당 3,494건, p99 8.62ms였습니다. 이후 단일 연결에서 10만 번 조회하며 매번 Zig 결과 할당기에 남은 메모리가 0바이트인지 확인했습니다.

## PostgreSQL and MariaDB pool latency

PostgreSQL used extended query messages even for fixed commands. The simple protocol reduces message processing for health probes and transaction control including session cleanup. It saves no network round trip. Bound reads still use the extended protocol. MariaDB 11.4.x now checks reset state using the MySQL strategy above with `COLLATION(_utf8mb4'')` for the default collation. A mismatch costs one extra query before explicit restoration. A failed reset discards the slot.

4스레드에서는 연결 획득보다 조회와 반환 시간이 지연에 더 큰 영향을 줍니다. 16스레드에서는 초기화가 끝날 때까지 다음 대기자가 연결을 받을 수 없어 반환 비용이 FIFO 대기에도 영향을 줍니다. PostgreSQL은 고정 명령의 프로토콜 처리 비용을 줄였고 MariaDB는 설정이 일치할 때만 중복 복원을 생략합니다. 설정이 다르면 확인 쿼리 한 번이 추가됩니다.

| Database | Workers | Build | End-to-end p99 by run (ms) | Checkout p99 (ms) | Read p99 (ms) | Return p99 (ms) |
|---|---:|---|---|---:|---:|---:|
| PostgreSQL 17.5 | 4 | v1.0.3 | 0.819, 0.838, 0.913, 0.657 | 0.00027 | 0.45960 | 0.43110 |
| PostgreSQL 17.5 | 4 | v1.0.4 | 0.745, 0.761, 0.705, 0.610 | 0.00029 | 0.40717 | 0.37638 |
| PostgreSQL 17.5 | 16 | v1.0.3 | 2.274, 2.236, 2.224, 2.330 | 1.71085 | 0.32208 | 0.30956 |
| PostgreSQL 17.5 | 16 | v1.0.4 | 2.338, 2.135, 2.029, 2.254 | 1.67504 | 0.31577 | 0.29473 |
| MariaDB 11.4.5 | 4 | v1.0.3 | 2.325, 1.825, 1.893, 2.026, 1.973, 1.821 | 0.00042 | 0.85498 | 1.16969 |
| MariaDB 11.4.5 | 4 | v1.0.4 | 1.449, 1.327, 1.398, 1.006, 1.319, 1.194 | 0.00033 | 0.58462 | 0.86198 |
| MariaDB 11.4.5 | 16 | v1.0.3 | 7.077, 6.838, 6.532, 7.952, 7.646, 7.321 | 5.31883 | 0.82798 | 1.10287 |
| MariaDB 11.4.5 | 16 | v1.0.4 | 5.096, 4.872, 4.358, 4.349, 7.720, 8.097 | 3.68767 | 0.56719 | 0.84392 |

A reset-only MariaDB prototype reduced return p99 in a separate 12-pair trial but overall p99 changed by −18.4% at four workers and +9.9% at 16. At 16 workers read p99 rose from 0.903 to 1.099 ms and checkout from 5.968 to 6.375 ms. We then used Connector/C direct execution for simple parameterized MariaDB SELECTs to avoid waiting for a separate prepare response. The table compares this combined implementation with a fresh v1.0.3 baseline.

MariaDB 초기화만 개선한 별도 실험에서는 첫 4회 전체 P99가 4스레드에서 3.5%, 16스레드에서 11.9% 늘었습니다. 8회를 더 포함한 12회 중앙값 기준으로 4스레드는 18.4% 감소했지만 16스레드는 9.9% 증가했습니다. 조회와 연결 획득 지연이 늘어 단순 조회의 준비와 실행을 묶은 뒤 v1.0.3과 다시 비교했습니다.

Phase values are medians of per-run percentiles and cannot be added. The runs overlap in some conditions, particularly PostgreSQL with 16 workers. These local samples cannot isolate every source of variation. README changes use unrounded medians.

Use the [focused harness](#reproduce-a-focused-run) with Zig 0.17.1 ReleaseSafe, Connector/C 3.4.12 and the standard Docker fixtures on loopback (Apple M5 Pro, macOS 26.7.3, Docker Engine 29.4.0). In each fixture run both binaries before cleanup, preserving the script's connection variables. Use v1.0.3 as A and v1.0.4 as B in order AB, BA, AB, BA for PostgreSQL and AB, BA, AB, BA, AB, BA for MariaDB. Set `ORM_SOAK_CYCLES=100`, keep the 10 s wait limit and run `ORM_LOAD_WORKERS=4 ORM_ITERATIONS=4000` then `ORM_LOAD_WORKERS=16 ORM_ITERATIONS=2000`. Each build handled 480,000 timed calls.

각 DB에서 동일 컨테이너를 유지하며 위 순서로 빌드를 교차 실행했습니다. 구간별 P99는 실행별 백분위수의 중앙값으로 서로 더할 수 없습니다. 특히 PostgreSQL 16스레드는 측정 범위가 겹치므로 매번 같은 개선폭을 기대하기 어렵습니다.

## PostgreSQL single-read pipeline

The v1.0.4 protocol change reduced processing per command but still waited for a read response before sending DISCARD ALL. Four busy slots leave up to twelve of sixteen callers waiting. In this new baseline, checkout p99 was 2.050 ms with sixteen workers versus 0.00029 ms with four. Reducing slot occupancy helps queued callers. This explains a limit of the old approach without attributing every spike to the queue.

The new [pool.fetchAll](usage.md#postgresql-pool-reads) overlaps the two exchanges, retaining separate transaction boundaries and checking both responses before handoff. A general callback may issue more commands, so its session cannot be reset early. The comparison measures the complete API call, including validation and freeing the owned result. The callback harness additionally records two phase timestamps. The combined API reports only end-to-end timings. Percentiles from different phases cannot be summed.

| Server | Workers | Path | Individual p99 values (ms) | Checkout p99 | Read p99 | Return p99 |
|---|---:|---|---|---:|---:|---:|
| PostgreSQL 17.5 | 4 | v1.0.4 | 0.673, 0.702, 0.716, 0.682, 0.682, 0.676 | 0.00029 | 0.38608 | 0.36033 |
| PostgreSQL 17.5 | 4 | pool.fetchAll | 0.441, 0.471, 0.430, 0.462, 0.432, 0.462 | — | — | — |
| PostgreSQL 17.5 | 16 | v1.0.4 | 2.651, 2.916, 2.915, 2.754, 2.541, 2.424 | 2.05042 | 0.40948 | 0.38875 |
| PostgreSQL 17.5 | 16 | pool.fetchAll | 1.609, 1.853, 2.468, 2.105, 1.545, 1.835 | — | — | — |

Use the [server build](#server-pool-load) with Zig 0.17.1 ReleaseSafe, libpq 16 and the standard PostgreSQL 17.5 Docker fixture over loopback (Apple M5 Pro, macOS 26.7.3). Run A (v1.0.4) and B (v1.0.5 with ORM_PG_PIPELINE=1) in the same container before cleanup in order AB, BA, AB, BA, AB, BA. Each uses four managed connections, a 10 s wait limit and the same bound `SELECT $1::text`. Start with 16 workers then four. The README reports medians from unrounded observations.

```sh
ORM_PG_PIPELINE=1 ORM_LOAD_WORKERS=16 ORM_ITERATIONS=2000 ORM_SOAK_CYCLES=100 sh examples/check-postgres.sh
ORM_PG_PIPELINE=1 ORM_LOAD_WORKERS=4 ORM_ITERATIONS=4000 ORM_SOAK_CYCLES=100 sh examples/check-postgres.sh
```

### Four-worker callback control

Unset ORM_PG_PIPELINE for both builds. The first six pairs showed a 2.9% p99 increase. We repeated the same order on a fresh fixture and included all twelve pairs. The median changed by +0.5% (0.657 to 0.661 ms), with overlapping ranges. Throughput rose from 8,604 to 8,770 reads/s. These measurements cannot establish exact parity. All 384,000 control calls completed without errors, rejections or reconnects.

| Server | Workers | Build | Individual p99 values (ms) | Checkout p99 | Read p99 | Return p99 |
|---|---:|---|---|---:|---:|---:|
| PostgreSQL 17.5 | 4 | v1.0.4 | 0.818, 0.697, 0.738, 0.684, 0.678, 0.636, 0.691, 0.585, 0.538, 0.535, 0.559, 0.552 | 0.00029 | 0.37004 | 0.34908 |
| PostgreSQL 17.5 | 4 | v1.0.5 | 0.679, 0.748, 0.721, 0.713, 0.667, 0.708, 0.654, 0.638, 0.613, 0.560, 0.572, 0.585 | 0.00033 | 0.37104 | 0.35042 |

v1.0.4에서는 조회 응답을 받은 뒤에야 세션 초기화를 시작했습니다. 연결 네 개를 16스레드가 공유하면 이 시간이 대기자에게도 영향을 줍니다. 단일 조회 API는 두 명령을 연이어 보내고 초기화까지 확인한 후 연결을 넘깁니다. 기존 콜백의 4스레드 대조 실험은 첫 6회에서 P99가 2.9% 증가했고, 추가 6회를 포함하면 0.5% 증가했습니다. 로컬 환경의 편차가 있어 모든 실행에서 같은 결과를 보장하지 않습니다.

## Pool disconnect sweep

With four connections and sixteen workers, disconnecting 1% of leases raised p99 from 4.71 to 13.38 ms on PostgreSQL, 8.65 to 30.33 ms on MySQL and 7.47 to 24.38 ms on MariaDB. All 315 interrupted sessions were replaced and no other operations failed. These are single-run observations on an Apple M4 Pro, macOS 26.5.2, Docker loopback, Zig 0.17.1 ReleaseFast and base revision aeb920f.

Run the [server build](#server-pool-load) with ReleaseFast and execute the fixtures one at a time. Leave ORM_LOAD_WORKERS and ORM_PG_PIPELINE unset. Use a positive multiple of 100 iterations per worker.

```sh
ORM_DISCONNECT_SWEEP=1 ORM_ITERATIONS=500 sh examples/check-postgres.sh
ORM_DISCONNECT_SWEEP=1 ORM_ITERATIONS=500 sh examples/check-client.sh mysql
ORM_DISCONNECT_SWEEP=1 ORM_ITERATIONS=500 sh examples/check-client.sh mariadb
```

The [load harness](../examples/integration/load.zig) creates a fresh four-slot pool per row, measuring a healthy sweep before the fault sweep. Each worker performs 500 calls. On calls 50, 150, 250, 350 and 450 of the fault sweep it shuts down only its leased client socket and returns an explicit error instead of reading. Remaining calls perform the ordinary bound text read with owned results and session cleanup. Throughput counts all attempts including injected errors. Nearest-rank percentiles include checkout, reconnects, callback and release. Initialization and the final verification read are untimed. This measures client disconnects, not prolonged server unavailability.

| Server | Workers | Attempts/s | Injected | Other errors | Reconnects | p50 ms | p95 ms | p99 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| PostgreSQL 17.5 | 1 | 2030 | 0 | 0 | 0 | 0.476 | 0.568 | 0.674 |
| PostgreSQL 17.5 | 4 | 5630 | 0 | 0 | 0 | 0.642 | 1.315 | 1.846 |
| PostgreSQL 17.5 | 16 | 5564 | 0 | 0 | 0 | 2.614 | 3.829 | 4.706 |
| PostgreSQL 17.5 | 1 | 1777 | 5 | 0 | 5 | 0.481 | 0.561 | 1.755 |
| PostgreSQL 17.5 | 4 | 4855 | 20 | 0 | 20 | 0.664 | 1.648 | 2.303 |
| PostgreSQL 17.5 | 16 | 5028 | 80 | 0 | 80 | 2.651 | 4.230 | 13.381 |
| MySQL 8.4.5 | 1 | 931 | 0 | 0 | 0 | 1.016 | 1.319 | 1.951 |
| MySQL 8.4.5 | 4 | 2673 | 0 | 0 | 0 | 1.323 | 2.455 | 2.753 |
| MySQL 8.4.5 | 16 | 2673 | 0 | 0 | 0 | 5.870 | 7.591 | 8.652 |
| MySQL 8.4.5 | 1 | 908 | 5 | 0 | 5 | 0.985 | 1.108 | 2.395 |
| MySQL 8.4.5 | 4 | 2544 | 20 | 0 | 20 | 1.308 | 2.458 | 7.768 |
| MySQL 8.4.5 | 16 | 2428 | 80 | 0 | 80 | 5.897 | 8.179 | 30.332 |
| MariaDB 11.4.5 | 1 | 1320 | 0 | 0 | 0 | 0.739 | 0.838 | 0.934 |
| MariaDB 11.4.5 | 4 | 3406 | 0 | 0 | 0 | 0.990 | 2.149 | 2.565 |
| MariaDB 11.4.5 | 16 | 3474 | 0 | 0 | 0 | 4.387 | 6.079 | 7.474 |
| MariaDB 11.4.5 | 1 | 1131 | 5 | 0 | 5 | 0.746 | 0.863 | 2.093 |
| MariaDB 11.4.5 | 4 | 3146 | 20 | 0 | 20 | 1.002 | 2.111 | 5.347 |
| MariaDB 11.4.5 | 16 | 3110 | 80 | 0 | 80 | 4.489 | 6.589 | 24.375 |

연결 4개를 고정하고 작업자별로 500회 호출했습니다. 장애 실험에서는 각 작업자가 100회마다 자신의 소켓만 한 번 끊었습니다. 315건 모두 연결을 복구했고 예상 밖 오류는 없었습니다. 처리량과 지연 시간에는 의도한 실패도 포함합니다. 로컬에서 조건마다 한 번 측정한 결과이며 서버 전체 중단이나 운영 환경의 성능을 예측하지 않습니다.

## Managed callback checkout

In the v1.0.4 → v1.0.5 four-worker control, median callback p99 rose about 3.5 µs. Checkout p99 moved by about 40 ns. Read and return also varied. Percentiles cannot be added or subtracted to attribute an individual spike. The old pool computed a deadline and took the queue lock even with an idle slot. The new callback path tries an atomic claim first. A failed claim falls back to the original locked check and FIFO queue. Reserved slots stay busy until handed off, and cleanup still runs before release.

The table compares v1.0.5 and v1.0.6 on PostgreSQL 17.5. End-to-end samples are per-run p99 in **milliseconds**. Phase columns are medians of per-run p99 in **nanoseconds**. The combined read API has no separate phase timers.

| API | Workers | Build | End-to-end p99 by round (ms) | Checkout (ns) | Read (ns) | Return (ns) |
|---|---:|---|---|---:|---:|---:|
| `withConnection` | 4 | v1.0.5 | 1.042, 0.938, 0.861, 1.014, 0.991, 0.719, 0.702, 0.929, 2.269, 0.771, 0.792, 0.729 | 375.0 | 475,167.0 | 461,895.5 |
| `withConnection` | 4 | v1.0.6 | 0.953, 0.890, 0.938, 0.710, 0.807, 0.745, 0.703, 1.012, 1.107, 0.807, 1.093, 0.882 | 250.0 | 476,062.5 | 452,937.5 |
| `withConnection` | 16 | v1.0.5 | 3.920, 3.163, 3.336, 4.613, 2.574, 2.563, 3.062, 6.522, 4.462, 2.521, 3.611, 3.382 | 2,551,249.5 | 492,708.0 | 470,604.0 |
| `withConnection` | 16 | v1.0.6 | 2.765, 3.490, 3.269, 5.190, 2.785, 2.764, 2.768, 5.930, 5.031, 2.642, 5.748, 3.089 | 2,315,812.5 | 446,229.0 | 419,708.5 |
| `pool.fetchAll` | 4 | v1.0.5 | 0.485, 0.559, 0.502, 0.579, 0.479, 0.455, 0.517, 0.685, 0.554, 0.623, 0.820, 0.597 | — | — | — |
| `pool.fetchAll` | 4 | v1.0.6 | 0.460, 0.502, 0.513, 0.650, 0.506, 0.451, 0.517, 0.564, 0.560, 0.488, 0.530, 0.544 | — | — | — |
| `pool.fetchAll` | 16 | v1.0.5 | 2.531, 1.816, 1.882, 1.403, 1.909, 1.825, 1.710, 1.998, 2.048, 1.904, 1.913, 1.631 | — | — | — |
| `pool.fetchAll` | 16 | v1.0.6 | 1.785, 1.668, 2.686, 1.679, 1.581, 1.728, 1.692, 1.880, 1.861, 1.728, 4.190, 1.673 | — | — | — |

The README compares medians of unrounded values. The median paired differences (v1.0.6 minus v1.0.5) for callbacks were +13.8 µs at four workers and +160.9 µs at sixteen. Only five pairs at each count favored v1.0.6. This does not establish a consistent end-to-end speedup. The pipeline path was unchanged and its observed differences illustrate the variability. Earlier experiments changing the shared checkout and wakeup paths produced mixed results and were discarded.

기존 0.5% 증가분을 연결 획득 비용만으로 설명할 수 없습니다. 4스레드에서 이번 연결 획득 P99는 375ns에서 250ns로 감소했지만 실제 조회와 반환의 편차가 더 큽니다. 빌드별 중앙값은 낮아졌으나 같은 회차끼리 비교한 전체 P99 차이의 중앙값은 4스레드에서 +13.8µs, 16스레드에서 +160.9µs였습니다. 두 조건 모두 일관된 전체 지연 개선을 확인하기는 어렵습니다.

### Reproduce the comparison

Use the [server build](#server-pool-load) with Zig 0.17.1 ReleaseSafe and libpq 16 on Apple M5 Pro, macOS 26.7.3. Keep the same PostgreSQL Docker fixture alive for both binaries on loopback. In each of twelve rounds run callback 4, pipeline 16, callback 16 and pipeline 4 in that order. Within each condition run v1.0.5 first on odd rounds and v1.0.6 first on even rounds. Set `ORM_SOAK_CYCLES=100`, keep the 10 s wait limit, and use `ORM_LOAD_WORKERS=4 ORM_ITERATIONS=4000` or `ORM_LOAD_WORKERS=16 ORM_ITERATIONS=2000`. Set `ORM_PG_PIPELINE=1` only for pipeline runs and unset it for callbacks. The bound query is `SELECT $1::text`. A separate run with `ORM_DISCONNECT_SWEEP=1 ORM_ITERATIONS=1000` recovered all 210 injected disconnects with zero read errors or rejections.

### Pool-only control

Run the same [standalone benchmark](../examples/integration/pool_checkout.zig) against each revision's pool, alternating order for twelve pairs. Four workers each issue 100,000 empty callbacks on four slots. This measures checkout, an empty callback and release under intense lock contention. It excludes SQL, allocation of query results and session reset. Median p99 fell from 17.250 to 10.125 µs (41.3%) with all twelve pairs favoring v1.0.6. These timings do not predict database latency.

```sh
zig build-exe -OReleaseSafe --dep pool -Mroot=examples/integration/pool_checkout.zig -Mpool=src/pool.zig -femit-bin=/tmp/orm-checkout
/tmp/orm-checkout
```

DB 통신과 세션 초기화를 제외한 풀 단독 측정에서 4스레드가 각각 빈 콜백을 10만 번 호출했습니다. 획득부터 반환까지 P99 중앙값은 17.250µs에서 10.125µs로 41.3% 감소했습니다. 실제 DB 조회보다 잠금 경합이 강한 조건입니다.

## Single-read callback comparison

The previous [checkout experiment](#managed-callback-checkout) reduced local work. In all seven slower four-worker pairs, checkout p99 did not increase while return p99 rose in seven and read p99 rose in six. In all seven slower sixteen-worker pairs, all three phases rose. A regular callback can issue another command, so it waits for the read before sending DISCARD ALL. Busy slots also delay FIFO waiters. These observations identify avoidable serialization but cannot explain every individual outlier.

A [SingleRead callback](usage.md#single-read-callbacks) lets the driver send the read and DISCARD ALL in separate pipeline segments without waiting between them. It checks both responses before reuse. The read phase now includes the reset, so compare **end-to-end p99** across paths. Phase percentiles cannot be added. The one slower echo pair at 16 workers (round 3) saw checkout p99 rise from 2.080 to 2.552 ms. The primary-key workload improved in 24 of 24 pairs, with a smallest paired saving of 0.125 ms.

이전 4스레드 실험에서 전체 P99가 늘어난 7쌍 모두 반환 P99도 늘었습니다. 16스레드에서는 조회와 반환이 길어질 때 대기 시간도 함께 늘었습니다. 단일 조회 콜백은 조회와 초기화 사이의 응답 대기를 줄이고 두 응답을 확인합니다. 초기화 시간이 조회 구간에 포함되므로 전체 P99를 기준으로 비교하세요.

| Workload | Workers | Callback | End-to-end p99 in round order (ms) | Checkout p99 (ns) | Read p99 (ns) | Return p99 (ns) |
|---|---:|---|---|---:|---:|---:|
| echo | 4 | Postgres | 0.930, 0.709, 0.799, 0.719, 0.677, 0.755, 0.711, 0.844, 0.759, 0.778, 0.817, 0.749 | 229.5 | 419,354.5 | 396,667.0 |
| echo | 4 | SingleRead | 0.499, 0.483, 0.470, 0.475, 0.490, 0.475, 0.468, 0.482, 0.468, 0.489, 0.503, 0.495 | 208.0 | 475,771.0 | 334.0 |
| echo | 16 | Postgres | 3.117, 3.392, 2.739, 2.939, 2.812, 2.725, 2.767, 4.706, 2.834, 2.888, 2.695, 2.711 | 2,138,500.0 | 436,937.5 | 410,166.5 |
| echo | 16 | SingleRead | 1.923, 1.530, 3.191, 1.805, 1.831, 1.559, 1.692, 1.546, 1.739, 1.873, 1.479, 1.799 | 1,332,333.0 | 480,771.5 | 16,958.5 |
| point | 4 | Postgres | 1.072, 0.910, 0.855, 0.634, 0.827, 0.729, 0.759, 0.783, 0.834, 1.053, 0.990, 0.822 | 292.0 | 496,250.0 | 413,979.0 |
| point | 4 | SingleRead | 0.780, 0.664, 0.570, 0.509, 0.587, 0.595, 0.515, 0.534, 0.576, 0.658, 0.506, 0.503 | 208.5 | 563,249.5 | 375.0 |
| point | 16 | Postgres | 3.127, 3.462, 2.656, 3.036, 3.021, 2.858, 2.690, 3.876, 3.559, 3.091, 3.294, 4.020 | 2,372,521.0 | 522,499.5 | 437,604.0 |
| point | 16 | SingleRead | 2.126, 2.090, 1.470, 1.667, 1.709, 2.371, 1.682, 2.913, 3.129, 1.852, 1.613, 1.786 | 1,379,917.0 | 531,125.0 | 16,229.5 |

### Repeat the paired runs

Use the [server build](#server-pool-load) with Zig 0.17.1 ReleaseSafe, libpq 16 and PostgreSQL 17.5 on local Docker over loopback (Apple M5 Pro). Both paths call `withConnection` on a four-slot pool with a 10 s wait limit and verify the same bound result. Echo runs `SELECT $1::text` against v1.0.6 and v1.0.7. Point uses v1.0.7 for both paths because the new fixture adds a table with 10,001 rows. It runs `SELECT value FROM public.orm_load WHERE id = $1` with the key `stress`. This hot-key test does not cover cold storage or mixed writes.

```sh
export ORM_SOAK_CYCLES=100 ORM_LOAD_WORKERS=4 ORM_ITERATIONS=4000
ORM_PG_POINT=1 sh examples/check-postgres.sh
ORM_PG_POINT=1 ORM_PG_SINGLE_READ=1 sh examples/check-postgres.sh
```

Unset ORM_PG_POINT for echo and set ORM_PG_SINGLE_READ only on the new path. For 16 workers set ORM_LOAD_WORKERS=16 and ORM_ITERATIONS=2000. The commands above start separate fixtures. For the reported comparison, start the point fixture once and loop over the two binaries before its cleanup, retaining PGPORT and PGPASSWORD. Run point 4, echo 16, point 16, echo 4 for 12 rounds. Use regular first on odd rounds and SingleRead first on even rounds. No rounds were excluded. README reductions use unrounded per-path medians. Paired savings are the median of regular minus SingleRead in each round.

기본 키 실험은 같은 빌드에서 콜백 타입만 바꿨습니다. 매개변수 반환 실험은 v1.0.6과 현재 빌드를 비교했습니다. 단일 키를 반복한 로컬 결과로 운영 환경의 성능을 보장하지 않습니다.

## Pure Zig TLS lookup benchmark

Build the same [benchmark](../examples/integration/native_bench.zig) against each
revision by pointing `-Morm` at its `src/root.zig`. Docker and OpenSSL are required.

```sh
zig build-exe -OReleaseFast -fstrip --dep orm \
  -Mroot=examples/integration/native_bench.zig -Morm=src/root.zig \
  -femit-bin=/tmp/orm-native-bench
for engine in postgres mysql mariadb; do
  ORM_BENCH_ONLY=1 sh examples/check-remote.sh "$engine" /tmp/orm-native-bench
done
```

The fixture opens a local TCP endpoint with a test CA. One verified TLS
session reads a single hot primary key. After 100 warmups the benchmark
times 2,000 calls to `fetchInto`, checks each result and prints p50 and p99
in nanoseconds. This excludes connection setup, pool wait and session reset.
For paired measurements, pass an executable wrapper that alternates the two
binaries on the same fixture. Keep complete pairs and record both orders.
The regular remote check still runs the full authentication suite when
`ORM_BENCH_ONLY` is unset.

같은 테스트 DB에서 이전 버전과 변경 버전을 번갈아 실행하세요. 각 실행은
TLS 연결 하나에서 기본 키 하나를 100회 예열한 뒤 2,000회 조회합니다.
출력 단위는 나노초입니다. 연결 수립, 풀 대기, 세션 초기화 시간은 제외하므로
위의 풀 지연 시간과 직접 비교할 수 없습니다.

## 3.4 release measurements

Apple M5 Pro, Zig 0.17.1, same host, v3.1.0 versus the 3.4 candidate.
Run both revisions with the 3.4 harness. These measurements describe this host.
SQLite uses four pooled in-memory connections and ReleaseSafe. Each cell is
the median of eight runs, alternating ABBA, 160,000 SELECT calls per run.
Set ORM_LOAD_WORKERS and ORM_ITERATIONS to the workers and iterations below.
All 7,680,000 calls succeeded with no rejection, failure or reconnect.

| Workers | Iterations each | Baseline ops/s | Candidate ops/s | Baseline P99 µs | Candidate P99 µs |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 40000 | 547375 | 541763 | 57.31 | 57.46 |
| 16 | 10000 | 202310 | 203223 | 172.52 | 160.92 |
| 64 | 2500 | 204166 | 203893 | 502.42 | 502.23 |

An initial six-pair test with only 3,000 calls per worker showed 5.9% higher
four-worker P99. The longer test reduced this difference to 0.25%. Throughput
at four workers remained about 1% lower. Small differences can reflect scheduling.

For [TLS lookups](#pure-zig-tls-lookup-benchmark) use ReleaseFast and the
same Docker fixture per engine. Each condition has six runs. Alternate
baseline, candidate, timed candidate, then reverse. Set ORM_QUERY_TIMEOUT_MS
to 5000 for the timed candidate and zero otherwise. Values are median P50/P99
in µs with one persistent connection. A deadline adds a concurrent timer.

| Engine | Baseline | Candidate | Candidate with 5 s deadline |
| --- | ---: | ---: | ---: |
| PostgreSQL | 131.06 / 168.92 | 125.81 / 163.65 | 133.77 / 177.75 |
| MySQL | 238.67 / 304.50 | 239.44 / 307.54 | 247.63 / 296.83 |
| MariaDB | 244.48 / 296.04 | 243.04 / 306.42 | 245.85 / 295.67 |

MySQL and MariaDB P99 increased by 1.0% and 3.5% with deadlines disabled.
Do not infer that timers improve tail latency from these short samples.

Run `python3 tools/scale.py /path/to/checkout` on macOS or Linux to build
stripped static libraries exposing generated SQL strings with a runtime index.
This exercises plan generation, excluding database drivers. At 500 tables
and 5,000 plans the baseline took 1.130 s and produced 473,816 bytes.
The candidate took 1.139 s and produced 473,824 bytes. Peak child RSS was
238,656 and 240,032 KiB respectively. Single builds include compiler startup.

SQLite 연결 4개로 768만 건을 조회해 모두 성공했습니다. 16스레드 P99는
약 6.7% 줄었고 4스레드는 0.25% 늘었습니다. 단일 TLS 연결에서 MySQL과
MariaDB P99는 각각 1.0%, 3.5% 증가했습니다. 환경과 측정 시간에 따라
달라질 수 있으므로 위 표의 처리량과 지연 시간을 함께 확인하세요.

## 3.5 peer comparison

Run `sh tools/peers/compare.sh` at the repository root with Zig 0.17.1,
Git, OpenSSL, Docker and libpq installed. On Homebrew set
`LIBRARY_PATH="$(brew --prefix libpq)/lib"`. The [runner](../tools/peers/compare.sh)
fetches [pg.zig](https://github.com/karlseguin/pg.zig/tree/59e71ce87238b29a67b897e553d2b97db2cea75c)
and [zig-sqlite](https://github.com/vrischmann/zig-sqlite/tree/1eba1e490629897e71dc3a23aad6fe9a319e0c82).
These are optional benchmark dependencies. The library does not import them.

Apple M5 Pro, ReleaseSafe, six alternating runs per adapter, 500 warmups
and 10,000 timed queries per run. Each call binds one increasing i64 and
checks the returned integer. Table entries are medians of the six percentiles.
PostgreSQL uses one persistent connection per adapter on the same local
PostgreSQL 17.5 Docker server. SQLite uses separate memory databases linked
to the same amalgamation. No pools, TLS, disk writes or statement caches.
The [source](../tools/peers/read.zig) measures the normal query and cleanup
path for each API. zig-sqlite uses one(), while the cursor paths also
verify end of input. Round trips and buffering differ. These are end-to-end
results for a trivial SELECT, not a ranking for application queries.

| API | P50 ns | P99 ns |
| --- | ---: | ---: |
| pg.zig query | 242916.5 | 283333.5 |
| zig-orm libpq query | 126916.5 | 151750 |
| zig-sqlite one | 334 | 458 |
| zig-orm SQLite query | 375 | 458.5 |

동일한 정수 한 개를 바인딩하는 단순 조회입니다. PostgreSQL은 같은 서버,
SQLite는 같은 라이브러리를 사용했습니다. PostgreSQL에서는 libpq 경로의
중앙 지연이 낮았고 SQLite에서는 zig-sqlite의 중앙 지연이 낮았습니다.
API별 결과 소비 방식에 차이가 있으므로 실제 서비스 쿼리로 다시 측정하세요.

### Performance checks in CI

Run `python3 tools/regression.py /path/to/v3.1.0` from this checkout.
Each worker count (4, 16, 64) uses six alternating pairs of 64,000
SQLite reads per build. The check rejects errors and mismatched workloads.
It fails if at least five pairs get worse on the same metric and the
median paired P99 ratio exceeds 1.25 or the corresponding throughput ratio
falls below 0.85. These initial thresholds detect large changes on shared
runners. A passing job cannot exclude a smaller slowdown.

### Result arena capacity

On the same host, `result.arena.queryCapacity()` before deinit dropped from
296 to 84 bytes for a single SQLite row and from 2,266,300 to 360,048 bytes
for 10,000 PostgreSQL rows between v3.1.0 and the 3.5 candidate. Each row
has an i64 and the three-byte string Ada. These figures measure the result
arena's reserved capacity. They exclude database buffers, libpq storage
and other process memory. The [probe](../examples/integration/arena_bench.zig)
uses an in-memory SQLite database and a loopback PostgreSQL server with
user and database postgres. Set PGPORT and PGPASSWORD for the test server.

```sh
zig build-exe -OReleaseSafe --dep orm -Mroot=examples/integration/arena_bench.zig \
  -OReleaseSafe -lc -lsqlite3 -lpq -Morm=src/root.zig -femit-bin=/tmp/orm-arena
/tmp/orm-arena
```

결과 전용 arena의 예약 용량은 SQLite 한 행에서 296→84바이트,
PostgreSQL 1만 행에서 2,266,300→360,048바이트로 줄었습니다.
DB 버퍼와 프로세스 전체 메모리는 포함하지 않습니다.

## Repeated reads after v3.5.0

The 3.4 comparison saw MySQL and MariaDB P99 rise by 1.0% and 3.5%.
The old driver prepared, executed and closed on each lookup in both
revisions. That common cost cannot explain the small historical differences
by itself. The new path removes a round trip on a repeated SELECT. It caches
one handle per live TLS connection, never the returned data. Each execution
still validates column types, lengths and transaction status.

Use the [TLS benchmark](#pure-zig-tls-lookup-benchmark) with v3.5.0 and main,
ReleaseFast on Apple M5 Pro, Zig 0.17.1. Run a wrapper with the following
body on each fixture, with BASE and NEW pointing to absolute binary paths.

```sh
set -eu
for cycle in 1 2 3 4 5; do
  for binary in "$BASE" "$NEW" "$NEW" "$BASE"; do
    echo "$binary"
    ORM_QUERY_TIMEOUT_MS=0 "$binary"
  done
done
```

Each process opens its own connection, warms it with 100 reads and times
2,000 reads. Compare the median P99 of ten runs per binary on the same
server. MySQL fell from 313.25 to 140.00 µs. MariaDB fell from 559.42 to
178.19 µs, with baseline P99 ranging from 350 to 1,440 µs. One MariaDB
pair regressed from 548 to 606 µs. Expect variation on shared machines.
A different query on every call or a single query per pool lease cannot
benefit from reuse across resets.

### SQLite first row

Run `sh tools/peers/compare.sh sqlite` with Git and Zig 0.17.1. The
[fixture](../tools/peers/sqlite.zig) links the same SQLite library for both
adapters. ReleaseSafe, ten runs, alternating order. Each run discards 50
warmup batches and times 1,000 batches of 100 calls. Validate each bound
integer and divide batch time by 100 before taking medians. These figures
cannot be compared directly with individually timed samples above.

On v3.5.0, checking for a second row took the cursor path from 347.71 to
365.21 ns per call. The peer's one() stops at the first row. On main,
the same cursor paths took 352.29 and 366.88 ns. The new db.one() took
351.46 ns versus 350.21 ns for zig-sqlite. Reusing the prepared statement
took 56.88 ns versus 62.50 ns. The prepared path rebinds every parameter,
resets after errors and skips clearing scalar bindings that own no buffers.

```zig
const Find = Users.select(.sqlite, &.{.id}, .id);
var stmt = try db.prepareRead(Find);
defer stmt.close();
const row = try stmt.one(.{42}) orelse return error.UserNotFound;
std.debug.print("id={d}\n", .{row.id});
```

기존 비교에서는 zig-orm만 두 번째 행이 있는지 검사했습니다. 첫 행만 읽도록
맞추면 단발 조회의 차이는 0.4%입니다. 준비 구문 재사용 결과는 같은 정수
조회에 한정됩니다. MariaDB는 10쌍 중 한 쌍에서 P99가 증가했으며, 매번
서로 다른 SQL을 사용하거나 세션을 초기화하면 구문 재사용 효과가 없습니다.
