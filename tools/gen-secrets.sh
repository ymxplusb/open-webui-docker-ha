#!/usr/bin/env bash
# tools/gen-secrets.sh OUT  - write a new owui.secrets with fresh random values for everything that can be generated
#. OAUTH_CLIENT_SECRET is left empty: it comes from Keycloak. Never prints a value. Refuses to overwrite.
set -euo pipefail
out=${1:?output file, e.g. owui.secrets}
[ -e "$out" ] && { echo "$out exists - not overwriting" >&2; exit 1; }
umask 077
rnd() { tr -dc 'A-Za-z0-9' < /dev/urandom | head -c "$1"; }
hex() { tr -dc '0-9a-f' < /dev/urandom | head -c "$1"; }
{
  echo "# generated $(date -u +%FT%TZ) by tools/gen-secrets.sh - store in your vault, then distribute per role"
  echo "OPENWEBUI_DB_PASSWORD=$(rnd 40)"
  echo "REDIS_PASSWORD=$(rnd 40)"
  echo "S3_ACCESS_KEY_ID=GK$(hex 24)"
  echo "S3_SECRET_ACCESS_KEY=$(hex 64)"
  echo "POSTGRES_PASSWORD=$(rnd 40)"
  echo "GARAGE_RPC_SECRET=$(hex 64)"
  echo "GARAGE_ADMIN_TOKEN=$(rnd 48)"
  echo "WEBUI_SECRET_KEY=$(rnd 64)"
  echo "WEBUI_ADMIN_PASSWORD=$(rnd 32)"
  echo "OAUTH_CLIENT_SECRET="
  echo "VRRP_PASS=$(rnd 8)"
} > "$out"
echo "wrote $out (0600); paste OAUTH_CLIENT_SECRET from Keycloak" >&2
