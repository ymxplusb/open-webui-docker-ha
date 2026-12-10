# owui-keepalived - keepalived has no official image. Alpine pinned by index digest (images.lock IMG_ALPINE);
# keepalived/curl/iproute2 are the versions that Alpine release publishes (recorded in /keepalived.version).
ARG BASE
FROM ${BASE}
RUN apk add --no-cache keepalived curl iproute2 \
 && keepalived --version 2>&1 | head -1 > /keepalived.version
COPY entrypoint.sh /owui-entrypoint.sh
ENTRYPOINT ["/bin/sh", "/owui-entrypoint.sh"]
