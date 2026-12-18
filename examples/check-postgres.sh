#!/bin/sh
set -eu
password=$(openssl rand -hex 24)
container=$(docker run --rm -d -p 127.0.0.1::5432 -e POSTGRES_PASSWORD="$password" postgres:17.5-alpine)
trap 'docker rm -f "$container" >/dev/null' EXIT
export PGPASSWORD="$password"
for i in $(seq 1 45); do
    if docker exec "$container" pg_isready -h 127.0.0.1 -U postgres >/dev/null; then
        PGPORT=$(docker inspect -f '{{(index (index .NetworkSettings.Ports "5432/tcp") 0).HostPort}}' "$container")
        test -n "$PGPORT"
        export PGPORT
        ./zig-out/bin/pg-example
        if [ "${CHECK_MIGRATIONS:-0}" = 1 ]; then
            PGHOST=127.0.0.1 PGUSER=postgres python3 -B tools/test_migrate.py postgres
        fi
        exit 0
    fi
    sleep 1
done
echo "PostgreSQL startup timeout" >&2
exit 1
