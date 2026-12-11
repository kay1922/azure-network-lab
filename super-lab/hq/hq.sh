#!/usr/bin/env bash
# Head office ("on-prem") for the AZ-700 super lab, as Docker containers on this host.
#
# Usage: ./hq.sh <command>
#   up local       start head office plus stand-in Azure gateway (2 instances) and test VM;
#                  internal Docker networks only, nothing exposed, nothing in Azure
#   up azure       start head office against the real Azure VPN gateway (values in hq.env);
#                  publishes UDP 500/4500 and restricts them to the Azure gateway IPs
#   test           checks: tunnels, BGP, routes, ping, DNS (local mode adds a failover test)
#   status         containers, IPsec SAs, BGP summary
#   down           stop and remove everything (and the firewall rule in azure mode)
#   logs [svc]     container logs; `logs ipsec` / `logs bgp` show strongSwan / FRR logs
#   sh <svc>       shell in a container (cpe, dns, client, fake0, fake1, azvm)
#   vtysh          FRR shell on cpe
# shellcheck disable=SC2015  # pass/fail only print, so "A && pass || fail" is safe
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
MODE_FILE=.hq-mode
ENV_FILE=hq.env
FW_CHAIN=HQ-IPSEC
CPE_UPLINK_IP=172.30.10.10
FAILURES=0

log() { printf '\033[1;34m[hq]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[hq] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
pass() { printf '  \033[1;32mPASS\033[0m %s\n' "$*"; }
fail() { printf '  \033[1;31mFAIL\033[0m %s\n' "$*"; FAILURES=$((FAILURES + 1)); }

mode() { [[ -f $MODE_FILE ]] && cat "$MODE_FILE" || echo none; }

load_env() {
  # shellcheck source=/dev/null
  if [[ -f $ENV_FILE ]]; then set -a; . "./$ENV_FILE"; set +a; fi
  if [[ "$1" == local && -z "${PSK:-}" ]]; then
    PSK=$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32)
  fi
  export PSK="${PSK:-}" FAB_PEER_IPS="${FAB_PEER_IPS:-}" FAB_PEER_BGP_IPS="${FAB_PEER_BGP_IPS:-}" FAB_PSK="${FAB_PSK:-}"
  if [[ "$1" == local ]]; then  # head-office DNS forwards this zone to the stand-in Azure VM
    export AZURE_DNS_IP=${AZURE_DNS_IP:-10.0.1.10} AZURE_DNS_ZONES=${AZURE_DNS_ZONES:-azure.contoso.internal}
  fi
}

dc() {
  local m; m=$(mode)
  [[ "$m" == none ]] && die "head office is not running (./hq.sh up local|azure)"
  load_env "$m"
  docker compose -f compose.yaml -f "compose.$m.yaml" "$@"
}

x() { docker exec "hq-$1-1" "${@:2}"; }   # x <service> <cmd...>

# --- firewall for azure mode: only the Azure gateway IPs may reach UDP 500/4500 -----------
fw_apply() {
  sudo -n true 2>/dev/null || die "azure mode needs sudo for the DOCKER-USER firewall rule"
  sudo iptables -N "$FW_CHAIN" 2>/dev/null || sudo iptables -F "$FW_CHAIN"
  for ip in ${PEER_IPS//,/ } ${FAB_PEER_IPS//,/ }; do
    sudo iptables -A "$FW_CHAIN" -s "$ip" -j RETURN
  done
  sudo iptables -A "$FW_CHAIN" -j DROP
  sudo iptables -C DOCKER-USER -d "$CPE_UPLINK_IP" -p udp -m multiport --dports 500,4500 -j "$FW_CHAIN" 2>/dev/null ||
    sudo iptables -I DOCKER-USER -d "$CPE_UPLINK_IP" -p udp -m multiport --dports 500,4500 -j "$FW_CHAIN"
  log "firewall: UDP 500/4500 to cpe allowed only from ${PEER_IPS}${FAB_PEER_IPS:+,$FAB_PEER_IPS}"
}
fw_remove() {
  sudo -n true 2>/dev/null || return 0
  while sudo iptables -D DOCKER-USER -d "$CPE_UPLINK_IP" -p udp -m multiport --dports 500,4500 -j "$FW_CHAIN" 2>/dev/null; do :; done
  sudo iptables -F "$FW_CHAIN" 2>/dev/null && sudo iptables -X "$FW_CHAIN" 2>/dev/null || true
}

cmd_up() {
  local m=${1:-}
  [[ "$m" == local || "$m" == azure ]] || die "usage: ./hq.sh up local|azure"
  [[ "$(mode)" == none || "$(mode)" == "$m" ]] || die "already running in $(mode) mode; ./hq.sh down first"
  load_env "$m"
  if [[ "$m" == azure ]]; then
    [[ -f $ENV_FILE ]] || die "azure mode needs $ENV_FILE (copy hq.env.example)"
    [[ "${PSK:-}" =~ ^[A-Za-z0-9._-]{20,}$ ]] || die "PSK in $ENV_FILE must be 20+ characters of [A-Za-z0-9._-]"
    fw_apply
  fi
  echo "$m" >"$MODE_FILE"
  log "building image and starting head office ($m mode)"
  dc up -d --build --remove-orphans
  log "started. Tunnels and BGP need ~15-40 s; then run ./hq.sh test"
}

cmd_down() {
  [[ "$(mode)" == none ]] && { log "nothing running"; return 0; }
  [[ "$(mode)" == azure ]] && fw_remove
  dc down --remove-orphans
  rm -f "$MODE_FILE"
  log "head office stopped"
}

cmd_status() {
  dc ps
  echo; log "IPsec SAs (cpe)"; x cpe swanctl --list-sas --noblock 2>/dev/null | grep -E 'ESTABLISHED|INSTALLED|CONNECTING' || echo "  none"
  echo; log "BGP (cpe)"; x cpe vtysh -c 'show ip bgp summary' | sed -n '/Neighbor/,$p'
}

# wait_for <seconds> <description> <command...>
wait_for() {
  local t=$1 d=$2; shift 2
  for ((i = 0; i < t; i += 2)); do "$@" >/dev/null 2>&1 && return 0; sleep 2; done
  return 1
}
sas_up() { [[ $(x cpe swanctl --list-sas --noblock 2>/dev/null | grep -c 'INSTALLED') -ge $1 ]]; }
bgp_count() { x cpe vtysh -c 'show ip bgp summary json' | grep -o '"state":"Established"' | wc -l; }
bgp_up() { [[ $(bgp_count) -ge $1 ]]; }
bgp_eq() { [[ $(bgp_count) -eq $1 ]]; }

check_wait() { # check_wait <seconds> <description> <command...>: retry until it passes
  local t=$1 d=$2; shift 2
  if wait_for "$t" "$d" "$@"; then pass "$d"; else fail "$d"; fi
}

check() { # check <description> <command...>
  local d=$1; shift
  if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi
}

cmd_test() {
  local m; m=$(mode)
  [[ "$m" == none ]] && die "head office is not running"
  local npeers=2
  log "waiting for tunnels and BGP (up to 60 s)"
  wait_for 60 sas sas_up $npeers && pass "$npeers IPsec child SAs installed" || fail "$npeers IPsec child SAs installed"
  wait_for 60 bgp bgp_up $npeers && pass "$npeers BGP sessions established" || fail "$npeers BGP sessions established"
  x cpe vtysh -c 'show ip bgp summary' | sed -n '/Neighbor/,/^$/p' | sed 's/^/    /'
  if [[ "$m" == local ]]; then
    check_wait 30 "cpe has ECMP route 10.0.0.0/14 over both tunnels" \
      bash -c "docker exec hq-cpe-1 ip route show 10.0.0.0/14 | grep -c 'nexthop' | grep -qx 2"
    check_wait 30 "fake gateways learned 192.168.10.0/24 from head office" \
      bash -c "docker exec hq-fake0-1 vtysh -c 'show ip bgp' | grep -q 192.168.10.0/24"
    log "routes on cpe"
    x cpe ip route | grep -E 'xfrm|nexthop|^10\.' | sed 's/^/    /'
    check "client -> Azure test VM 10.0.1.10 (ping through the tunnel)" x client ping -c 3 -W 2 10.0.1.10
    check "DNS: dc01.onprem.contoso.internal -> 192.168.10.53" \
      bash -c "docker exec hq-client-1 dig +short dc01.onprem.contoso.internal | grep -qx 192.168.10.53"
    check "DNS: vm1.azure.contoso.internal forwarded through the tunnel -> 10.0.1.10" \
      bash -c "docker exec hq-client-1 dig +short vm1.azure.contoso.internal | grep -qx 10.0.1.10"
    log "failover: stopping gateway instance 0"
    docker stop -t 1 hq-fake0-1 >/dev/null
    wait_for 45 bgp1 bgp_eq 1 &&
      pass "BGP to instance 0 dropped, 1 session left" || fail "BGP to instance 0 dropped"
    check "client -> 10.0.1.10 still works through instance 1" x client ping -c 3 -W 2 10.0.1.10
    log "restoring gateway instance 0"
    docker start hq-fake0-1 >/dev/null
    wait_for 60 bgp2 bgp_up 2 && pass "instance 0 back: 2 BGP sessions" || fail "instance 0 back: 2 BGP sessions"
  else
    check_wait 30 "routes learned from Azure" bash -c "docker exec hq-cpe-1 ip route | grep -q 'dev xfrm.*proto bgp\|nexthop'"
    log "routes on cpe"
    x cpe ip route | grep -E 'xfrm|nexthop' | sed 's/^/    /' 
  fi
  echo
  if ((FAILURES == 0)); then log "all checks passed"; else log "$FAILURES check(s) failed"; exit 1; fi
}

cmd_logs() {
  case "${1:-}" in
    ipsec) x cpe tail -n 60 /var/log/charon.log ;;
    bgp) x cpe tail -n 60 /var/log/frr/frr.log ;;
    *) dc logs --tail 60 ${1:+"$1"} ;;
  esac
}

main() {
  local c=${1:-help}; shift || true
  case "$c" in
    up) cmd_up "$@" ;;
    down) cmd_down ;;
    test) cmd_test ;;
    status) cmd_status ;;
    logs) cmd_logs "$@" ;;
    sh) docker exec -it "hq-${1:?service}-1" bash ;;
    vtysh) docker exec -it hq-cpe-1 vtysh ;;
    help | -h | --help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//' ;;
    *) die "unknown command $c (./hq.sh help)" ;;
  esac
}
main "$@"
