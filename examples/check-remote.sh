#!/bin/sh
# Disposable TLS server with no host credentials or public listener.
set -eu
engine=$1
binary=$2
case "$engine" in
 postgres) image=postgres:17.5-alpine; port=5432; user=postgres ;;
 mysql) image=mysql:8.4.5; port=3306; user=mysql ;;
 mariadb) image=mariadb:11.4.5; port=3306; user=mysql ;;
 *) exit 2 ;;
esac
tmp=$(mktemp -d)
db=
cleanup(){
    if test -n "$db"; then docker rm -f "$db" >/dev/null; fi
    rm -rf "$tmp"
}
trap cleanup EXIT
tmp=$(cd "$tmp" && pwd -P)
(
 cd "$tmp"
 openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=fixture-root -keyout root.key -out root.pem 2>/dev/null
 openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=wrong-root -keyout wrong.key -out wrong.pem 2>/dev/null
 openssl req -new -newkey rsa:2048 -nodes -subj /CN=localhost -keyout server.key -out server.csr 2>/dev/null
 printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' >extensions
 openssl x509 -req -in server.csr -CA root.pem -CAkey root.key -CAcreateserial -days 1 -extfile extensions -out server.pem
 openssl ecparam -name prime256v1 -genkey -noout -out client.key
 openssl ec -in client.key -outform DER -out client.der
 openssl req -new -key client.key -subj /CN=fixture -out client.csr
 printf 'extendedKeyUsage=clientAuth\nbasicConstraints=CA:FALSE\n' >client-ext
 openssl x509 -req -in client.csr -CA root.pem -CAkey root.key -CAcreateserial -days 1 -extfile client-ext -outform DER -out cert.der
 openssl x509 -inform DER -in cert.der -out ec.pem
 openssl pkcs8 -topk8 -nocrypt -in client.key -out ec8.pem
 openssl req -new -newkey rsa:2048 -nodes -subj /CN=fixture -keyout rsa.key -out rsa.csr 2>/dev/null
 openssl x509 -req -in rsa.csr -CA root.pem -CAkey root.key -CAcreateserial -days 1 -extfile client-ext -out rsa.pem
 openssl rsa -in rsa.key -traditional -out rsa1.pem
 openssl pkcs8 -topk8 -nocrypt -in rsa.key -out rsa8.pem
 openssl pkcs8 -topk8 -in rsa.key -v2 aes-256-cbc -v2prf hmacWithSHA256 -passout pass:fixture -out rsa-encrypted.pem
 openssl pkcs8 -topk8 -in client.key -v2 aes-128-cbc -v2prf hmacWithSHA256 -passout pass:fixture -out ec-encrypted.pem
 openssl rsa -traditional -in rsa.key -aes256 -passout pass:fixture -out rsa-old.pem
 openssl ec -in client.key -aes128 -passout pass:fixture -out ec-old.pem
 openssl pkcs8 -topk8 -in rsa.key -scrypt -passout pass:fixture -out rsa-scrypt.pem
 openssl pkcs8 -topk8 -in client.key -scrypt -v2 aes-128-cbc -passout pass:fixture -out ec-scrypt.pem
 cat rsa.pem root.pem >chain.pem
)
export ORM_CERT="$tmp/cert.der" ORM_KEY="$tmp/client.der"
root_password=$(openssl rand -hex 24)
export ORM_PASSWORD=$(openssl rand -hex 24)
export ORM_WRONG_CA="$tmp/wrong.pem" ORM_CA="$tmp/root.pem" ORM_ENGINE="$engine"
boot='chown "$1" /tmp/server.key && chmod 600 /tmp/server.key && shift && exec docker-entrypoint.sh "$@"'
if [ "$engine" = postgres ]; then
 set -- -e POSTGRES_USER=fixture -e POSTGRES_PASSWORD="$ORM_PASSWORD" -e POSTGRES_DB=fixture "$image" -c "$boot" init "$user" postgres -c ssl=on -c ssl_ca_file=/tmp/root.pem -c ssl_cert_file=/tmp/server.pem -c ssl_key_file=/tmp/server.key -c password_encryption=scram-sha-256
else
 set -- -e MYSQL_ROOT_PASSWORD="$root_password" -e MYSQL_DATABASE=fixture -e MYSQL_USER=fixture -e MYSQL_PASSWORD="$ORM_PASSWORD" "$image" -c "$boot" init "$user" --ssl-ca=/tmp/root.pem --ssl-cert=/tmp/server.pem --ssl-key=/tmp/server.key
fi
if [ "${ORM_TLS12:-}" = 1 ]; then
 if [ "$engine" = postgres ]; then set -- "$@" -c ssl_max_protocol_version=TLSv1.2
 else set -- "$@" --tls-version=TLSv1.2
 fi
fi
db=$(docker create -p 127.0.0.1::"$port" --entrypoint sh "$@")
for file in root.pem server.pem server.key; do docker cp "$tmp/$file" "$db:/tmp/$file"; done
docker start "$db" >/dev/null
for i in $(seq 1 90); do
 if [ "$engine" = postgres ]; then
    if docker exec "$db" pg_isready -h127.0.0.1 -U fixture >/dev/null 2>&1; then break; fi
 else
    if docker exec -e MYSQL_PWD="$ORM_PASSWORD" "$db" "$engine" -h127.0.0.1 -ufixture fixture -e 'SELECT 1' >/dev/null 2>&1; then break; fi
 fi
 if [ "$(docker inspect -f '{{.State.Running}}' "$db")" != true ]; then exit 1; fi
 sleep 1
done
sql="CREATE TABLE native_items(id BIGINT PRIMARY KEY,name VARCHAR(128)); INSERT INTO native_items VALUES(42,'hello'); $(ORM_DDL=1 "$binary");"
if [ "$engine" = postgres ]; then
 docker exec "$db" psql -U fixture -v ON_ERROR_STOP=1 -c "$sql"
else
 docker exec -e MYSQL_PWD="$ORM_PASSWORD" "$db" "$engine" -ufixture fixture -e "$sql"
fi
ORM_PORT=$(docker inspect -f "{{(index (index .NetworkSettings.Ports \"$port/tcp\") 0).HostPort}}" "$db")
export ORM_PORT
if [ "$engine" != postgres ]; then
 # Accounts whose query limit runs out during a transaction or a reset.
 for name in limited_rollback limited_commit limited_reset; do
  docker exec -e MYSQL_PWD="$root_password" "$db" "$engine" -uroot -e "CREATE USER '$name'@'%' IDENTIFIED BY '$ORM_PASSWORD' WITH MAX_QUERIES_PER_HOUR 21; GRANT ALL ON fixture.* TO '$name'@'%'"
 done
fi
"$binary"
if [ "${ORM_BENCH_ONLY:-0}" = 1 ]; then exit 0; fi
if [ "$engine" = postgres ]; then
 docker exec -u postgres "$db" sh -ec 'cd "$PGDATA"; { echo "hostssl fixture fixture all cert"; cat pg_hba.conf; } >client.conf; mv client.conf pg_hba.conf; pg_ctl reload'
 sleep 1
else
 docker exec -e MYSQL_PWD="$root_password" "$db" "$engine" -uroot -e "ALTER USER 'fixture'@'%' REQUIRE X509"
fi
ORM_MTLS=1 "$binary"
for pair in ec.pem:client.key ec.pem:ec8.pem rsa.pem:rsa1.pem chain.pem:rsa8.pem chain.pem:rsa-encrypted.pem ec.pem:ec-encrypted.pem chain.pem:rsa-old.pem ec.pem:ec-old.pem chain.pem:rsa-scrypt.pem ec.pem:ec-scrypt.pem; do
 ORM_CERT="$tmp/${pair%:*}" ORM_KEY="$tmp/${pair#*:}" ORM_MTLS=1 "$binary"
done
python3 examples/iam_fixture.py "$binary" "$tmp/server.pem" "$tmp/server.key"
echo "$engine remote passed"
