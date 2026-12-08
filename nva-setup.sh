#!/usr/bin/env bash
# nva-setup.sh - turn an Ubuntu 22.04 VM into a BGP-speaking NVA (FRR) that
# peers with Azure Route Server. Runs ON the NVA, pushed by lab.sh through
# `az vm run-command invoke`. Safe to re-run (idempotent).
#
# Usage: nva-setup.sh <NVA_ASN> <ARS_ASN> <ARS_IP_1> <ARS_IP_2> <SUMMARY_PREFIX> <SUBNET_GW> <ROUTER_ID>
#   e.g. nva-setup.sh 65001 65515 10.0.0.4 10.0.0.5 10.0.0.0/8 10.0.1.1 10.0.1.4

# run-command may start the script with /bin/sh: re-exec under bash.
if [ -z "${BASH_VERSION:-}" ]; then
  if [ -r "$0" ]; then exec /bin/bash "$0" "$@"; fi
  echo "nva-setup.sh: needs bash" >&2
  exit 1
fi
set -euo pipefail

if [[ $# -ne 7 ]]; then
  echo "usage: $0 NVA_ASN ARS_ASN ARS_IP_1 ARS_IP_2 SUMMARY_PREFIX SUBNET_GW ROUTER_ID" >&2
  exit 2
fi
NVA_ASN=$1 ARS_ASN=$2 ARS_IP1=$3 ARS_IP2=$4 SUMMARY=$5 GW=$6 ROUTER_ID=$7

export DEBIAN_FRONTEND=noninteractive
log() { echo "[nva-setup] $*"; }

# Interface that faces the subnet gateway (eth0 on Azure Ubuntu images).
DEV=$(ip -o route get "$GW" | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}')
[[ -n "$DEV" ]] || { echo "cannot find interface towards $GW" >&2; exit 1; }
log "interface towards $GW: $DEV"

# --- 1. Kernel forwarding -----------------------------------------------------
# Packets come in and go out the same NIC, so stop the kernel from sending ICMP
# redirects (Azure ignores them, but they are noise in captures).
cat >/etc/sysctl.d/90-ars-lab.conf <<'EOF'
net.ipv4.ip_forward = 1
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
EOF
sysctl -q --system
sysctl -q -w "net.ipv4.conf.${DEV}.send_redirects=0"
log "net.ipv4.ip_forward = $(sysctl -n net.ipv4.ip_forward)"

# --- 2. Kernel route for the summary --------------------------------------------
# 10.0.0.0/8 via the Azure subnet gateway (NOT a blackhole/Null0): the NVA
# forwards spoke-to-spoke traffic back to the Azure fabric, which delivers it
# over the VNet peerings. The route also gives the BGP `network` statement a
# RIB entry to originate from. A systemd unit keeps it across reboots and is
# independent of FRR (stopping FRR withdraws BGP but keeps forwarding).
cat >/etc/systemd/system/ars-lab-route.service <<EOF
[Unit]
Description=ARS lab: kernel route ${SUMMARY} via ${GW}
After=network-online.target
Wants=network-online.target
Before=frr.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/ip route replace ${SUMMARY} via ${GW} dev ${DEV}
ExecStart=/usr/sbin/sysctl -q -w net.ipv4.conf.${DEV}.send_redirects=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q ars-lab-route.service
systemctl restart ars-lab-route.service
log "kernel route: $(ip route show "$SUMMARY")"

# --- 3. Install FRR -------------------------------------------------------------
if ! dpkg -s frr >/dev/null 2>&1; then
  log "installing frr (waiting for cloud-init / apt locks first)"
  cloud-init status --wait >/dev/null 2>&1 || true
  apt-get -q -o DPkg::Lock::Timeout=600 update
  apt-get -q -y -o DPkg::Lock::Timeout=600 install frr
else
  log "frr already installed"
fi

sed -i 's/^bgpd=no/bgpd=yes/' /etc/frr/daemons
grep -q '^bgpd=yes' /etc/frr/daemons || { echo "bgpd not enabled in /etc/frr/daemons" >&2; exit 1; }

# --- 4. FRR configuration -------------------------------------------------------
NEW_CONF=$(mktemp)
cat >"$NEW_CONF" <<EOF
! Managed by nva-setup.sh (ARS lab)
frr defaults traditional
hostname nva
log syslog informational
service integrated-vtysh-config
!
router bgp ${NVA_ASN}
 bgp router-id ${ROUTER_ID}
 ! FRR >= 7.4 drops eBGP routes without explicit policy; we use our own policy below
 no bgp ebgp-requires-policy
 neighbor ARS peer-group
 neighbor ARS remote-as ${ARS_ASN}
 ! ARS lives in another subnet, so the eBGP session is not directly connected
 neighbor ARS ebgp-multihop 255
 neighbor ${ARS_IP1} peer-group ARS
 neighbor ${ARS_IP2} peer-group ARS
 !
 address-family ipv4 unicast
  network ${SUMMARY}
  ! keep a copy of what ARS sends (visible with 'received-routes') ...
  neighbor ARS soft-reconfiguration inbound
  ! ... but install none of it: the NVA keeps using the Azure fabric (10.0.1.1)
  neighbor ARS route-map DENY-ALL in
 exit-address-family
!
route-map DENY-ALL deny 10
!
line vty
!
EOF

if cmp -s "$NEW_CONF" /etc/frr/frr.conf && systemctl is-active -q frr; then
  log "frr.conf unchanged and frr running: no restart"
  rm -f "$NEW_CONF"
else
  install -o frr -g frr -m 640 "$NEW_CONF" /etc/frr/frr.conf
  rm -f "$NEW_CONF"
  systemctl enable -q frr
  systemctl restart frr
  log "frr.conf written, frr restarted"
fi

sleep 3
pgrep -x bgpd >/dev/null || { echo "bgpd is not running" >&2; exit 1; }
log "bgpd running (pid $(pgrep -x bgpd))"
vtysh -c 'show ip bgp summary' || true
log "done"
