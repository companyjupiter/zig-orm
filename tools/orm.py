"""Inspect existing tables, generate Zig models and load JSON fixtures."""
import argparse
from contextlib import closing
import json
from pathlib import Path
import sys

from migrate import connect, HISTORY, IDENT, MYSQL


def identifier(name):
    if not isinstance(name, str) or not IDENT.fullmatch(name):
        raise ValueError(f"unsupported SQL identifier: {name!r}")
    return name


def inspect(db, engine, tables):
    result = {}
    with closing(db.cursor()) as c:
        if engine == "sqlite":
            c.execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT GLOB 'sqlite_*' ORDER BY name")
        else:
            scope = "DATABASE()" if engine in MYSQL else "current_schema()"
            c.execute(f"SELECT table_name FROM information_schema.tables WHERE table_schema={scope} "
                      "AND table_type='BASE TABLE' ORDER BY table_name")
        names = [n for n, in c.fetchall() if n != HISTORY]
        for table in tables or names:
            if table not in names:
                raise ValueError(f"unknown table: {table}")
            identifier(table)
            if engine == "sqlite":
                c.execute("SELECT name,type,[notnull] FROM pragma_table_info(?) ORDER BY cid", (table,))
            else:
                kind = "column_type" if engine in MYSQL else "data_type"
                c.execute(f"SELECT column_name,{kind},is_nullable='NO' FROM information_schema.columns "
                          f"WHERE table_schema={scope} AND table_name=%s ORDER BY ordinal_position", (table,))
            result[table] = {identifier(n): t + (" NOT NULL" if required else "")
                             for n, t, required in c.fetchall()}
    return result


def generate(schema, engine):
    fields = {"bigint": "i64", "double precision": "f64", "double": "f64",
              "boolean": "bool", "text": "[]const u8"}
    if engine == "sqlite":
        fields.update(integer="i64", real="f64", blob="orm.Blob")
    if engine in MYSQL:
        fields.update({"bigint(20)": "i64", "tinyint(1)": "bool"})
    lines = ['const orm = @import("orm");', '']
    for name, columns in schema.items():
        lines.append(f'pub const Table_{identifier(name)} = orm.Model("{name}", struct {{')
        for col, decl in columns.items():
            typ = decl.removesuffix(" NOT NULL").lower()
            if typ.startswith("varchar(") or typ == "character varying":
                typ = "text"
            if typ not in fields or col in ("_", "undefined", "null"):
                raise ValueError(f"unsupported field {name}.{col} ({decl}), map manually")
            optional = "" if decl.endswith(" NOT NULL") else "?"
            lines.append(f'    @"{identifier(col)}": {optional}{fields[typ]},')
        lines.extend(["});", ""])
    return "\n".join(lines)


def seed(db, engine, fixture):
    if not isinstance(fixture, dict) or not fixture:
        raise ValueError("expected a table-to-rows object")
    schema = inspect(db, engine, list(fixture))
    quote = "`" if engine in MYSQL else '"'
    bind = "?" if engine == "sqlite" else "%s"
    count = 0
    with closing(db.cursor()) as c:
        c.execute("BEGIN")
        try:
            for table, rows in fixture.items():
                if not isinstance(rows, list):
                    raise ValueError("expected an array of records")
                for row in rows:
                    if not isinstance(row, dict) or not row or row.keys() - schema[table].keys():
                        raise ValueError(f"invalid columns in {table}")
                    cols = ", ".join(quote + identifier(k) + quote for k in row)
                    params = ", ".join([bind] * len(row))
                    c.execute(f"INSERT INTO {quote}{table}{quote} ({cols}) VALUES ({params})", tuple(row.values()))
                    count += 1
            c.execute("COMMIT")
        except Exception:
            c.execute("ROLLBACK")
            raise
    return count


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["inspect", "generate", "seed"])
    parser.add_argument("database")
    parser.add_argument("--engine", choices=["sqlite", "postgres", *MYSQL], default="sqlite")
    parser.add_argument("--table", action="append")
    parser.add_argument("--fixture", type=Path)
    args = parser.parse_args()
    if args.engine == "sqlite" and not Path(args.database).is_file():
        parser.error("expected an existing SQLite database")
    with closing(connect(args.engine, args.database)) as db:
        if args.command == "seed":
            if not args.fixture or args.table:
                parser.error("seed requires --fixture and uses table names from that file")
            if args.engine == "sqlite":
                db.execute("PRAGMA foreign_keys=ON")
            print(seed(db, args.engine, json.loads(args.fixture.read_text())), "rows inserted")
        else:
            schema = inspect(db, args.engine, args.table)
            print(generate(schema, args.engine) if args.command == "generate" else json.dumps(schema, indent=2))


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        sys.exit(f"orm: {exc}")
