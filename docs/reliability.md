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
