#!/usr/bin/env bash
# tools/role-secrets.sh SECRETS ROLE  - print only the secret lines ROLE needs, so an LB host never holds
# the database password and the DB host never holds the OIDC secret. Output goes to stdout: redirect it to a 0600 file.
#   umask 077; tools/role-secrets.sh owui.secrets web > owui.secrets.web
set -euo pipefail
f=${1:?secrets file}; role=${2:?db|web|lb}
case "$role" in
  db)  keys="POSTGRES_PASSWORD OPENWEBUI_DB_PASSWORD REDIS_PASSWORD GARAGE_RPC_SECRET GARAGE_ADMIN_TOKEN S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY";;
  web) keys="OPENWEBUI_DB_PASSWORD REDIS_PASSWORD S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY WEBUI_SECRET_KEY WEBUI_ADMIN_PASSWORD OAUTH_CLIENT_SECRET";;
  lb)  keys="VRRP_PASS";;
  *) echo "role must be db, web or lb" >&2; exit 1;;
esac
for k in $keys; do
  line=$(grep -m1 "^$k=" "$f" | tr -d '\r' || true)
  [ -n "$line" ] || { echo "missing $k in $f" >&2; exit 1; }
  printf '%s\n' "$line"
done
