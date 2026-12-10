#!/usr/bin/env bash
# Runs ONCE, on the first start of an empty pgdata volume (the official image's docker-entrypoint-initdb.d).
# Creates the Open WebUI role + database + pgvector extension (the app runs with PGVECTOR_CREATE_EXTENSION=false,
# so it never needs superuser). Password read with psql \getenv, never on argv.
set -euo pipefail
: "${OPENWEBUI_DB_PASSWORD:?OPENWEBUI_DB_PASSWORD missing}"
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname postgres <<'SQL'
\getenv pw OPENWEBUI_DB_PASSWORD
CREATE ROLE openwebui LOGIN PASSWORD :'pw';
CREATE DATABASE openwebui OWNER openwebui ENCODING 'UTF8' TEMPLATE template0;
\connect openwebui
CREATE EXTENSION IF NOT EXISTS vector;
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT ALL ON SCHEMA public TO openwebui;
SQL
