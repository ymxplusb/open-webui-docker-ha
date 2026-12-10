#!/bin/sh
# Listens on /run/ops-socket/broker.sock (a volume Open WebUI mounts at /app/backend/data/ops-socket). Every connection
# starts ONE ssh session to OPS_RELAY_TARGET (relay-one) and is piped through it: the target account's authorized_keys
# entry must force the command that answers (restrict,from="<this web's IP>",command="..."). Nothing else is reachable.
set -eu
case "${OPS_RELAY_TARGET:-}" in
  *@*) ;;
  *) echo "ops-relay: OPS_RELAY_TARGET must be user@host" >&2; exit 1 ;;
esac
[ -s /keys/id ] && [ -s /keys/known_hosts ] || { echo "ops-relay: key or known_hosts missing" >&2; exit 1; }
echo "ops-relay: $(tr '\n' ' ' < /ops-relay.version)-> $OPS_RELAY_TARGET port ${OPS_RELAY_PORT:-22}" >&2
exec socat -d UNIX-LISTEN:/run/ops-socket/broker.sock,fork,mode=600,unlink-early,max-children=16 EXEC:/usr/local/bin/relay-one
