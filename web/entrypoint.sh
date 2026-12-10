#!/usr/bin/env bash
# open-webui container entrypoint. Input: the container environment = owui.env + owui.secrets + OWUI_NODE.
# Output: Open WebUI's own settings, then the image's normal start (cd /app/backend; bash start.sh).
#   OWUI_ENV_<NAME>=value  ->  <NAME>=value          any Open WebUI setting, no installer change needed
#   computed here          ->  DATABASE_URL, REDIS_URL, S3 storage, FORWARDED_ALLOW_IPS, ENABLE_DB_MIGRATIONS, CA bundle
set -euo pipefail
die() { echo "owui-entrypoint: ERROR: $*" >&2; exit 1; }

for v in OWUI_NODE DB_IP LB_A_IP LB_B_IP WEBUI_URL OPENWEBUI_DB_PASSWORD REDIS_PASSWORD WEBUI_SECRET_KEY \
         S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY; do
  [ -n "${!v:-}" ] || die "$v is empty or missing (owui.env / owui.secrets)"
done
case "$OWUI_NODE" in a|b) ;; *) die "OWUI_NODE must be a or b";; esac

# names this script owns: an OWUI_ENV_ copy would be ambiguous, so refuse instead of guessing which one wins
RESERVED=" HOST PORT UVICORN_WORKERS FORWARDED_ALLOW_IPS DATABASE_URL PGVECTOR_DB_URL VECTOR_DB PGVECTOR_CREATE_EXTENSION
 REDIS_URL WEBSOCKET_REDIS_URL ENABLE_WEBSOCKET_SUPPORT WEBSOCKET_MANAGER STORAGE_PROVIDER S3_ENDPOINT_URL S3_REGION_NAME
 S3_BUCKET_NAME S3_ADDRESSING_STYLE S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY ENABLE_DB_MIGRATIONS SSL_CERT_FILE
 WEBUI_SECRET_KEY WEBUI_ADMIN_PASSWORD OAUTH_CLIENT_SECRET WEBUI_URL "
n=0
for var in $(compgen -e | grep '^OWUI_ENV_' || true); do
  name=${var#OWUI_ENV_}
  case "$RESERVED" in *[[:space:]]"$name"[[:space:]]*) die "$var is set by the entrypoint - remove it from owui.env";; esac
  export "$name=${!var}"; unset "$var"; n=$((n+1))
done

enc() { python3 -c 'import os,sys,urllib.parse as u; print(u.quote(os.environ[sys.argv[1]], safe=""))' "$1"; }
PG=$(enc OPENWEBUI_DB_PASSWORD); RD=$(enc REDIS_PASSWORD)
unset OPENWEBUI_DB_PASSWORD REDIS_PASSWORD   # the app only needs the URLs below

export HOST=0.0.0.0 PORT=8080 UVICORN_WORKERS=1
export FORWARDED_ALLOW_IPS="127.0.0.1,$LB_A_IP,$LB_B_IP"
export DATABASE_URL="postgresql://openwebui:$PG@$DB_IP:5432/openwebui"
export PGVECTOR_DB_URL="$DATABASE_URL" VECTOR_DB=pgvector PGVECTOR_CREATE_EXTENSION=false
export REDIS_URL="redis://:$RD@$DB_IP:6379/0"
export WEBSOCKET_REDIS_URL="$REDIS_URL" ENABLE_WEBSOCKET_SUPPORT=true WEBSOCKET_MANAGER=redis
export STORAGE_PROVIDER=s3 S3_ENDPOINT_URL="http://$DB_IP:3900" S3_REGION_NAME=garage \
       S3_BUCKET_NAME="${S3_BUCKET:-owui-uploads}" S3_ADDRESSING_STYLE=path
ENABLE_DB_MIGRATIONS=false; [ "$OWUI_NODE" = a ] && ENABLE_DB_MIGRATIONS=true
export ENABLE_DB_MIGRATIONS

# public roots + your CA, for Keycloak and any internal HTTPS service Open WebUI calls
if [ -s /owui/ca.crt ]; then
  grep -q 'BEGIN CERTIFICATE' /owui/ca.crt || die "files/ca.crt is not a PEM certificate"
  cat /etc/ssl/certs/ca-certificates.crt /owui/ca.crt > /tmp/owui-ca-bundle.crt
  export SSL_CERT_FILE=/tmp/owui-ca-bundle.crt
fi

echo "owui-entrypoint: node $OWUI_NODE, $n OWUI_ENV_ settings, migrations=$ENABLE_DB_MIGRATIONS, storage=s3 ($S3_BUCKET_NAME @ $DB_IP:3900), ca=$([ -s /owui/ca.crt ] && echo custom || echo public)" >&2
cd /app/backend
exec bash start.sh
