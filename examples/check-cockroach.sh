#!/bin/sh
set -eu
tmp=$(mktemp -d)
export COCKROACH_SKIP_ENABLING_DIAGNOSTIC_REPORTING=true
"${COCKROACH:-cockroach}" start-single-node --insecure --store=type=mem,size=1GiB \
    --listen-addr=127.0.0.1:0 --http-addr=127.0.0.1:0 --listening-url-file="$tmp/url" \
    --log-dir="$tmp/logs" > "$tmp/server.log" 2>&1 &
pid=$!
cleanup() {
    kill "$pid" 2>/dev/null || true
    wait "$pid" || true
    rm -rf "$tmp"
}
trap cleanup EXIT
for i in $(seq 1 45); do
    if test -s "$tmp/url"; then
        ORM_CRDB_PORT=$(sed -nE 's|^.*@127\.0\.0\.1:([0-9]+)/.*$|\1|p' "$tmp/url")
        test -n "$ORM_CRDB_PORT"
        export ORM_CRDB_PORT
        ./zig-out/bin/cockroach-example
        exit 0
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
done
tail -20 "$tmp/server.log" >&2
exit 1
