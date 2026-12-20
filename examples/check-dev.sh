#!/bin/sh
set -eu
tmp=$(mktemp -d)
pid=
cleanup() {
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; wait "$pid" || true; fi
    rm -rf "$tmp"
}
trap cleanup EXIT
python3 -B tools/migrate.py up "$tmp/test.db" examples/migrations
python3 -B tools/orm.py inspect "$tmp/test.db" > "$tmp/schema.json"
python3 -B tools/migrate.py diff "$tmp/test.db" "$tmp/schema.json"
python3 -B tools/orm.py seed "$tmp/test.db" --fixture examples/seed.json
python3 -B tools/orm.py generate "$tmp/test.db" > "$tmp/generated.zig"
cat >> "$tmp/generated.zig" <<'ZIG'
test {
    const db = try orm.Db.open("test.db");
    defer db.close();
    var rows = try db.query(Table_users.select(.sqlite, &.{.name}, .id), .{2});
    defer rows.close();
    try @import("std").testing.expectEqualStrings("Grace", (try rows.next()).?.name);
}
ZIG
zig test -lc -lsqlite3 --dep orm -Mroot="$tmp/generated.zig" -Morm=src/root.zig --test-no-exec -femit-bin="$tmp/check"
(cd "$tmp" && ./check)
zig build docs rest
test -s zig-out/docs/index.html
./zig-out/bin/orm-rest &
pid=$!
python3 - <<'PY'
import http.client, json, time
for i in range(40):
    conn = http.client.HTTPConnection("127.0.0.1", 8080, timeout=3)
    try:
        conn.connect()
        break
    except ConnectionRefusedError:
        time.sleep(.1)
for path, code in [("/users",200),("/users/2",200),("/users/3",404),("/users/abc",400),
                   ("/users/9223372036854775808",400),("/other",404)]:
    conn.request("GET", path)
    response = conn.getresponse()
    assert response.status == code
    body = response.read()
    if code == 200:
        data = json.loads(body)
        assert (data[1] if path == "/users" else data) == {"id":2,"name":"Grace"}
    conn.close()
PY
kill -0 "$pid"
