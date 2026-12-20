#!/bin/sh
set -eu
zig build
export PGPASSWORD=$(openssl rand -hex 24)
export POSTGRES_PASSWORD="$PGPASSWORD"
id=$(docker run --rm -d -p 127.0.0.1::5432 -e POSTGRES_PASSWORD postgres:17.5-alpine)
trap 'docker rm -f "$id" >/dev/null' EXIT
export PGPORT=$(docker inspect -f '{{(index (index .NetworkSettings.Ports "5432/tcp") 0).HostPort}}' "$id")
for i in $(seq 1 60);do
 if docker exec "$id" pg_isready -h 127.0.0.1 -U postgres >/dev/null;then
    ./zig-out/bin/read
    exit 0
 fi
 sleep 1
done
exit 1
