#!/bin/sh
set -eu
binary=${1:-./zig-out/bin/native}
db=$(docker run -d --rm --network none -e POSTGRES_PASSWORD="$(openssl rand -hex 24)" postgres:17.5-alpine)
trap 'docker rm -f "$db" >/dev/null' EXIT
for i in $(seq 1 60); do
    if docker exec "$db" pg_isready -h127.0.0.1 -U postgres >/dev/null; then
        docker exec -i "$db" psql -U postgres -v ON_ERROR_STOP=1 <<'SQL'
CREATE TABLE native_items(id bigint PRIMARY KEY, name text, available boolean, score double precision);
INSERT INTO native_items VALUES (42,'Zig''s 데이터',true,NULL);
SQL
        docker cp "$binary" "$db:/tmp/native"
        docker exec -u postgres "$db" /tmp/native
        exit 0
    fi
    sleep 1
done
exit 1
