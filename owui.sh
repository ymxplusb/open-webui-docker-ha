#!/usr/bin/env bash
# owui.sh - Open WebUI HA on plain Docker hosts
#
#   Role  Hosts      Containers (all of it - the host needs only Docker Engine + compose >= 2.30, + buildx on LBs)
#   db    1          owui-postgres (Postgres 16 + pgvector), owui-redis (Redis 8), owui-garage (S3 uploads)
#   web   a, b       open-webui (+ owui-ops-relay when OPS_RELAY_TARGET is set)
#   lb    a, b       owui-haproxy (TLS, routing, health), owui-keepalived (VIP)
#
# Inputs, in this directory (identical on every host except the secrets):
#   owui.env       every non-secret value                      (copy owui.env.example)
#   owui.secrets   this host's secrets only, mode 0600         (tools/gen-secrets.sh + tools/role-secrets.sh)
#   files/         ca.crt (web), tls.crt + tls.key (lb), ops-relay.key + ops-relay.known_hosts + samples/ (web, optional)
#
# Usage (as root or a docker-group user, on the host for that role):
#   ./owui.sh check db|web|lb                validate inputs, change nothing
#   ./owui.sh up db                          start/refresh the database host (+ create the S3 bucket/key)
#   ./owui.sh up web a|b                     start/refresh a web (a first: it runs the schema migrations)
#   ./owui.sh up lb a|b                      start/refresh an LB (a = preferred VIP holder)
#   ./owui.sh down db|web|lb                 stop + remove the containers (named volumes = data are KEPT)
#   ./owui.sh ps|logs db|web|lb              docker compose ps / logs -f
#   ./owui.sh status                         what runs here, /ready, VIP, backend health
#   ./owui.sh settings-export FILE           on the SOURCE db host: copy all admin settings to FILE (+ FILE.manifest)
#   ./owui.sh settings-import FILE           on the TARGET db host, both webs stopped: load them here
#
# Order: up db -> up web a -> up web b -> up lb a -> up lb b -> (settings-import, webs restarted) -> verify.
# `up` is safe to re-run: it recreates that role's containers with the current files; data volumes are never touched.
# This script changes NOTHING on the host outside Docker: no packages, firewall, systemd, mounts or sysctl.
# Full walk-through: README.md
set -Eeuo pipefail
umask 077
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ENVF=$DIR/owui.env SECF=$DIR/owui.secrets
SETTINGS_TABLES="config model function tool \"group\" access_grant prompt skill"

log()  { printf '%s [owui] %s\n' "$(date -u +%H:%M:%SZ)" "$*" >&2; }
die()  { log "ERROR: $*"; exit 1; }
step() { log "---- $*"; }

# load_kv FILE KIND - KEY=value lines, parsed (never sourced): the value is everything after the first '=', literal.
# The same rule Docker applies to these files inside the containers (env_file format: raw).
load_kv() {
  local f=$1 kind=$2 line key val n=0
  [ -r "$f" ] || die "cannot read $f"
  if [ "$kind" = secrets ]; then
    [ "$(stat -c %u "$f")" = "$(id -u)" ] || die "$f must be owned by the user running owui.sh"
    case "$(stat -c %a "$f")" in 600|400) ;; *) die "$f must be mode 0600 (chmod 600 $f)";; esac
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$line" in ''|'#'*) continue;; esac
    [[ "$line" == *=* ]] || die "$f: not KEY=value: '${line:0:30}'"
    key=${line%%=*}; val=${line#*=}
    [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ ]] || die "$f: bad name '${key:0:40}'"
    printf -v "$key" '%s' "$val"; export "${key?}"; n=$((n+1))
  done < "$f"
  log "loaded $n values from ${f##*/}"
}
need() { local v; for v in "$@"; do [ -n "${!v:-}" ] || die "missing value $v (owui.env / owui.secrets)"; done; }
ipv4() { local v; for v in "$@"; do [[ "${!v}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "$v='${!v}' is not an IPv4 address"; done; }
# (no `cmd | grep -q` anywhere: under pipefail grep's early exit can SIGPIPE the producer and fail the test at random)
has_ip() { local a; a=$(ip -4 -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1); grep -qx "$1" <<< "$a"; }
running() { local n; n=$(docker ps --format '{{.Names}}'); grep -qx "$1" <<< "$n"; }
http_code() { curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$1" 2>/dev/null || true; }
dc() { local role=$1; shift; docker compose -f "$DIR/$role/compose.yaml" "$@"; }

inputs() { # ROLE
  local role=$1
  command -v docker >/dev/null || die "docker not installed"
  docker info >/dev/null 2>&1 || die "cannot talk to the Docker daemon (root or docker group?)"
  local cv; cv=$(docker compose version --short 2>/dev/null) || die "docker compose plugin missing"
  [ "$(printf '%s\n2.30.0\n' "${cv#v}" | sort -V | head -1)" = 2.30.0 ] || die "docker compose $cv < 2.30 (env_file format: raw)"
  load_kv "$DIR/images.lock" images
  load_kv "$ENVF" env
  load_kv "$SECF" secrets
  need DEPLOY_NAME PUBLIC_HOST WEBUI_URL DB_IP WEB_A_IP WEB_B_IP LB_A_IP LB_B_IP VIP
  ipv4 DB_IP WEB_A_IP WEB_B_IP LB_A_IP LB_B_IP VIP
  case "$role" in
    db)  need POSTGRES_PASSWORD OPENWEBUI_DB_PASSWORD REDIS_PASSWORD GARAGE_RPC_SECRET GARAGE_ADMIN_TOKEN \
              S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY
         [[ "$GARAGE_RPC_SECRET" =~ ^[0-9a-f]{64}$ ]] || die "GARAGE_RPC_SECRET must be 64 hex chars (tools/gen-secrets.sh)"
         [[ "$S3_ACCESS_KEY_ID" =~ ^GK[0-9a-f]{24}$ ]] || die "S3_ACCESS_KEY_ID must be GK + 24 hex chars (Garage key format)"
         [[ "$S3_SECRET_ACCESS_KEY" =~ ^[0-9a-f]{64}$ ]] || die "S3_SECRET_ACCESS_KEY must be 64 hex chars"
         [ -n "$(find "$DIR/db/initdb" -maxdepth 0 -perm -005)" ] || die "db/initdb must be world-readable (chmod 755) - postgres reads it as uid 999"
         ;;
    web) need OPENWEBUI_DB_PASSWORD REDIS_PASSWORD WEBUI_SECRET_KEY WEBUI_ADMIN_PASSWORD S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY
         [ -f "$DIR/files/ca.crt" ] || die "files/ca.crt missing - your internal CA (PEM), or an empty file if Keycloak has a public cert"
         if [ "${OWUI_ENV_ENABLE_LDAP:-false}" != false ]; then die "OWUI_ENV_ENABLE_LDAP must be false - this deployment signs in with Keycloak only"; fi
         if [ -n "${SAMPLES_PATH:-}" ]; then
           [[ "$SAMPLES_PATH" =~ ^/app/backend/data/[A-Za-z0-9_.-]+$ ]] && [ "$SAMPLES_PATH" != /app/backend/data/ops-socket ] \
             || die "SAMPLES_PATH must be one directory under /app/backend/data/ (not ops-socket)"
         fi
         if [ -n "${OPS_RELAY_TARGET:-}" ]; then
           [[ "$OPS_RELAY_TARGET" =~ ^[a-z_][a-z0-9_.-]*@[A-Za-z0-9.-]+$ ]] || die "OPS_RELAY_TARGET must be user@host"
           [[ "${OPS_RELAY_PORT:-22}" =~ ^[0-9]+$ ]] && [[ "${OPS_RELAY_TIMEOUT:-90}" =~ ^[0-9]+$ ]] || die "OPS_RELAY_PORT/OPS_RELAY_TIMEOUT must be numbers"
           local f
           for f in ops-relay.key ops-relay.known_hosts; do
             [ -s "$DIR/files/$f" ] || die "files/$f missing (OPS_RELAY_TARGET is set; README section 6)"
             [ "$(stat -c %u "$DIR/files/$f")" = 0 ] || die "files/$f must be owned by root (the relay reads it as root without capabilities)"
           done
           case "$(stat -c %a "$DIR/files/ops-relay.key")" in 600|400) ;; *) die "files/ops-relay.key must be mode 0600";; esac
           docker buildx version >/dev/null 2>&1 || die "docker buildx plugin missing (needed to build the ops-relay image)"
           export COMPOSE_PROFILES=ops-relay
           log "ops relay ON -> $OPS_RELAY_TARGET"
         fi
         ;;
    lb)  need VRRP_PASS VRRP_ROUTER_ID MAX_BODY_BYTES CSP_FRAME_ANCESTORS
         [[ "$VRRP_PASS" =~ ^[A-Za-z0-9]{8}$ ]] || die "VRRP_PASS must be exactly 8 letters/digits"
         if [ -n "${CANONICAL_HOST+x}" ] || [ -n "${INTERNAL_HOST+x}" ]; then
           need CANONICAL_HOST INTERNAL_HOST   # haproxy.cfg enables the redirect when CANONICAL_HOST is defined at all
         fi
         [ -r "$DIR/files/tls.crt" ] && [ -r "$DIR/files/tls.key" ] || die "files/tls.crt + files/tls.key (PEM, chain included) required"
         if command -v openssl >/dev/null; then
           grep -q 'does match' <<< "$(openssl x509 -in "$DIR/files/tls.crt" -noout -checkhost "$PUBLIC_HOST")" || die "tls.crt does not cover $PUBLIC_HOST"
           [ "$(openssl x509 -in "$DIR/files/tls.crt" -noout -pubkey | sha256sum)" = "$(openssl pkey -in "$DIR/files/tls.key" -pubout | sha256sum)" ] \
             || die "tls.key does not belong to tls.crt"
           log "tls.crt covers $PUBLIC_HOST, key matches, expires $(openssl x509 -in "$DIR/files/tls.crt" -noout -enddate | cut -d= -f2)"
         else log "openssl not on this host - cert/key match not checked (haproxy -c still checks they load)"; fi
         docker buildx version >/dev/null 2>&1 || die "docker buildx plugin missing (needed to build the keepalived image)"
         ;;
  esac
}

node_ip() { # ROLE NODE -> the IP this host must own
  case "$1:$2" in web:a) echo "$WEB_A_IP";; web:b) echo "$WEB_B_IP";; lb:a) echo "$LB_A_IP";; lb:b) echo "$LB_B_IP";; *) die "node must be a or b";; esac
}

# ---------------------------------------------------------------- db
garage() { docker exec -e RUST_LOG=warn owui-garage /garage "$@"; }
up_db() {
  inputs db
  has_ip "$DB_IP" || die "this host does not have DB_IP $DB_IP - wrong host?"
  step "pull images"
  dc db pull -q
  step "start postgres, redis, garage"
  dc db up -d --force-recreate --wait --wait-timeout 300
  [ -n "$(docker exec -u postgres owui-postgres psql -d openwebui -Atc "select extversion from pg_extension where extname='vector'")" ] || die "pgvector extension missing in database openwebui (first start died half-way? see docs, section 8)"
  log "postgres + redis healthy, pgvector present"

  step "garage: layout, key, bucket (idempotent)"
  local id bucket=${S3_BUCKET:-owui-uploads}
  if grep -q 'Current cluster layout version: 0' <<< "$(garage layout show 2>/dev/null)"; then
    id=$(garage node id -q | cut -d@ -f1)
    garage layout assign -z dc1 -c "${GARAGE_CAPACITY:-100G}" "${id:0:16}" >/dev/null
    garage layout apply --version 1 >/dev/null
    log "garage layout applied (single node, capacity ${GARAGE_CAPACITY:-100G})"
  fi
  if ! garage key info owui >/dev/null 2>&1; then
    # the key is IMPORTED from owui.secrets (not generated by Garage) so the webs already hold it. Through the admin
    # API with token + body on file descriptors: `garage key import` would put the secret on a command line (ps).
    printf '{"accessKeyId":"%s","secretAccessKey":"%s","name":"owui"}' "$S3_ACCESS_KEY_ID" "$S3_SECRET_ACCESS_KEY" \
      | curl -fsS -X POST -H @<(printf 'Authorization: Bearer %s\n' "$GARAGE_ADMIN_TOKEN") \
             -H 'Content-Type: application/json' --data-binary @- http://127.0.0.1:3903/v2/ImportKey >/dev/null \
      || die "garage ImportKey failed"
    log "garage key owui imported"
  fi
  [ "$(garage key info owui | sed -n 's/^Key ID: *//p')" = "$S3_ACCESS_KEY_ID" ] \
    || die "garage key 'owui' exists with a different access key id than S3_ACCESS_KEY_ID - fix owui.secrets or delete the key"
  garage bucket info "$bucket" >/dev/null 2>&1 || { garage bucket create "$bucket" >/dev/null; log "bucket $bucket created"; }
  garage bucket allow --read --write "$bucket" --key owui >/dev/null
  log "db done: bucket $bucket writable by key owui on http://$DB_IP:3900"
}

# ---------------------------------------------------------------- web
up_web() {
  local node=$1; inputs web
  has_ip "$(node_ip web "$node")" || die "this host does not have $(node_ip web "$node") - wrong node for this host?"
  export OWUI_NODE=$node
  if [ "$node" = b ]; then
    [ "$(http_code "http://$WEB_A_IP:8080/ready")" = 200 ] \
      || die "web a ($WEB_A_IP:8080/ready) is not ready - web a runs the schema migrations and must be up first"
  fi
  mkdir -p "$DIR/files/samples"
  step "pull image"
  dc web pull -q open-webui
  if [ -n "${OPS_RELAY_TARGET:-}" ]; then
    step "build ops relay"
    dc web build -q --no-cache ops-relay   # a cached layer would keep the old Alpine packages
  elif running owui-ops-relay; then
    step "ops relay is off (no OPS_RELAY_TARGET): removing owui-ops-relay"
    dc web --profile ops-relay rm -sf ops-relay >/dev/null
  fi
  step "start open-webui $node (first start: migrations + embedding model download, can take 10+ minutes on small hosts)"
  dc web up -d --force-recreate --wait --wait-timeout 1200
  local c; c=$(http_code http://127.0.0.1:8080/ready); [ "$c" = 200 ] || die "/ready returned $c"
  log "samples: $(find "$DIR/files/samples" -type f | wc -l) file(s) read-only at ${SAMPLES_PATH:-/app/backend/data/samples}"
  if [ -n "${OPS_RELAY_TARGET:-}" ]; then
    docker exec open-webui test -S /app/backend/data/ops-socket/broker.sock || die "ops relay socket not visible inside open-webui"
    log "ops relay running: /app/backend/data/ops-socket/broker.sock -> $OPS_RELAY_TARGET"
  fi
  log "web $node done: /ready 200"
}

# ---------------------------------------------------------------- lb
up_lb() {
  local node=$1; inputs lb
  has_ip "$(node_ip lb "$node")" || die "this host does not have $(node_ip lb "$node") - wrong node for this host?"
  export OWUI_NODE=$node
  step "pull + build images"
  dc lb pull -q haproxy
  dc lb build -q --no-cache keepalived   # a cached layer would keep the old Alpine packages
  step "haproxy -c (config + cert load check)"
  dc lb run --rm --no-deps -T --entrypoint haproxy haproxy -c -f /usr/local/etc/haproxy/haproxy.cfg >/dev/null \
    || die "haproxy rejected haproxy.cfg with these values (run: ./owui.sh check lb, then the command above for the message)"
  step "start haproxy + keepalived"
  # --force-recreate: haproxy.cfg and the cert are bind-mounted files; compose does not see their content change
  dc lb up -d --force-recreate --wait --wait-timeout 120
  local st; st=$(docker inspect -f '{{.State.Status}} {{.RestartCount}}' owui-keepalived)
  [ "$st" = "running 0" ] || { docker logs --tail 5 owui-keepalived >&2; die "owui-keepalived is not running cleanly ($st)"; }
  sleep 6
  if has_ip "$VIP"; then log "this host HOLDS the VIP $VIP"; else log "this host is BACKUP (VIP $VIP is on the peer)"; fi
  log "lb $node done"
}

# ---------------------------------------------------------------- settings copy
pgq() { docker exec -u postgres owui-postgres psql -d openwebui -v ON_ERROR_STOP=1 -At "$@"; }
need_pg() { running owui-postgres || die "owui-postgres is not running on this host - run on the $1 db host"; }

settings_export() {
  local out=${1:?settings-export FILE}; need_pg SOURCE
  local rev t args=()
  rev=$(pgq -c 'select version_num from alembic_version')
  for t in $SETTINGS_TABLES; do args+=(-t "public.$t"); done
  step "export settings tables ($SETTINGS_TABLES) at schema $rev"
  docker exec -u postgres owui-postgres pg_dump -d openwebui --data-only --no-owner --no-privileges "${args[@]}" > "$out.tmp"
  mv -f "$out.tmp" "$out"
  { echo "schema=$rev"; echo "exported_at=$(date -u +%FT%TZ)"; echo "source_host=$(hostname)"
    for t in $SETTINGS_TABLES; do echo "rows.${t//\"/}=$(pgq -c "select count(*) from public.$t")"; done
    echo "sha256=$(sha256sum "$out" | cut -d' ' -f1)"; } > "$out.manifest"
  chmod 0600 "$out" "$out.manifest"
  log "wrote $out ($(du -h "$out" | cut -f1)) + $out.manifest"
  log "SENSITIVE: provider API keys, tool-server keys, function valves (and any LDAP bind password). 0600; delete after import."
  sed 's/^/    /' "$out.manifest" >&2
}

settings_import() {
  local in=${1:?settings-import FILE}
  load_kv "$ENVF" env; need WEBUI_URL; need_pg TARGET
  [ -r "$in" ] && [ -r "$in.manifest" ] || die "need $in and $in.manifest"
  local want got
  want=$(sed -n 's/^schema=//p' "$in.manifest"); got=$(pgq -c 'select version_num from alembic_version' 2>/dev/null || true)
  [ -n "$got" ] || die "target has no Open WebUI schema yet - start web a once first (it runs the migrations)"
  [ "$want" = "$got" ] || die "schema mismatch: bundle $want, target $got - both sides must run the same Open WebUI image"
  [ "$(sha256sum "$in" | cut -d' ' -f1)" = "$(sed -n 's/^sha256=//p' "$in.manifest")" ] || die "bundle sha256 does not match its manifest"
  local conns; conns=$(pgq -c "select count(*) from pg_stat_activity where usename='openwebui'")
  [ "$conns" = 0 ] || die "$conns Open WebUI connections open - run './owui.sh down web' on BOTH web hosts first"

  step "import (one transaction: truncate settings tables, load bundle, webui.url -> $WEBUI_URL, LDAP off)"
  local tl t; tl=$(for t in $SETTINGS_TABLES; do printf 'public.%s, ' "$t"; done)
  # group_member points at group: the imported groups replace the old ones, so their memberships go too
  tl="${tl}public.group_member"
  local sql; sql=$(mktemp)
  {
    echo "\\set ON_ERROR_STOP on"
    echo "BEGIN;"
    # group.parent_group_id references group itself: COPY order cannot satisfy nested groups, so FK triggers are off
    # for this transaction only (superuser session; row counts are checked against the manifest afterwards)
    echo "SET LOCAL session_replication_role = replica;"
    echo "TRUNCATE $tl;"
    cat "$in"   # pg_dump's preamble empties search_path: everything below is schema-qualified
    echo "UPDATE public.config SET value = to_json(:'url'::text), updated_at = extract(epoch from now())::bigint WHERE key = 'webui.url';"
    # Keycloak only: the DB beats env for persistent settings, so LDAP is switched off HERE, and
    # the copied directory bind password is removed from this database
    echo "UPDATE public.config SET value = 'false'::json, updated_at = extract(epoch from now())::bigint WHERE key = 'ldap.enable';"
    echo "UPDATE public.config SET value = '\"\"'::json, updated_at = extract(epoch from now())::bigint WHERE key = 'ldap.server.app_password';"
    if [ -n "${SETTINGS_REPLACE:-}" ]; then
      local pair old new i=0; IFS=';' read -ra pairs <<< "$SETTINGS_REPLACE"
      for pair in "${pairs[@]}"; do
        old=${pair%%|*}; new=${pair#*|}; i=$((i+1))
        printf '\\set old%d %s\n\\set new%d %s\n' $i "'${old//\'/\'\'}'" $i "'${new//\'/\'\'}'"
        echo "UPDATE public.config SET value = replace(value::text, :'old$i', :'new$i')::json WHERE value::text LIKE '%' || :'old$i' || '%';"
      done
    fi
    echo "COMMIT;"
  } > "$sql"
  docker exec -i -u postgres owui-postgres psql -d openwebui -q -v url="$WEBUI_URL" -f - < "$sql" >/dev/null
  shred -u "$sql" 2>/dev/null || rm -f "$sql"

  step "verify row counts against the manifest"
  local n m bad=0
  for t in $SETTINGS_TABLES; do
    n=$(pgq -c "select count(*) from public.$t"); m=$(sed -n "s/^rows.${t//\"/}=//p" "$in.manifest")
    printf '    %-14s %6s (bundle %s)\n' "${t//\"/}" "$n" "$m" >&2
    [ "$n" = "$m" ] || bad=1
  done
  [ $bad = 0 ] || die "row counts differ from the bundle"
  log "webui.url = $(pgq -c "select value from public.config where key='webui.url'"), ldap.enable = $(pgq -c "select value from public.config where key='ldap.enable'")"
  log "settings imported. Now: ./owui.sh up web a (wait for done), then ./owui.sh up web b."
}

# ---------------------------------------------------------------- status
status() {
  [ -r "$ENVF" ] && load_kv "$ENVF" env
  docker ps -a --filter 'name=^(owui-|open-webui$)' --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}' | sed 's/^/    /' >&2
  running open-webui && log "open-webui /ready $(http_code http://127.0.0.1:8080/ready)"
  if [ -n "${VIP:-}" ] && has_ip "$VIP"; then log "VIP $VIP is on THIS host"; fi
  if running owui-haproxy; then
    curl -s "http://127.0.0.1:8404/stats;csv" | awk -F, '$1=="owui_back" && $2!="BACKEND"{printf "    backend %-6s %s\n",$2,$18}' >&2
  fi
  return 0
}

role_arg() { case "${1:-}" in db|web|lb) ;; *) die "role must be db, web or lb";; esac; }
cmd=${1:-}; shift || true
case "$cmd" in
  check)  role_arg "${1:-}"; inputs "$1"; log "inputs for $1 OK" ;;
  up)     role_arg "${1:-}"
          case "$1" in db) up_db ;; web) up_web "${2:-}" ;; lb) up_lb "${2:-}" ;; esac ;;
  down)   role_arg "${1:-}"; export OWUI_NODE=x; load_kv "$DIR/images.lock" images; load_kv "$ENVF" env; load_kv "$SECF" secrets
          if [ "$1" = web ]; then dc web --profile ops-relay down; else dc "$1" down; fi ;;
  ps)     role_arg "${1:-}"; export OWUI_NODE=x; load_kv "$DIR/images.lock" images; load_kv "$ENVF" env; load_kv "$SECF" secrets
          if [ "$1" = web ]; then dc web --profile ops-relay ps; else dc "$1" ps; fi ;;
  logs)   role_arg "${1:-}"; export OWUI_NODE=x; load_kv "$DIR/images.lock" images; load_kv "$ENVF" env; load_kv "$SECF" secrets
          if [ "$1" = web ]; then dc web --profile ops-relay logs -f --tail 200; else dc "$1" logs -f --tail 200; fi ;;
  status) status ;;
  settings-export) settings_export "${1:-}" ;;
  settings-import) settings_import "${1:-}" ;;
  ''|-h|--help|help) sed -n '2,29p' "$0" ;;
  *) die "unknown command '$cmd' (./owui.sh help)" ;;
esac
