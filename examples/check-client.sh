#!/bin/sh
set -eu
case "${1:-}" in
    mysql) image=mysql:8.4.5 ;;
    mariadb) image=mariadb:11.4.5 ;;
    *) echo "Usage: $0 mysql|mariadb" >&2; exit 2 ;;
esac
ORM_PASSWORD=$(openssl rand -hex 24)
export ORM_PASSWORD
container=$(docker run --rm -d -p 127.0.0.1::3306 -e MYSQL_RANDOM_ROOT_PASSWORD=yes -e MYSQL_DATABASE=fixture -e MYSQL_USER=fixture -e MYSQL_PASSWORD="$ORM_PASSWORD" "$image")
trap 'docker rm -f "$container" >/dev/null' EXIT
for i in $(seq 1 90); do
    if docker exec -e MYSQL_PWD="$ORM_PASSWORD" "$container" "$1" -h127.0.0.1 -ufixture fixture -e 'SELECT 1' >/dev/null 2>&1; then
        ORM_PORT=$(docker inspect -f '{{(index (index .NetworkSettings.Ports "3306/tcp") 0).HostPort}}' "$container")
        export ORM_PORT
        ORM_ENGINE="$1" ./zig-out/bin/mysql-client
        if [ "${CHECK_MIGRATIONS:-0}" = 1 ]; then
            ORM_USER=fixture python3 -B tools/test_migrate.py "$1"
        fi
        exit 0
    fi
    sleep 1
done
echo "$image startup timeout" >&2
exit 1
