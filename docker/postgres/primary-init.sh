#!/usr/bin/env bash
# Runs once on first primary init (docker-entrypoint-initdb.d).
# Creates a replication role and opens pg_hba for streaming replicas.
set -euo pipefail

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<'EOSQL'
DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'replicator') THEN
    CREATE ROLE replicator WITH REPLICATION LOGIN PASSWORD 'replicator';
  END IF;
END
$$;
EOSQL

# Docker network peers (compose service DNS). scram matches PG 14+ default.
echo "host replication replicator all scram-sha-256" >> "${PGDATA}/pg_hba.conf"
