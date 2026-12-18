"""Versioned, operator-reviewed SQL migrations. One SQL statement per array item."""
import argparse
import hashlib
import json
import os
import re
import sqlite3
import sys
from contextlib import closing
from pathlib import Path

HISTORY = "zig_orm_history"
IDENT = re.compile(r"[A-Za-z_][A-Za-z_0-9]*")
MYSQL = ("mysql", "mariadb")


def connect(engine, database):
    if engine == "sqlite":
        return sqlite3.connect(database, isolation_level=None, timeout=10)
    if engine == "postgres":
        import psycopg
        return psycopg.connect(dbname=database, autocommit=True, connect_timeout=5)
    import pymysql
    return pymysql.connect(database=database, host=os.getenv("ORM_HOST", "127.0.0.1"),
                           port=int(os.getenv("ORM_PORT", "3306")), user=os.environ["ORM_USER"],
                           password=os.environ["ORM_PASSWORD"], autocommit=True, connect_timeout=5)


def load(directory):
    steps = []
    for path in sorted(directory.glob("*.json")):
        if not re.fullmatch(r"[0-9]{4}_[a-zA-Z0-9_]+\.json", path.name):
            raise ValueError(f"invalid migration filename {path.name}")
        if int(path.name[:4]) != len(steps) + 1:
            raise ValueError("versions must be consecutive starting at 0001")
        raw = path.read_bytes()
        data = json.loads(raw)
        for direction in ("up", "down"):
            sql = data[direction]
            if not isinstance(sql, list) or not sql or not all(isinstance(q, str) and q.strip() for q in sql):
                raise ValueError(f"{path}: expected a nonempty {direction} statement array")
        steps.append((path.name, hashlib.sha256(raw).hexdigest(), data))
    return steps


def lock(cur, engine):
    if engine == "sqlite":
        cur.execute("BEGIN IMMEDIATE")
    elif engine == "postgres":
        cur.execute("BEGIN")
        cur.execute("SELECT pg_try_advisory_xact_lock(1998063117)")
        if not cur.fetchone()[0]:
            raise RuntimeError("migration already running")
    else:
        cur.execute("SELECT GET_LOCK(CONCAT('orm:', MD5(DATABASE())), 10)")
        if cur.fetchone()[0] != 1:
            raise RuntimeError("migration lock unavailable")


def migrate(db, engine, steps, command, allow_loss=False):
    # Own the session. Closing it releases MySQL's named lock even after errors.
    with closing(db), closing(db.cursor()) as cur:
        lock(cur, engine)
        cur.execute(f"""CREATE TABLE IF NOT EXISTS {HISTORY} (
            version INTEGER PRIMARY KEY, filename VARCHAR(255) NOT NULL,
            digest CHAR(64) NOT NULL, state VARCHAR(16) NOT NULL,
            applied_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP)""")
        cur.execute(f"SELECT version, filename, digest, state FROM {HISTORY} ORDER BY version")
        history = cur.fetchall()
        for i, (version, name, digest, state) in enumerate(history):
            if state != "applied":
                raise RuntimeError(f"{name}: incomplete {state}, inspect the database before repair")
            if version != i + 1 or i >= len(steps) or steps[i][:2] != (name, digest):
                raise ValueError(f"migration history mismatch at {version}")
        current = len(history)
        indexes = range(current, len(steps)) if command == "up" else []
        if command == "down" and current:
            indexes = [current - 1]
        if command == "status":
            for i, (name, _, _) in enumerate(steps):
                print(name, "applied" if i < current else "pending")
        if not allow_loss:
            for i in indexes:
                name, _, data = steps[i]
                if command == "down" or data.get("destructive") or any(
                    re.search(r"\b(DROP|TRUNCATE|DELETE|UPDATE|REPLACE|MODIFY|CHANGE|RENAME)\b|ALTER\s+COLUMN", q, re.I)
                    for q in data[command]
                ):
                    raise ValueError(f"{name}: potential data loss, review SQL and pass --allow-loss")
        bind = "?" if engine == "sqlite" else "%s"
        for i in indexes:
            name, digest, data = steps[i]
            version = i + 1
            if command == "up":
                cur.execute(f"INSERT INTO {HISTORY}(version,filename,digest,state) VALUES "
                            f"({version},{bind},{bind},'applying')", (name, digest))
            else:
                cur.execute(f"UPDATE {HISTORY} SET state='reverting' WHERE version={version}")
            for sql in data[command]:
                cur.execute(sql)
            if command == "up":
                cur.execute(f"UPDATE {HISTORY} SET state='applied' WHERE version={version}")
            else:
                cur.execute(f"DELETE FROM {HISTORY} WHERE version={version}")
        if engine not in MYSQL:
            cur.execute("COMMIT")
        return len(indexes)


def diff(db, engine, schema):
    """Compare only tables listed in the manifest. Never execute proposed DDL."""
    changes = []
    with closing(db), closing(db.cursor()) as cur:
        for table, fields in schema.items():
            if not IDENT.fullmatch(table) or not fields:
                raise ValueError("invalid table or empty schema")
            if engine == "sqlite":
                cur.execute("SELECT name,type,[notnull] FROM pragma_table_info(?)", (table,))
            else:
                scope = "DATABASE()" if engine in MYSQL else "current_schema()"
                coltype = "column_type" if engine in MYSQL else "data_type"
                cur.execute(f"SELECT column_name,{coltype},is_nullable='NO' FROM information_schema.columns "
                            f"WHERE table_schema={scope} AND table_name=%s", (table,))
            actual = {n: (t.lower(), bool(required)) for n, t, required in cur.fetchall()}
            if not actual:
                changes.append(f"missing table {table}")
            for col, decl in fields.items():
                expected = (decl.removesuffix(" NOT NULL").lower(), decl.endswith(" NOT NULL"))
                if col not in actual:
                    changes.append(f"missing {table}.{col} {decl}")
                elif actual[col] != expected:
                    changes.append(f"REVIEW {table}.{col}: {actual[col]} -> {expected}")
            for col in sorted(actual.keys() - fields.keys()):
                changes.append(f"DATA LOSS if removed: {table}.{col}")
    return changes


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["up", "down", "status", "diff"])
    parser.add_argument("database", help="SQLite path or server database name")
    parser.add_argument("source", type=Path, help="migration directory or diff manifest")
    parser.add_argument("--engine", choices=["sqlite", "postgres", *MYSQL], default="sqlite")
    parser.add_argument("--allow-loss", action="store_true")
    args = parser.parse_args()
    if args.command == "diff":
        if args.engine == "sqlite" and not Path(args.database).is_file():
            parser.error("diff requires an existing SQLite file")
        schema = json.loads(args.source.read_text())
        if not isinstance(schema, dict) or not schema:
            parser.error("expected a nonempty schema object")
        changes = diff(connect(args.engine, args.database), args.engine, schema)
        for change in changes:
            print(change)
        return 2 if changes else 0
    if not args.source.is_dir():
        parser.error("expected a migration directory")
    steps = load(args.source)
    n = migrate(connect(args.engine, args.database), args.engine, steps, args.command, args.allow_loss)
    if args.command != "status":
        print(f"{n} migration(s) changed")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        sys.exit(f"migration failed: {exc}")
