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
if [ -n "${ORM_IAM_PROBE:-}" ]; then
    account=$(aws --endpoint-url https://127.0.0.1:19297 sts get-caller-identity --query Account --output text)
    trust='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":"arn:aws:iam::'"$account"':root"},"Action":"sts:AssumeRole"}]}'
    ORM_ROLE_ARN=$(aws --endpoint-url https://127.0.0.1:19297 iam create-role --role-name orm-test --assume-role-policy-document "$trust" --query Role.Arn --output text)
    export ORM_ROLE_ARN
    openssl req -new -x509 -newkey rsa:2048 -passout pass:fixture -days 1 -subj /CN=iamuser \
        -keyout "$tmp/client.key" -out "$tmp/client.pem" 2>/dev/null
    export ORM_CLIENT_CERT="$tmp/client.pem" ORM_CLIENT_KEY="$tmp/client.key"
fi
iam_probe() {
    [ -n "${ORM_IAM_PROBE:-}" ] || return 0
    access=$(aws configure get aws_access_key_id)
    secret=$(aws configure get aws_secret_access_key)
    AWS_ACCESS_KEY_ID="$access" AWS_SECRET_ACCESS_KEY="$secret" \
        AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null PATH=/nonexistent \
        "$ORM_IAM_PROBE" "$engine" "$@"
}
expiry_jobs=""
for engine in postgresql mysql; do
    id=orm-$engine
    rds create-db-cluster --engine aurora-$engine --db-cluster-identifier "$id" --master-username ormadmin \
        --master-user-password OrmLocalPass432 --database-name ormdb --enable-iam-database-authentication >/dev/null
    for role in writer reader; do
        rds create-db-instance --engine aurora-$engine --db-cluster-identifier "$id" --db-instance-identifier "$id-$role" --db-instance-class db.r6g.large >/dev/null
    done
    rds wait db-cluster-available --db-cluster-identifier "$id"
    ports=$(rds describe-db-clusters --db-cluster-identifier "$id" --query 'DBClusters[0].[Port,ReaderEndpoint]' --output text)
    set -- $ports
    if [ -n "${ORM_IAM_PROBE:-}" ]; then
        if [ "$engine" = postgresql ]; then
            docker run --rm --network "container:$name" -e PGPASSWORD=OrmLocalPass432 postgres:17.5-alpine \
                psql -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$1" -U ormadmin ormdb \
                -c 'CREATE USER iamuser WITH LOGIN' -c 'GRANT rds_iam TO iamuser'
        else
            docker run --rm --network "container:$name" -e MYSQL_PWD=OrmLocalPass432 mysql:8.4.5 \
                mysql -h127.0.0.1 -P"$1" -uormadmin ormdb \
                -e "CREATE USER 'iamuser'@'%' IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS'"
        fi
    fi
    iam_probe "$1"
    iam_probe "${2##*:}"
    "$probe" "$engine" "$1"
    "$probe" "$engine" "${2##*:}"
    echo "$engine writer + reader passed"
    rds wait db-instance-available --db-instance-identifier "$id-reader"
    rds failover-db-cluster --db-cluster-identifier "$id" --target-db-instance-identifier "$id-reader" >/dev/null
    rds wait db-cluster-available --db-cluster-identifier "$id"
    writer=$(rds describe-db-clusters --db-cluster-identifier "$id" --query 'DBClusters[0].DBClusterMembers[?IsClusterWriter].DBInstanceIdentifier' --output text)
    test "$writer" = "$id-reader"
    iam_probe "$1"
    iam_probe "${2##*:}"
    "$probe" "$engine" "$1"
    "$probe" "$engine" "${2##*:}"
    echo "$engine promotion + reconnect passed"
    if [ "${ORM_IAM_EXPIRY:-0}" = 1 ]; then
        test -n "${ORM_IAM_PROBE:-}"
        for mode in session role; do
            iam_probe "$1" expiry "$mode" &
            expiry_jobs="$expiry_jobs $!"
        done
    fi
done
failed=0
for pid in $expiry_jobs; do wait "$pid" || failed=1; done
exit "$failed"
