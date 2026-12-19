# Setup and reporting / 설치 진단과 제보

From a release checkout with Python 3.10 or newer, run:

```sh
python3 tools/doctor.py
```

The check runs locally. It compares Zig with the pinned compiler and uses an in-memory SQLite database to create, insert and read one typed row. It prints version and platform information. It does not test remote drivers or send a report. For SQLite failures check the system development package and run `zig build test`. For compiler mismatches use the version in `.zigversion`.

[Report a problem or request a change](https://github.com/companyjupiter/zig-orm/issues/new/choose). Review all output first. Use synthetic data and include a minimal reproduction. Remove credentials, local paths and production records. For sensitive findings follow [security reporting](../SECURITY.md).

저장소 루트에서 진단 도구를 실행하면 Zig 버전과 SQLite 메모리 DB의 저장·조회를 확인합니다. 자동 전송은 없습니다. 민감한 정보는 지우고 버전, 재현 순서, 기대한 결과와 실제 결과를 남겨주세요. 보안 문제는 공개 이슈에 작성하지 마세요.

## Compare paired latency samples

Run the [focused harness](performance.md#reproduce-a-focused-run) with the same fixture, operation and worker count, alternating the order of the two builds. Keep each complete run in its own text file. Pass each pair in baseline, candidate order even for rounds where the candidate ran first.

```sh
python3 tools/compare.py --pair base1.log new1.log --pair base2.log new2.log
```

A positive paired saving means lower candidate latency. The tool reports the number of winning pairs, ties, per-build median p99 and median paired time saved. It rejects interrupted runs, mixed sizes, repeated paths and missing measurements. Check that the database, SQL, pool size and configuration match yourself. These cannot all be inferred from logs. Include failed runs separately when reporting reliability. Two pairs illustrate the command only. Use more repetitions to examine variation.

같은 조건에서 실행 순서를 바꿔 가며 측정하세요. 각 쌍의 첫 파일은 기준 빌드입니다. 중앙값만 보지 말고 개선 횟수와 회차별 차이도 함께 확인하세요. 실패한 측정은 안정성 결과에 따로 기록하세요.
