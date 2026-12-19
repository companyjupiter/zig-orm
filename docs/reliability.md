# Reliability checks

## SQLite mixed workload

```sh
ORM_SECONDS=120 sh examples/check-mixed.sh
ORM_SECONDS=86400 sh examples/check-mixed.sh
ORM_SOAK_CYCLES=100000 zig build soak -Doptimize=ReleaseSafe
```

The mixed runner creates a fresh temporary directory, writes one revision and verifies it four times inside each transaction step. It commits every ten revisions, pauses 10 ms and closes and reopens the file after 100 transactions. A final independent open checks the last revision. The timer uses awake time. Keep the host awake and redirect stderr to retain the progress log. The script removes only its own temporary directory. This is a paced single-writer durability check, not a throughput or power-loss test.

On macOS with Zig 0.17.1 ReleaseSafe a 120.182 s run completed 97,000 writes, 388,000 verified reads plus reopen checks and a final successful reopen. Maximum RSS reported by macOS time was 3,145,728 bytes. In a separate 100,000-cycle run, result allocations and open SQLite statements returned to zero after each cycle. CI runs a short smoke test. The 24-hour command is a reproduction procedure and is not counted as a pass until the process exits successfully.

SQLite 파일에 쓰기 1회당 읽기 4회를 검증합니다. 120초 실험은 쓰기 97,000건과 읽기 388,000건을 완료했습니다. 이 결과와 24시간 장기 검사는 별개입니다. 테스트를 중지하면 완료로 집계하지 마세요.

## PostgreSQL restart and disconnects

```sh
zig build -Dsqlite=false -Dpostgres=true
zig build pg-restart -Dsqlite=false -Dpostgres=true
python3 examples/check-restart.py
ORM_DISCONNECT_SWEEP=1 ORM_ITERATIONS=100 sh examples/check-postgres.sh
```

The [restart fixture](../examples/check-restart.py) creates an isolated loopback PostgreSQL 17.5 container with a random password. It loads 1,000,000 primary keys. The same Zig process keeps a one-slot managed pool alive across Docker stop and start. With the server stopped the checkout must return ConnectionUnavailable without calling the reader. After startup the next checkout must reconnect once. The probe verifies 102 reads across the run. A final SQL scan checks row count, sum (1,000,001,000,000) and every value against twice its key. The fixture deletes its own container and anonymous volumes. This covers a clean stop and restart, not an abrupt power failure.

The separate disconnect sweep deliberately interrupts 1% of leased sockets. It checks recovery accounting and verifies an extra read. See [timings](performance.md#pool-disconnect-sweep).

PostgreSQL 100만 행을 저장한 후 컨테이너 중단과 재시작을 실제로 수행합니다. 서비스 중단 중에는 콜백이 실행되지 않아야 하며, 재시작 후 재연결 횟수와 전체 데이터 일치 여부를 확인합니다. 별도 연결 끊김 검사에서는 대여한 소켓 중 1%를 중단합니다.
