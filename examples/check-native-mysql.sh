#!/bin/sh
set -eu
engine=$1
binary=$2
case "$engine" in
    mysql) image=mysql:8.4.5 ;;
    mariadb) image=mariadb:11.4.5 ;;
    *) exit 2 ;;
esac
pw=$(openssl rand -hex 24)
db=$(docker run -d --rm --network none -e MYSQL_ROOT_PASSWORD="$pw" "$image")
trap 'docker rm -f "$db" >/dev/null' EXIT
client() {
    docker exec -i -e MYSQL_PWD="$pw" "$db" "$engine" -h127.0.0.1 -uroot -BN "$@"
}
for i in $(seq 1 90); do
    if socket=$(client -e 'SELECT @@socket' 2>/dev/null); then
        client <<'SQL'
CREATE DATABASE ormdb;
CREATE TABLE ormdb.native_items(id bigint PRIMARY KEY, name text, available boolean, score double) CHARACTER SET utf8mb4;
SET NAMES utf8mb4;
INSERT INTO ormdb.native_items VALUES (42,'Zig''s 데이터',true,NULL);
CREATE USER 'native_reader'@'localhost';
GRANT SELECT ON ormdb.native_items TO 'native_reader'@'localhost';
SQL
        docker cp "$binary" "$db:/tmp/native"
        docker exec -u mysql -e SOCKET="$socket" "$db" /tmp/native
        exit 0
    fi
    sleep 1
done
exit 1
