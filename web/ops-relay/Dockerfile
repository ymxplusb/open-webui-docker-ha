# owui-ops-relay - optional: carries the "Systems Admin (SSH)" tool's requests from Open WebUI to an operations host.
# Alpine pinned by index digest (images.lock IMG_ALPINE) + socat + the OpenSSH client, built on the web host.
ARG BASE
FROM ${BASE}
RUN apk add --no-cache socat openssh-client-default \
 && { socat -V | sed -n 2p; ssh -V 2>&1; } > /ops-relay.version
COPY entrypoint.sh /owui-entrypoint.sh
COPY relay-one.sh /usr/local/bin/relay-one
ENTRYPOINT ["/bin/sh", "/owui-entrypoint.sh"]
