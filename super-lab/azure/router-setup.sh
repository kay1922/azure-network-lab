#!/bin/bash
# Configure an Ubuntu VM as a BGP router (FRR) for the AZ-700 super lab.
# Runs on the VM through Run command. In the portal, paste one header line, then this file:
#
#   set -- <name> <asn> <subnet-gateway> <advertise> <neighbors>
#
#   name        hostname shown in FRR, e.g. fr-rtr
#   asn         this router's AS number, e.g. 65110
#   subnet-gw   first IP of the router's subnet (Azure's gateway), e.g. 10.16.0.1
#   advertise   comma-separated prefixes to announce, or - for none. Each one also gets a kernel
#               route via subnet-gw (never Null0: that would drop the traffic it attracts).
#   neighbors   comma-separated ip/asn/in/out, in = accept|deny, out = all|none
#               deny keeps routes visible (soft-reconfiguration) without installing them.
#
# Examples:
#   set -- core-rtr 65100 10.0.1.1 - 10.0.0.68/65515/deny/all,10.0.0.69/65515/deny/all,10.16.0.4/65110/accept/all,10.32.0.4/65120/accept/all,10.48.0.4/65130/accept/all
#   set -- fr-rtr 65110 10.16.0.1 10.16.0.0/12 10.0.1.4/65100/accept/all
#
# Idempotent: re-running with the same values changes nothing. DRY_RUN=1 prints frr.conf only.
if [ -z "${BASH_VERSION:-}" ]; then exec /bin/bash "$0" "$@"; fi
set -euo pipefail

[[ $# -eq 5 ]] || { echo "usage: set -- <name> <asn> <subnet-gw> <advertise|-> <neighbors>" >&2; exit 2; }
NAME=$1 ASN=$2 GW=$3 ADV=$4 NEIGH=$5
[[ "$ADV" == - ]] && ADV=""
log() { echo "[router-setup] $*"; }

if [[ "${DRY_RUN:-0}" == 1 ]]; then
  DEV=eth0 RID=192.0.2.1
else
  DEV=$(ip -o route get "$GW" | sed -n 's/.* dev \([^ ]*\).*/\1/p')
  RID=$(ip -o route get "$GW" | sed -n 's/.* src \([^ ]*\).*/\1/p')
  [[ -n "$DEV" && -n "$RID" ]] || { echo "cannot find interface towards $GW" >&2; exit 1; }
fi

frr_conf() {
  echo "frr defaults traditional"
  echo "ip nht resolve-via-default"   # BGP neighbours are reached via the default route only
  echo "hostname $NAME"
  echo "log syslog informational"
  echo "route-map ALLOW-ALL permit 10"
  echo "route-map DENY-ALL deny 10"
  echo "router bgp $ASN"
  echo " bgp router-id $RID"
  echo " no bgp ebgp-requires-policy"
  local n ip asn in out
  for n in ${NEIGH//,/ }; do
    IFS=/ read -r ip asn in out <<<"$n"
    echo " neighbor $ip remote-as $asn"
    echo " neighbor $ip ebgp-multihop 255"
  done
  echo " address-family ipv4 unicast"
  for p in ${ADV//,/ }; do echo "  network $p"; done
  for n in ${NEIGH//,/ }; do
    IFS=/ read -r ip asn in out <<<"$n"
    echo "  neighbor $ip soft-reconfiguration inbound"
    echo "  neighbor $ip route-map $([[ $in == accept ]] && echo ALLOW-ALL || echo DENY-ALL) in"
    echo "  neighbor $ip route-map $([[ $out == all ]] && echo ALLOW-ALL || echo DENY-ALL) out"
  done
  echo " exit-address-family"
}

if [[ "${DRY_RUN:-0}" == 1 ]]; then frr_conf; exit 0; fi

# Forwarding on, ICMP redirects off (traffic enters and leaves through the same NIC).
cat >/etc/sysctl.d/90-lab-router.conf <<EOF
net.ipv4.ip_forward = 1
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.$DEV.send_redirects = 0
EOF
sysctl -q --system

# Kernel routes for the announced prefixes, via Azure's subnet gateway, before FRR starts.
{ echo "[Unit]"; echo "Description=Lab router static routes"; echo "After=network-online.target"
  # No "Before=frr.service": FRR orders itself before network.target, so that would be a cycle
  # and systemd drops one of the two jobs at boot. FRR picks up the kernel route when it appears.
  echo "Wants=network-online.target"
  echo "[Service]"; echo "Type=oneshot"; echo "RemainAfterExit=yes"
  echo "ExecStart=/bin/true"
  for p in ${ADV//,/ }; do echo "ExecStart=/usr/sbin/ip route replace $p via $GW dev $DEV"; done
  echo "[Install]"; echo "WantedBy=multi-user.target"; } >/etc/systemd/system/lab-routes.service
systemctl daemon-reload
systemctl enable --now lab-routes.service >/dev/null
systemctl restart lab-routes.service

if ! command -v vtysh >/dev/null; then
  log "installing FRR"
  cloud-init status --wait >/dev/null 2>&1 || true
  DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 update -qq
  DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 install -y -qq frr >/dev/null
fi
sed -i 's/^bgpd=no/bgpd=yes/' /etc/frr/daemons

NEW=$(frr_conf)
if [[ "$NEW" != "$(cat /etc/frr/frr.conf 2>/dev/null)" ]]; then
  printf '%s\n' "$NEW" >/etc/frr/frr.conf
  chown frr:frr /etc/frr/frr.conf
  systemctl restart frr
  log "frr.conf updated, FRR restarted"
else
  systemctl is-active -q frr || systemctl restart frr
  log "frr.conf unchanged"
fi
systemctl enable -q frr
sleep 3
pgrep -x bgpd >/dev/null || { echo "bgpd is not running" >&2; exit 1; }
vtysh -c 'show ip bgp summary' | sed -n '/Neighbor/,$p'
log "done"
