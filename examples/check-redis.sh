#!/bin/sh
set -eu
tmp=$(mktemp -d /tmp/zig-orm-redis.XXXXXXXX)
export ORM_REDIS_SOCKET="$tmp/redis.sock"
"${REDIS_SERVER:-redis-server}" --port 0 --unixsocket "$ORM_REDIS_SOCKET" --unixsocketperm 700 --dir "$tmp" --save '' --appendonly no >"$tmp/log" 2>&1 &
pid=$!
cleanup() {
    kill "$pid" 2>/dev/null || true
    wait "$pid" || true
    rm -rf "$tmp"
}
trap cleanup EXIT
for i in $(seq 1 20); do
    if test -S "$ORM_REDIS_SOCKET"; then
        ./zig-out/bin/redis-example
        exit 0
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
done
tail "$tmp/log" >&2
exit 1
