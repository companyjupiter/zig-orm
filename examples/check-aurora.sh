#!/bin/sh
# Run against an isolated AWS Emulator container. Never select a remote API.
set -eu
probe=${1:-./zig-out/bin/aurora}
tmp=$(mktemp -d)
name=orm-aurora-$$
docker run --rm -d --name "$name" -p 127.0.0.1:19297-19312:19297-19312 \
    -e EMULATOR_LISTENER_PORT_RANGE=19298-19312 aws-emulator --telemetry off -p 19297
trap 'docker stop "$name" >/dev/null; rm -rf "$tmp"' EXIT
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE
export AWS_DEFAULT_REGION=us-east-1 AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE="$tmp/19297/emulator_credentials" AWS_CA_BUNDLE="$tmp/19297/ca.pem"
rds() { aws --endpoint-url https://127.0.0.1:19297 rds "$@"; }
for attempt in 1 2 3 4 5; do
    sleep 1
    docker cp "$name:/home/emulator/.aws/emulator/19297" "$tmp/" && rds describe-db-clusters >/dev/null && break
done
test -s "$AWS_SHARED_CREDENTIALS_FILE"
for engine in postgresql mysql; do
    id=orm-$engine
    rds create-db-cluster --engine aurora-$engine --db-cluster-identifier "$id" --master-username ormadmin \
        --master-user-password OrmLocalPass432 --database-name ormdb >/dev/null
    for role in writer reader; do
        rds create-db-instance --engine aurora-$engine --db-cluster-identifier "$id" --db-instance-identifier "$id-$role" --db-instance-class db.r6g.large >/dev/null
    done
    rds wait db-cluster-available --db-cluster-identifier "$id"
    ports=$(rds describe-db-clusters --db-cluster-identifier "$id" --query 'DBClusters[0].[Port,ReaderEndpoint]' --output text)
    set -- $ports
    "$probe" "$engine" "$1"
    "$probe" "$engine" "${2##*:}"
    echo "$engine writer + reader passed"
    rds wait db-instance-available --db-instance-identifier "$id-reader"
    rds failover-db-cluster --db-cluster-identifier "$id" --target-db-instance-identifier "$id-reader" >/dev/null
    rds wait db-cluster-available --db-cluster-identifier "$id"
    writer=$(rds describe-db-clusters --db-cluster-identifier "$id" --query 'DBClusters[0].DBClusterMembers[?IsClusterWriter].DBInstanceIdentifier' --output text)
    test "$writer" = "$id-reader"
    "$probe" "$engine" "$1"
    "$probe" "$engine" "${2##*:}"
    echo "$engine promotion + reconnect passed"
done
