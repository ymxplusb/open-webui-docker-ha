#!/usr/bin/env bash
# owui-postgres entrypoint: write pg_hba from the environment, then hand over to the image's own entrypoint.
# Only web a and web b may log in over the network, and only as openwebui to the openwebui database. Local socket =
# peer (container-internal maintenance as the postgres user); 127.0.0.1 = password (healthcheck, settings tool).
set -euo pipefail
for v in WEB_A_IP WEB_B_IP; do
  [[ "${!v:-}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || { echo "owui-postgres: $v is not an IPv4 address" >&2; exit 1; }
done
install -d -m 0755 /etc/owui
cat > /etc/owui/pg_hba.conf <<EOF
# written at container start by postgres-entrypoint.sh - edit owui.env, not this file
local   all        all                       peer
host    all        all        127.0.0.1/32   scram-sha-256
host    openwebui  openwebui  ${WEB_A_IP}/32  scram-sha-256
host    openwebui  openwebui  ${WEB_B_IP}/32  scram-sha-256
EOF
chmod 0644 /etc/owui/pg_hba.conf
exec docker-entrypoint.sh "$@"
