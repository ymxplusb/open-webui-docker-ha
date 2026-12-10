#!/bin/sh
# owui-keepalived entrypoint: build keepalived.conf from the environment, then run keepalived.
# Unicast VRRP between the two LB hosts (no multicast needed), PASS auth (8 chars). Health = THIS host's HAProxy is
# alive (127.0.0.1:8406/healthz). Deliberately NOT the webs: if the DB or both webs are down, both LBs are equally
# broken and moving the VIP would only flap.
set -eu
die() { echo "owui-keepalived: ERROR: $*" >&2; exit 1; }

case "${OWUI_NODE:-}" in
  a) SELF=$LB_A_IP PEER=$LB_B_IP STATE=MASTER PRIO=150 ;;
  b) SELF=$LB_B_IP PEER=$LB_A_IP STATE=BACKUP PRIO=100 ;;
  *) die "OWUI_NODE must be a or b" ;;
esac
printf '%s' "$VRRP_PASS" | grep -Eq '^[A-Za-z0-9]{8}$' || die "VRRP_PASS must be exactly 8 letters/digits"
IFACE=${LB_INTERFACE:-$(ip -4 route get "$PEER" | sed -n 's/.* dev \([^ ]*\).*/\1/p')}
[ -n "$IFACE" ] || die "no interface toward $PEER (set LB_INTERFACE in owui.env)"
# catches `up lb a` on lb b's host
ip -4 -o addr show dev "$IFACE" | grep -q " $SELF/" || die "this host has no $SELF on $IFACE - wrong node (a/b) for this host?"

umask 077
mkdir -p /etc/keepalived   # the Alpine package does not create it
cat > /etc/keepalived/keepalived.conf <<EOF
global_defs {
    router_id ${DEPLOY_NAME}-lb-${OWUI_NODE}
    enable_script_security
    script_user root
    vrrp_version 2
}
vrrp_script chk_haproxy {
    script "/usr/bin/curl -fsS --max-time 2 -o /dev/null http://127.0.0.1:8406/healthz"
    interval 2
    timeout 3
    fall 3
    rise 2
    weight -60
}
vrrp_instance VI_OWUI {
    state ${STATE}
    interface ${IFACE}
    virtual_router_id ${VRRP_ROUTER_ID}
    priority ${PRIO}
    advert_int 1
    unicast_src_ip ${SELF}
    unicast_peer {
        ${PEER}
    }
    authentication {
        auth_type PASS
        auth_pass ${VRRP_PASS}
    }
    virtual_ipaddress {
        ${VIP}/${VIP_CIDR} dev ${IFACE}
    }
    track_script {
        chk_haproxy
    }
}
EOF
echo "owui-keepalived: node $OWUI_NODE $STATE prio $PRIO on $IFACE, self $SELF peer $PEER, VIP $VIP/$VIP_CIDR id $VRRP_ROUTER_ID; $(cat /keepalived.version)" >&2
exec keepalived -n -l -D -f /etc/keepalived/keepalived.conf
