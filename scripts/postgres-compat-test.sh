#!/usr/bin/env bash
# PostgreSQL version compatibility regression test (synthetic data only).
#
# Creates a populated PostgreSQL source database, backs it up with the backup-container
# image running as an arbitrary non-root UID (as OpenShift does), runs the stock `-v all`
# verification, then restores the backup into the image's local server and compares rows,
# ownership and sequence state against the source.
#
# Background: PostgreSQL 18.7 records an internal `pg_attver` column option. Dumps made
# by an 18.7 server cannot be restored by older servers ("unrecognized parameter
# \"pg_attver\""), and the dump tooling and verification server must both be 18.7+.
# An empty database does not exercise this, so the source is populated.
#
# Usage:
#   bash scripts/postgres-compat-test.sh
#
# Environment overrides:
#   BACKUP_IMAGE   default: backup-container-compat:local (built from ./docker)
#   SOURCE_IMAGE   default: docker.io/library/postgres:18 (e.g. postgres:16 for an older source)
#   BUILD_IMAGE    default: 1 (set to 0 to use an existing BACKUP_IMAGE)
#   RUN_UID        default: 1000670000 (arbitrary UID, GID 0)
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BACKUP_IMAGE="${BACKUP_IMAGE:-backup-container-compat:local}"
SOURCE_IMAGE="${SOURCE_IMAGE:-docker.io/library/postgres:18}"
BUILD_IMAGE="${BUILD_IMAGE:-1}"
RUN_UID="${RUN_UID:-1000670000}"
SUFFIX="$$"
NETWORK="pgcompat-${SUFFIX}"
SOURCE="pgcompat-src-${SUFFIX}"
BACKUP_VOLUME="pgcompat-backups-${SUFFIX}"
DB_NAME="appdb"
PASSWORD="secret"
# The verification server reserves the "postgres" role, so back up as a different superuser.
BACKUP_USER="backupadmin"

cleanup() {
  docker rm -f "${SOURCE}" >/dev/null 2>&1 || true
  docker volume rm "${BACKUP_VOLUME}" >/dev/null 2>&1 || true
  docker network rm "${NETWORK}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

if [[ "${BUILD_IMAGE}" == "1" ]]; then
  echo "Building ${BACKUP_IMAGE}..."
  docker build --platform=linux/amd64 -q -t "${BACKUP_IMAGE}" "${ROOT_DIR}/docker" >/dev/null
fi

docker network create "${NETWORK}" >/dev/null
docker volume create "${BACKUP_VOLUME}" >/dev/null
docker run --rm -v "${BACKUP_VOLUME}:/backups" --entrypoint chmod "${SOURCE_IMAGE}" 777 /backups
docker run -d --name "${SOURCE}" --network "${NETWORK}" -e POSTGRES_PASSWORD="${PASSWORD}" "${SOURCE_IMAGE}" >/dev/null

for _ in $(seq 1 30); do
  docker exec "${SOURCE}" pg_isready -U postgres -h 127.0.0.1 >/dev/null 2>&1 && break
  sleep 2
done
docker exec "${SOURCE}" pg_isready -U postgres -h 127.0.0.1 >/dev/null

echo "Source: $(docker exec "${SOURCE}" postgres --version)"

# Synthetic data: a non-superuser owner, populated tables, per-column options, an advanced
# serial sequence and an identity column.
docker exec -i "${SOURCE}" psql -q -U postgres -v ON_ERROR_STOP=1 <<EOF
CREATE ROLE ${BACKUP_USER} SUPERUSER LOGIN PASSWORD '${PASSWORD}';
CREATE ROLE app_owner LOGIN;
CREATE DATABASE ${DB_NAME} OWNER app_owner;
\c ${DB_NAME} app_owner
CREATE TABLE items (id serial PRIMARY KEY, name text, qty int, note text);
INSERT INTO items (name, qty, note) SELECT 'item' || g, g * 3, repeat('x', g % 7) FROM generate_series(1, 500) g;
ALTER TABLE items ALTER COLUMN name SET STATISTICS 500;
ALTER TABLE items ALTER COLUMN qty SET (n_distinct = 100);
SELECT setval('items_id_seq', 1000);
CREATE TABLE events (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, payload jsonb);
INSERT INTO events (payload) SELECT jsonb_build_object('n', g) FROM generate_series(1, 50) g;
EOF

# Rows, object ownership (the restore always recreates the database itself as the admin user, so
# the database owner is intentionally not compared)  and sequence state in a form that can be diffed.
FINGERPRINT_SQL="
SELECT 'items', md5(string_agg(i::text, ',' ORDER BY id)), count(*) FROM items i;
SELECT 'events', md5(string_agg(e::text, ',' ORDER BY id)), count(*) FROM events e;
SELECT 'owner', c.relname, pg_get_userbyid(c.relowner) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public' ORDER BY c.relname;
SELECT 'sequence', sequencename, last_value, pg_get_userbyid(c.relowner) FROM pg_sequences s
  JOIN pg_class c ON c.relname = s.sequencename JOIN pg_namespace n ON n.oid = c.relnamespace AND n.nspname = s.schemaname
  ORDER BY sequencename;
"

# Runs inside the backup container as an arbitrary UID: backup, stock verification,
# then a persistent local restore to fingerprint.
read -r -d '' INNER <<EOF || true
set -u
echo "Tools: \$(pg_dump --version) / \$(postgres --version)"
printf '%s\n' "postgres=${SOURCE}:5432/${DB_NAME}" "1 1 * * * default ./backup.sh -s" > /tmp/backup.conf
export LOCALHOST_USER=${BACKUP_USER} LOCALHOST_PASSWORD=${PASSWORD} BACKUP_CONF=/tmp/backup.conf DATABASE_USER=${BACKUP_USER} DATABASE_PASSWORD=${PASSWORD} ROOT_BACKUP_DIR=/backups/

echo "== Backup =="
./backup.sh -1 || { echo "FAIL: backup"; exit 1; }

echo "== Stock verification (-v all) =="
./backup.sh -s -v all 2>&1 | tee /tmp/verify.log
if grep -qi "error\|verification failed" /tmp/verify.log || ! grep -q "Successfully verified backup" /tmp/verify.log; then
  echo "FAIL: verification reported errors or did not complete"; exit 1
fi

echo "== Local restore for comparison =="
POSTGRESQL_DATABASE=${DB_NAME} POSTGRESQL_USER=${BACKUP_USER} POSTGRESQL_PASSWORD=${PASSWORD} POSTGRESQL_ADMIN_PASSWORD=${PASSWORD} run-postgresql >/tmp/server.log 2>&1 &
for i in \$(seq 1 60); do PGPASSWORD=${PASSWORD} pg_isready -h 127.0.0.1 -q && break; sleep 2; done
file=\$(find /backups -name '*.sql.gz' | sort | tail -n 1)
SCHEDULED_RUN=1 ./backup.sh -r "postgres=localhost:5432/${DB_NAME}" -a ${PASSWORD} -f "\$file" >/tmp/restore.log 2>&1 \
  || { cat /tmp/restore.log; echo "FAIL: restore"; exit 1; }
if grep -qi "error" /tmp/restore.log; then cat /tmp/restore.log; echo "FAIL: restore log contains errors"; exit 1; fi
PGPASSWORD=${PASSWORD} psql -h 127.0.0.1 -U postgres -d ${DB_NAME} -X -q -A -t -c "\$FINGERPRINT_SQL" > /tmp/restored.txt
PGPASSWORD=${PASSWORD} psql -h ${SOURCE} -U ${BACKUP_USER} -d ${DB_NAME} -X -q -A -t -c "\$FINGERPRINT_SQL" > /tmp/source.txt
diff -u /tmp/source.txt /tmp/restored.txt || { echo "FAIL: restored data differs from source"; exit 1; }
cat /tmp/source.txt
echo "PASS"
EOF

docker run --rm --platform=linux/amd64 --network "${NETWORK}" --user "${RUN_UID}:0" \
  -v "${BACKUP_VOLUME}:/backups" \
  -e FINGERPRINT_SQL="${FINGERPRINT_SQL}" \
  --entrypoint bash "${BACKUP_IMAGE}" -c "${INNER}" 2>&1 | tee /tmp/pgcompat-${SUFFIX}.log
status=${PIPESTATUS[0]}
rm -f "/tmp/pgcompat-${SUFFIX}.log"

if (( status == 0 )); then
  echo "PostgreSQL compatibility test passed (source: ${SOURCE_IMAGE})."
else
  echo "PostgreSQL compatibility test FAILED (source: ${SOURCE_IMAGE})." >&2
fi
exit "${status}"
