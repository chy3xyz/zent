#!/usr/bin/env bash
# Streaming standby for the compose `postgres` primary (issue #7 E2E).
# First boot: pg_basebackup -R into $PGDATA; later boots reuse the data dir.
set -euo pipefail

PRIMARY_HOST="${PRIMARY_HOST:-postgres}"
REPLICATOR_PASSWORD="${REPLICATOR_PASSWORD:-replicator}"

# Image entrypoint expects these; keep a writable data directory.
: "${PGDATA:=/var/lib/postgresql/data}"
mkdir -p "$PGDATA"

echo "waiting for primary ${PRIMARY_HOST}…"
until pg_isready -h "$PRIMARY_HOST" -U postgres >/dev/null 2>&1; do
  sleep 1
done

if [ ! -s "${PGDATA}/PG_VERSION" ]; then
  echo "basebackup from ${PRIMARY_HOST} as replicator…"
  # Clear anything the image may have staged before we take ownership.
  rm -rf "${PGDATA:?}"/*
  PGPASSWORD="$REPLICATOR_PASSWORD" pg_basebackup \
    -h "$PRIMARY_HOST" \
    -U replicator \
    -D "$PGDATA" \
    -Fp -Xs -P -R
  # Match the primary's listen defaults; hot_standby is on by default in PG 17.
  chown -R postgres:postgres "$PGDATA" 2>/dev/null || true
fi

exec docker-entrypoint.sh postgres
