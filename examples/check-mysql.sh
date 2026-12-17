#!/bin/sh
set -eu
case "${1:-}" in
  mysql) image=mysql:8.4.5 ;;
  mariadb) image=mariadb:11.4.5 ;;
  *) echo "Usage: $0 mysql|mariadb" >&2; exit 2 ;;
esac
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"./zig-out/bin/$1-plans" > "$tmp/input"
printf "O'Brien\tNULL\nupdated\tNULL\nupdated\t42\n0\n" > "$tmp/expected"
container=$(docker run --rm --network none -d -e MYSQL_ROOT_PASSWORD=fixture -e MYSQL_DATABASE=fixture "$image")
trap 'rm -rf "$tmp"; docker rm -f "$container" >/dev/null' EXIT
client() {
    docker exec -i -e MYSQL_PWD=fixture "$container" "$1" -h127.0.0.1 -uroot -BN fixture
}
for i in $(seq 1 90); do
    if echo 'SELECT 1' | client "$1" >/dev/null 2>&1; then
        client "$1" < "$tmp/input" > "$tmp/actual"
        diff -u "$tmp/expected" "$tmp/actual"
        echo "$image prepared CRUD and duplicate update passed"
        exit 0
    fi
    sleep 1
done
echo "$image startup timeout" >&2
exit 1
