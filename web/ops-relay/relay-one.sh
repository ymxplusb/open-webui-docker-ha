#!/bin/sh
# One request: stdin/stdout are the Open WebUI connection. The host key must already be in known_hosts (no TOFU),
# no agent/X11/port forwarding, and the session is killed after OPS_RELAY_TIMEOUT seconds.
exec timeout "${OPS_RELAY_TIMEOUT:-90}" ssh -T -F /dev/null -p "${OPS_RELAY_PORT:-22}" \
  -i /keys/id -o IdentitiesOnly=yes -o BatchMode=yes \
  -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/keys/known_hosts \
  -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 \
  -o ClearAllForwardings=yes -o ForwardAgent=no -o ForwardX11=no \
  "$OPS_RELAY_TARGET"
