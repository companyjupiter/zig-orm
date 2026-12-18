# Versioned migrations / 버전별 마이그레이션

Use Python 3.10+ from the repository root. SQLite uses the standard library. This CLI is independent of the older SQLite user_version helper. Do not point both at the same schema.

```sh
python3 tools/migrate.py status demo.db examples/migrations
python3 tools/migrate.py up demo.db examples/migrations
python3 tools/migrate.py diff demo.db examples/schema.json
```

`up` applies all pending steps. `down` reverses exactly the last step and requires `--allow-loss`. Each numbered JSON file starts at 0001 and contains nonempty up/down arrays with one trusted statement per item. Never put transaction control, session changes or history edits inside steps. Use engine-specific directories for dialect differences. Mark any risky step with `"destructive": true`. Common destructive keywords also trigger a warning and refusal without the flag. The keyword check is conservative and cannot certify SQL safety. Review SQL and backups before execution.

`diff` compares the listed tables against a JSON map of column declarations. It reports missing tables, missing/extra fields and type/nullability differences. Use the engine's metadata spelling, including MariaDB display widths. Append uppercase ` NOT NULL` for required fields. Exit codes are 0 for match, 2 for differences and 1 for execution errors. Keys, indexes, defaults and unlisted tables are outside the comparison. No DDL is generated or run by diff.

## Servers

Install optional adapters in a virtual environment with `python -m pip install -r tools/requirements.txt`. Pass the database name in place of demo.db and choose `--engine postgres`, `--engine mysql` or `--engine mariadb`. Use libpq environment variables for PostgreSQL. For MySQL/MariaDB supply ORM_USER and ORM_PASSWORD, optionally ORM_HOST and ORM_PORT (default 127.0.0.1:3306). Use a trusted local connection or secure tunnel. Do not put passwords in migration files.

SQLite uses BEGIN IMMEDIATE. PostgreSQL uses a transaction advisory lock. Both roll back a failed run. MySQL and MariaDB use a database-scoped named lock and persist applying/reverting before DDL. All runners check applied filenames and SHA-256 digests against zig_orm_history. Status initializes the history table if absent. It does not apply migrations.

## 장애 시 복구

이미 적용된 파일은 공백까지 포함해 수정하지 마세요. 원본 파일을 복원한 뒤 새 번호로 변경 사항을 추가하세요. MySQL과 MariaDB는 DDL을 자동 커밋할 수 있습니다. 적용 중단 상태에서는 자동 재시도하지 않습니다. 작업자를 모두 중지하고 백업과 실제 스키마를 대조하세요. 이전 상태로 복구하거나 변경을 수동으로 완료한 뒤에만 관리자가 기록을 실제 상태에 맞게 정정해야 합니다. 검증 없이 이력 행을 삭제하지 마세요.

`down`은 한 단계만 되돌립니다. 데이터가 사라질 수 있어 명시적인 `--allow-loss`가 필요합니다. `diff`는 지정한 테이블의 컬럼명, 선언 타입, NULL 허용 여부를 비교하며 변경문을 실행하지 않습니다. 기본 예제는 새 SQLite 파일에 사용하세요.
