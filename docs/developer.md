# Developer tools / 개발 도구

Use Python 3.10+ and Zig 0.17.1. Run in a fresh checkout with a new demo database.

```sh
python3 -B tools/migrate.py up demo.db examples/migrations
python3 -B tools/orm.py inspect demo.db > schema.json
python3 -B tools/orm.py generate demo.db > models.zig
python3 -B tools/orm.py seed demo.db --fixture examples/seed.json
```

Use `--table users` to limit inspection or generation. The server options and environment are shared with the [migration CLI](migrations.md). Inspection covers base tables in the current schema excluding migration history. Models use `Table_<table>` names and declaration order. Review nullable keys, generated columns and database constraints. Unsupported identifiers or types stop generation. Output is a starting point, not a schema migration. Seed reads a JSON object mapping table names to lists of records. It uses parameter binding and one transaction. Use transactional tables. Rerunning inserts again, so duplicate keys fail.

기존 DB의 컬럼과 NULL 허용 여부를 읽어 모델을 생성합니다. 서버는 PostgreSQL, MySQL, MariaDB를 지원합니다. 생성한 파일에서 키와 기본값을 검토하세요. 시드는 개발용 DB에서 실행하세요.

## Runtime filters

```zig
var matches = try Users.search(db, allocator, .sqlite, &.{.name}, .{
    .filters = &.{ .{ .field = .age, .op = .gte }, .{ .field = .name, .op = .like } },
    .order_by = .id, .bind_limit = true, .bind_offset = true,
}, .{ minimum_age, pattern, page_size, offset });
defer matches.deinit();
```

Here minimum_age is ?i64 and pattern is ?[]const u8. Each null omits that predicate. With all nulls the search can return all rows up to the supplied limit. Do not use optional filters for access control. Up to six single-value predicates are supported because each subset generates a typed plan. Use find for grouping or multi-value filters. Bind the u32 page size and offset after all optional values, even if some filters are skipped. For keyset pagination replace bind_offset with bind_after and pass the previous ID before page_size.

런타임 필터마다 옵셔널 값을 하나씩 전달합니다. null은 해당 조건만 생략하며 페이지 크기와 오프셋은 생략하지 않습니다. 두 값은 u32입니다. 커서 방식은 bind_offset 대신 bind_after를 사용하고 페이지 크기 앞에 이전 ID를 전달합니다. 모든 필터가 생략될 수 있으므로 접근 권한 검사에는 사용하지 마세요.

## Local API reference and HTTP demo

```sh
zig build docs
python3 -m http.server --bind 127.0.0.1 --directory zig-out/docs 8000
```

Open http://127.0.0.1:8000/ for the generated Zig reference. In another terminal run `zig build rest` then `./zig-out/bin/orm-rest`. GET http://127.0.0.1:8080/users or /users/2 to query SQLite. This is a single-threaded, read-only loopback demo using an in-memory database. Stop with Ctrl+C. Run `sh examples/check-dev.sh` for the end-to-end check.

## Build the documentation site

The [English](https://companyjupiter.github.io/zig-orm/) and [Korean](https://companyjupiter.github.io/zig-orm/ko.html) guides include a compiler-generated [API reference](https://companyjupiter.github.io/zig-orm/api/). Successful releases trigger a Pages build from the latest published tag. The documentation workflow can also be run manually to refresh that tag.

```sh
python3 -m venv .zig-cache/docs-env
.zig-cache/docs-env/bin/pip install Markdown==3.8.2
.zig-cache/docs-env/bin/python tools/build_site.py
python3 -m http.server --bind 127.0.0.1 --directory zig-out/site 8000
```

Open http://127.0.0.1:8000/ in a browser. The API uses WebAssembly and loads its source archive over HTTP. Use a clean checkout when building for publication.
