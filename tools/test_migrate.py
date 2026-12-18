"""Run only against the disposable databases created by examples/check-*.sh."""
import json
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from tempfile import TemporaryDirectory

from contextlib import closing
from orm import generate, inspect, seed
from migrate import connect, diff, load, migrate


def check(engine, database, folder):
    path = folder / "0001_people.json"
    initial = {"up": ["CREATE TABLE orm_people (id BIGINT NOT NULL PRIMARY KEY)"],
               "down": ["DROP TABLE orm_people"]}
    path.write_text(json.dumps(initial))

    def run(command="up", allow=False):
        steps = load(folder)
        return migrate(connect(engine, database), engine, steps, command, allow)

    def reject(message, command="up"):
        try:
            run(command)
        except (RuntimeError, ValueError) as exc:
            assert message in str(exc), exc
        else:
            raise AssertionError("unsafe migration accepted")

    def race(_):
        try:
            return run()
        except RuntimeError as exc:
            assert "already running" in str(exc)
            return 0

    with ThreadPoolExecutor(2) as workers:
        assert sum(workers.map(race, range(2))) == 1
    assert run() == 0
    schema = {"orm_people": {"id": "BIGINT NOT NULL"}}
    if engine == "mariadb":
        schema["orm_people"]["id"] = "bigint(20) NOT NULL"
    with closing(connect(engine, database)) as db:
        live = inspect(db, engine, ["orm_people"])
        assert 'Table_orm_people' in generate(live, engine)
        assert seed(db, engine, {"orm_people": [{"id": 1}]}) == 1
        try:
            seed(db, engine, {"orm_people": [{"id": 2}, {"id": 1}]})
        except Exception:
            pass
        else:
            raise AssertionError("duplicate key accepted")
        assert seed(db, engine, {"orm_people": [{"id": 2}]}) == 1
    assert not diff(connect(engine, database), engine, schema)
    assert diff(connect(engine, database), engine, {"orm_people": {"label": "TEXT"}})
    path.write_text(json.dumps(initial) + " ")
    reject("history mismatch")
    path.write_text(json.dumps(initial))
    reject("potential data loss", "down")
    assert run("down", True) == 1
    assert run() == 1
    bad = folder / "0002_partial.json"
    bad.write_text(json.dumps({"up": ["CREATE TABLE orm_partial (id INTEGER)", "INVALID SQL"],
                               "down": ["DROP TABLE orm_partial"]}))
    try:
        run()
    except Exception as exc:
        assert "syntax" in str(exc).lower(), exc
    else:
        raise AssertionError("invalid SQL succeeded")
    if engine in ("mysql", "mariadb"):
        reject("incomplete applying")
    else:
        bad.unlink()
        assert run() == 0
        assert diff(connect(engine, database), engine, {"orm_partial": {"id": "INTEGER"}})
    print(engine, "migration checks passed")


if __name__ == "__main__":
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        engine = sys.argv[1] if len(sys.argv) > 1 else "sqlite"
        database = {"sqlite": str(root / "test.db"), "postgres": "postgres"}.get(engine, "fixture")
        check(engine, database, root)
