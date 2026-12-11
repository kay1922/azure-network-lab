#!/bin/bash
# Head-office node. Usage: entrypoint.sh <router|fakegw|dns|client|azvm>
# All settings come from environment variables (see compose files).
set -euo pipefail

ROLE=${1:?role required}
log() { echo "[$(date -u +%H:%M:%S) $ROLE] $*"; }
die() { log "ERROR: $*"; exit 1; }

# dev_of <ip>: interface that holds this IPv4 address
dev_of() { ip -o -4 addr show | awk -v ip="$1" '{split($4, a, "/"); if (a[1] == ip) print $2}' | head -n1; }
csv() { tr ',' ' ' <<<"$1"; }

# --- strongSwan -------------------------------------------------------------------------
write_charon_conf() {
  cat >/etc/strongswan.d/zz-lab.conf <<EOF
charon {
  install_routes = no        # FRR owns routing; tunnels are route-based (xfrm interfaces)
  install_virtual_ip = no
  retransmit_timeout = 2.0   # detect a dead peer in ~15 s instead of ~2.5 min
  retransmit_base = 1.5
  retransmit_tries = 3
  filelog {
    lab {
      path = /var/log/charon.log
      time_format = %b %e %T
      default = 1
      flush_line = yes
    }
  }
}
EOF
}

# swanctl_conn <name> <if_id> <local_addr> <local_id> <remote_addr> <remote_id> <start_action>
swanctl_conn() {
  cat <<EOF
  $1 {
    version = 2
    local_addrs = $3
    remote_addrs = $5
    proposals = ${IKE_PROPOSAL}
    encap = ${ENCAP:-yes}
    dpd_delay = 15s
    keyingtries = 0
    rekey_time = 8h
    if_id_in = $2
    if_id_out = $2
    local { auth = psk
            id = $4 }
    remote { auth = psk
             id = $6 }
    children {
      $1 {
        local_ts = 0.0.0.0/0
        remote_ts = 0.0.0.0/0
        esp_proposals = ${ESP_PROPOSAL}
        rekey_time = 1h
        start_action = $7
        dpd_action = restart
        close_action = $([[ $7 == start ]] && echo start || echo none)
      }
    }
  }
EOF
}

swanctl_secret() { # <name> <local_id> <remote_id> [psk]
  printf '  ike-%s {\n    id-1 = %s\n    id-2 = %s\n    secret = "%s"\n  }\n' "$1" "$2" "$3" "${4:-$PSK}"
}

start_charon() {
  rm -f /var/run/charon.vici /var/run/charon.pid
  /usr/lib/strongswan/charon &
  CHARON_PID=$!
  for _ in $(seq 50); do [[ -S /var/run/charon.vici ]] && break; sleep 0.2; done
  swanctl --load-all --noprompt >/dev/null || die "swanctl --load-all failed"
  log "strongSwan up (pid $CHARON_PID)"
}

# --- FRR --------------------------------------------------------------------------------
start_frr() {
  rm -rf /var/tmp/frr /var/run/frr/*   # stale state from a previous start of this container
  mkdir -p /var/run/frr /var/log/frr
  echo "service integrated-vtysh-config" >/etc/frr/vtysh.conf
  chown -R frr:frr /var/run/frr /var/log/frr /etc/frr
  for d in mgmtd zebra staticd bgpd; do /usr/lib/frr/$d -d -F traditional; done
  sleep 1
  vtysh -b >/dev/null || die "vtysh could not apply /etc/frr/frr.conf"
  log "FRR up"
}

check_psk() {
  [[ "${PSK:-}" =~ ^[A-Za-z0-9._-]{20,}$ ]] || die "PSK must be 20+ characters of [A-Za-z0-9._-]"
}

# add_tunnel <index> <wan_dev> <local_bgp_ip> <remote_bgp_ip>: route-based tunnel interface
add_tunnel() {
  local ifn="xfrm$1"
  ip link del "$ifn" 2>/dev/null || true
  ip link add "$ifn" type xfrm dev "$2" if_id $(($1 + 1))
  ip link set "$ifn" mtu 1400 up
  ip route replace "$4/32" dev "$ifn" src "$3"
}

add_loopback() { # BGP source address
  ip link del bgp0 2>/dev/null || true
  ip link add bgp0 type dummy && ip addr add "$1/32" dev bgp0 && ip link set bgp0 up
}

# --- roles ------------------------------------------------------------------------------
role_router() {
  check_psk
  : "${WAN_IP:?}" "${PEER_IPS:?}" "${PEER_BGP_IPS:?}"
  local wan_dev; wan_dev=$(dev_of "$WAN_IP"); [[ -n "$wan_dev" ]] || die "no interface with $WAN_IP"
  local local_id=${IKE_LOCAL_ID:-$WAN_IP}
  local -a peers bgps; read -ra peers <<<"$(csv "$PEER_IPS")"; read -ra bgps <<<"$(csv "$PEER_BGP_IPS")"
  ((${#peers[@]} == ${#bgps[@]})) || die "PEER_IPS and PEER_BGP_IPS need the same number of entries"
  # Optional second Azure side (Fabrikam Virtual WAN): own tunnels, own PSK, own BGP peer group.
  local -a fpeers=() fbgps=()
  if [[ -n "${FAB_PEER_IPS:-}" ]]; then
    read -ra fpeers <<<"$(csv "$FAB_PEER_IPS")"; read -ra fbgps <<<"$(csv "${FAB_PEER_BGP_IPS:-}")"
    ((${#fpeers[@]} == ${#fbgps[@]})) || die "FAB_PEER_IPS and FAB_PEER_BGP_IPS need the same number of entries"
    [[ "${FAB_PSK:-}" =~ ^[A-Za-z0-9._-]{20,}$ ]] || die "FAB_PSK missing or too short"
  fi
  local off=${#peers[@]}

  add_loopback "$HQ_BGP_IP"

  write_charon_conf
  { echo "connections {"
    for i in "${!peers[@]}"; do
      add_tunnel "$i" "$wan_dev" "$HQ_BGP_IP" "${bgps[$i]}"
      swanctl_conn "gw$i" $((i + 1)) "$WAN_IP" "$local_id" "${peers[$i]}" "${peers[$i]}" start
    done
    for i in "${!fpeers[@]}"; do
      add_tunnel $((off + i)) "$wan_dev" "$HQ_BGP_IP" "${fbgps[$i]}"
      swanctl_conn "fab$i" $((off + i + 1)) "$WAN_IP" "$local_id" "${fpeers[$i]}" "${fpeers[$i]}" start
    done
    echo "}"; echo "secrets {"
    for i in "${!peers[@]}"; do swanctl_secret "gw$i" "$local_id" "${peers[$i]}"; done
    for i in "${!fpeers[@]}"; do swanctl_secret "fab$i" "$local_id" "${fpeers[$i]}" "$FAB_PSK"; done
    echo "}"; } >/etc/swanctl/swanctl.conf
  chmod 600 /etc/swanctl/swanctl.conf

  { echo "frr defaults traditional"
    echo "hostname hq-cpe"
    echo "log file /var/log/frr/frr.log informational"
    local n=10
    for p in $(csv "$ACCEPT_PREFIXES"); do echo "ip prefix-list FROM-AZURE seq $n permit $p le 24"; n=$((n + 10)); done
    n=10
    for p in $(csv "$ADVERTISE"); do
      echo "ip prefix-list TO-AZURE seq $n permit $p"; echo "ip prefix-list TO-FABRIKAM seq $n permit $p"; n=$((n + 10))
    done
    if ((${#fpeers[@]})); then  # transit: each Azure side learns the other's prefixes through the head office
      echo "ip prefix-list TO-AZURE seq 500 permit ${FAB_PREFIXES:-172.16.0.0/12} le 24"
      echo "ip prefix-list TO-FABRIKAM seq 500 permit ${CONTOSO_PREFIXES:-10.0.0.0/8} le 24"
      echo "route-map TO-FABRIKAM permit 10"
      echo " match ip address prefix-list TO-FABRIKAM"
    fi
    echo "route-map FROM-AZURE permit 10"
    echo " match ip address prefix-list FROM-AZURE"
    echo "route-map TO-AZURE permit 10"
    echo " match ip address prefix-list TO-AZURE"
    echo "router bgp $HQ_ASN"
    echo " bgp router-id $HQ_BGP_IP"
    echo " neighbor AZURE peer-group"
    echo " neighbor AZURE remote-as $PEER_ASN"
    echo " neighbor AZURE ebgp-multihop 2"
    echo " neighbor AZURE update-source $HQ_BGP_IP"
    echo " neighbor AZURE timers 10 30"
    for b in "${bgps[@]}"; do echo " neighbor $b peer-group AZURE"; done
    if ((${#fpeers[@]})); then
      echo " neighbor FABRIKAM peer-group"
      echo " neighbor FABRIKAM remote-as ${FAB_ASN:-65515}"
      echo " neighbor FABRIKAM ebgp-multihop 2"
      echo " neighbor FABRIKAM update-source $HQ_BGP_IP"
      echo " neighbor FABRIKAM timers 10 30"
      for b in "${fbgps[@]}"; do echo " neighbor $b peer-group FABRIKAM"; done
    fi
    echo " address-family ipv4 unicast"
    for p in $(csv "$ADVERTISE"); do echo "  network $p"; done
    echo "  neighbor AZURE soft-reconfiguration inbound"
    echo "  neighbor AZURE route-map FROM-AZURE in"
    echo "  neighbor AZURE route-map TO-AZURE out"
    if ((${#fpeers[@]})); then
      # Both Azure sides use AS 65515: replace it in the path, or each side drops the other's routes.
      echo "  neighbor AZURE as-override"
      echo "  neighbor FABRIKAM as-override"
      echo "  neighbor FABRIKAM soft-reconfiguration inbound"
      echo "  neighbor FABRIKAM route-map FROM-AZURE in"
      echo "  neighbor FABRIKAM route-map TO-FABRIKAM out"
    fi
    echo "  maximum-paths 2"
    echo " exit-address-family"; } >/etc/frr/frr.conf

  start_frr
  start_charon
  log "router ready: wan=$wan_dev local_id=$local_id peers=${peers[*]} bgp=${bgps[*]}"
  wait "$CHARON_PID"
}

# Local stand-in for one Azure VPN gateway instance (used only by `hq.sh up local`).
role_fakegw() {
  check_psk
  local wan_dev; wan_dev=$(dev_of "$GW_WAN_IP"); [[ -n "$wan_dev" ]] || die "no interface with $GW_WAN_IP"
  add_loopback "$GW_BGP_IP"
  add_tunnel 0 "$wan_dev" "$GW_BGP_IP" "$HQ_BGP_IP"

  write_charon_conf
  { echo "connections {"
    swanctl_conn hq 1 "$GW_WAN_IP" "$GW_WAN_IP" "$CPE_WAN_IP" "$CPE_ID" start   # Azure also initiates
    echo "}"; echo "secrets {"; swanctl_secret hq "$GW_WAN_IP" "$CPE_ID"; echo "}"; } >/etc/swanctl/swanctl.conf

  cat >/etc/frr/frr.conf <<EOF
frr defaults traditional
hostname fake-gw$GW_INDEX
log file /var/log/frr/frr.log informational
ip route $GW_ADVERTISE blackhole
router bgp 65515
 bgp router-id $GW_BGP_IP
 no bgp ebgp-requires-policy
 neighbor $HQ_BGP_IP remote-as $HQ_ASN
 neighbor $HQ_BGP_IP ebgp-multihop 2
 neighbor $HQ_BGP_IP update-source $GW_BGP_IP
 neighbor $HQ_BGP_IP timers 10 30
 address-family ipv4 unicast
  network $GW_ADVERTISE
 exit-address-family
EOF
  start_frr
  start_charon
  log "fake Azure gateway instance $GW_INDEX ready"
  wait "$CHARON_PID"
}

dnsmasq_run() { # extra args...
  exec dnsmasq --keep-in-foreground --log-facility=- --no-resolv --no-hosts --bind-dynamic "$@"
}

role_dns() {
  ip route replace 10.0.0.0/8 via "$HQ_LAN_IP"
  ip route replace 172.16.0.0/12 via "$HQ_LAN_IP"
  local -a fwd=()
  if [[ -n "${AZURE_DNS_IP:-}" ]]; then
    for z in $(csv "$AZURE_DNS_ZONES"); do fwd+=("--server=/$z/$AZURE_DNS_IP"); done
  fi
  log "dnsmasq: onprem.contoso.internal authoritative; forwarding ${AZURE_DNS_ZONES:-nothing} to ${AZURE_DNS_IP:-none}"
  dnsmasq_run --listen-address="$DNS_IP" --local=/onprem.contoso.internal/ --domain=onprem.contoso.internal \
    --host-record=dc01.onprem.contoso.internal,"$DNS_IP" \
    --host-record=client.onprem.contoso.internal,"$CLIENT_IP" \
    --host-record=cpe.onprem.contoso.internal,"$HQ_LAN_IP" "${fwd[@]}"
}

role_client() {
  ip route replace default via "$HQ_LAN_IP"
  echo "nameserver $DNS_IP" >/etc/resolv.conf
  echo "search onprem.contoso.internal" >>/etc/resolv.conf
  log "client ready (default via $HQ_LAN_IP, dns $DNS_IP)"
  exec sleep infinity
}

# Local stand-in for an Azure VM that also answers DNS for azure.contoso.internal.
role_azvm() {
  ip route replace 192.168.0.0/16 via "$AZVM_GW"
  log "azure test VM ready (192.168.0.0/16 via $AZVM_GW)"
  dnsmasq_run --listen-address="$AZVM_IP" --local=/azure.contoso.internal/ \
    --host-record=vm1.azure.contoso.internal,"$AZVM_IP"
}

case "$ROLE" in
  router | fakegw | dns | client | azvm) "role_$ROLE" ;;
  *) die "unknown role $ROLE" ;;
esac
