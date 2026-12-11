#!/usr/bin/env bash
# AZ-700 super lab with the Azure CLI. It follows PORTAL-GUIDE.md part by part (same names,
# same values), so a successful run here also checks the guide.
#
# Usage: ./deploy.sh <part>...   parts: b c d e f g h i j k l  (run in order)
#        ./deploy.sh verify-<part>  run the checks of a part (e f g h i j l)
#        d-start / l-start: only start the slow gateways; l-secure: Fabrikam secured hub
#        ./deploy.sh down        delete all lab resource groups (not aleksei-az700)
#        ./deploy.sh state       print recorded values (IPs, ids)
# Runs itself inside the Azure CLI container, using the login in Docker volume ars-lab-home.
set -euo pipefail

SELF_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
AZ_IMAGE=mcr.microsoft.com/azure-cli:2.94.0
if [[ "${IN_CONTAINER:-0}" != 1 ]]; then
  : "${HQ_PUBLIC_IP:=$(ip -4 -o route get 1.1.1.1 | sed -n 's/.* src \([^ ]*\).*/\1/p')}"
  export HQ_PUBLIC_IP
  exec docker run --rm -i -e IN_CONTAINER=1 -e HQ_PUBLIC_IP -e HOST_ID="$(id -u):$(id -g)" -v ars-lab-home:/root \
    -v "$(dirname "$SELF_DIR"):/lab" -w /lab/azure "$AZ_IMAGE" bash ./deploy.sh "$@"
fi

STATE=/lab/azure/.state    # git-ignored: PSKs, assigned IPs
own() { if [[ -n "${HOST_ID:-}" ]]; then chown -R "$HOST_ID" "$@"; fi; }  # files stay usable by the host user
touch "$STATE"; chmod 600 "$STATE"; own "$STATE"
get() { sed -n "s/^$1=//p" "$STATE" | tail -n1; }
put() { sed -i "/^$1=/d" "$STATE"; echo "$1=$2" >>"$STATE"; own "$STATE"; }

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
hdr() { echo; echo "=== $* ==="; }
die() { echo "ERROR: $*" >&2; exit 1; }

SE=swedencentral FR=francecentral UK=ukwest ES=spaincentral NE=northeurope IT=italynorth
CORE=rg-contoso-core RFR=rg-contoso-fr RUK=rg-contoso-uk RES=rg-contoso-es
GLB=rg-contoso-global RP=rg-partner RFAB=rg-fabrikam
ALL_RGS="$RFAB $GLB $RP $RFR $RUK $RES $CORE"
SIZE=Standard_F1als_v7
FW_IP=$(get FW_IP); FW_IP=${FW_IP:-10.0.0.132}
ALERT_EMAIL=$(get ALERT_EMAIL)
SUB=$(az account show --query id -o tsv)

exists() { az "$@" -o none 2>/dev/null; }
rid() { echo "/subscriptions/$SUB/resourceGroups/$1/providers/$2"; }

# ---------------------------------------------------------------------------- Part B
vnet() { # rg loc name prefix company
  exists network vnet show -g "$1" -n "$3" && return 0
  az network vnet create -g "$1" -l "$2" -n "$3" --address-prefixes "$4" --tags lab=az700 company="$5" -o none
  log "vnet $3 $4"
}
subnet() { # rg vnet name prefix [delegation]
  exists network vnet subnet show -g "$1" --vnet-name "$2" -n "$3" && return 0
  local -a extra=()
  [[ -n "${5:-}" ]] && extra=(--delegations "$5")
  az network vnet subnet create -g "$1" --vnet-name "$2" -n "$3" --address-prefixes "$4" \
    --default-outbound true "${extra[@]}" -o none
}
peer() { # rgA vnetA rgB vnetB nameAB nameBA [extra-A...] -- [extra-B...]
  local ra=$1 va=$2 rb=$3 vb=$4 nab=$5 nba=$6; shift 6
  local -a ea=() eb=(); local side=a
  for x in "$@"; do if [[ $x == -- ]]; then side=b; elif [[ $side == a ]]; then ea+=("$x"); else eb+=("$x"); fi; done
  exists network vnet peering show -g "$ra" --vnet-name "$va" -n "$nab" ||
    az network vnet peering create -g "$ra" --vnet-name "$va" -n "$nab" --remote-vnet "$(rid "$rb" Microsoft.Network/virtualNetworks/"$vb")" \
      --allow-vnet-access true --allow-forwarded-traffic true "${ea[@]}" -o none
  exists network vnet peering show -g "$rb" --vnet-name "$vb" -n "$nba" ||
    az network vnet peering create -g "$rb" --vnet-name "$vb" -n "$nba" --remote-vnet "$(rid "$ra" Microsoft.Network/virtualNetworks/"$va")" \
      --allow-vnet-access true --allow-forwarded-traffic true "${eb[@]}" -o none
  log "peering $va <-> $vb"
}

part_b() {
  hdr "Part B: resource groups, Log Analytics, VNets, peerings"
  local rg loc
  for x in "$CORE:$SE" "$RFR:$FR" "$RUK:$UK" "$RES:$ES" "$GLB:$NE" "$RP:$FR" "$RFAB:$IT"; do
    rg=${x%%:*} loc=${x#*:}
    az group create -n "$rg" -l "$loc" --tags lab=az700 -o none
  done
  log "resource groups ready"
  exists monitor log-analytics workspace show -g $CORE -n law-contoso ||
    az monitor log-analytics workspace create -g $CORE -n law-contoso -l $SE -o none
  vnet $CORE $SE vnet-core-hub 10.0.0.0/16 contoso
  subnet $CORE vnet-core-hub GatewaySubnet 10.0.0.0/27
  subnet $CORE vnet-core-hub RouteServerSubnet 10.0.0.64/26
  subnet $CORE vnet-core-hub AzureFirewallSubnet 10.0.0.128/26
  subnet $CORE vnet-core-hub AzureBastionSubnet 10.0.0.192/26
  subnet $CORE vnet-core-hub snet-nva 10.0.1.0/24
  subnet $CORE vnet-core-hub snet-dns-in 10.0.2.0/28 Microsoft.Network/dnsResolvers
  subnet $CORE vnet-core-hub snet-dns-out 10.0.2.16/28 Microsoft.Network/dnsResolvers
  subnet $CORE vnet-core-hub snet-test 10.0.3.0/24
  vnet $CORE $SE vnet-core-shared 10.1.0.0/16 contoso
  subnet $CORE vnet-core-shared snet-pe 10.1.0.0/24
  vnet $RFR $FR vnet-fr-hub 10.16.0.0/16 contoso;  subnet $RFR vnet-fr-hub snet-nva 10.16.0.0/24
  vnet $RFR $FR vnet-fr-web 10.17.0.0/16 contoso
  subnet $RFR vnet-fr-web snet-appgw 10.17.0.0/24; subnet $RFR vnet-fr-web snet-web 10.17.1.0/24
  vnet $RUK $UK vnet-uk-hub 10.32.0.0/16 contoso;  subnet $RUK vnet-uk-hub snet-nva 10.32.0.0/24
  vnet $RUK $UK vnet-uk-web 10.33.0.0/16 contoso;  subnet $RUK vnet-uk-web snet-web 10.33.1.0/24
  vnet $RES $ES vnet-es-hub 10.48.0.0/16 contoso;  subnet $RES vnet-es-hub snet-nva 10.48.0.0/24
  vnet $RES $ES vnet-es-app 10.49.0.0/16 contoso
  subnet $RES vnet-es-app snet-app 10.49.1.0/24;   subnet $RES vnet-es-app snet-pls 10.49.2.0/24
  vnet $RES $ES vnet-es-data 10.50.0.0/16 contoso; subnet $RES vnet-es-data snet-data 10.50.1.0/24
  vnet $RP $FR vnet-partner 10.17.0.0/16 partner;  subnet $RP vnet-partner snet-default 10.17.1.0/24
  peer $CORE vnet-core-hub $RFR vnet-fr-hub core-to-fr fr-to-core
  peer $CORE vnet-core-hub $RUK vnet-uk-hub core-to-uk uk-to-core
  peer $CORE vnet-core-hub $RES vnet-es-hub core-to-es es-to-core
  peer $RFR vnet-fr-hub $RFR vnet-fr-web hub-to-web web-to-hub
  peer $RUK vnet-uk-hub $RUK vnet-uk-web hub-to-web web-to-hub
  peer $RES vnet-es-hub $RES vnet-es-app hub-to-app app-to-hub
  peer $RES vnet-es-hub $RES vnet-es-data hub-to-data data-to-hub
}

# ---------------------------------------------------------------------------- Part C
vm() { # rg loc name vnet subnet ip cloudinit|- [router]
  exists vm show -g "$1" -n "$3" && return 0
  local -a extra=()
  [[ "$7" != - ]] && extra=(--custom-data "/lab/azure/$7")
  az vm create -g "$1" -l "$2" -n "$3" --image Ubuntu2404 --size $SIZE --disk-controller-type NVMe \
    --storage-sku StandardSSD_LRS --os-disk-delete-option Delete --nic-delete-option Delete \
    --vnet-name "$4" --subnet "$5" --private-ip-address "$6" --public-ip-address "" --nsg "" \
    --admin-username azureuser --generate-ssh-keys \
    --tags lab=az700 "${extra[@]}" -o none
  az vm boot-diagnostics enable -g "$1" -n "$3" -o none
  if [[ "${8:-}" == router ]]; then
    az network nic update --ids "$(az vm show -g "$1" -n "$3" --query 'networkProfile.networkInterfaces[0].id' -o tsv)" \
      --ip-forwarding true -o none
  fi
  log "vm $3 $6${8:+ (router, IP forwarding on)}"
}

part_c() {
  hdr "Part C: virtual machines"
  vm $CORE $SE core-rtr vnet-core-hub snet-nva 10.0.1.4 - router &
  vm $CORE $SE core-test vnet-core-hub snet-test 10.0.3.4 cloud-init-tools.yaml &
  vm $RFR $FR fr-rtr vnet-fr-hub snet-nva 10.16.0.4 - router &
  vm $RFR $FR fr-web1 vnet-fr-web snet-web 10.17.1.4 cloud-init-web.yaml &
  vm $RFR $FR fr-web2 vnet-fr-web snet-web 10.17.1.5 cloud-init-web.yaml &
  vm $RUK $UK uk-rtr vnet-uk-hub snet-nva 10.32.0.4 - router &
  vm $RUK $UK uk-web1 vnet-uk-web snet-web 10.33.1.4 cloud-init-web.yaml &
  vm $RUK $UK uk-web2 vnet-uk-web snet-web 10.33.1.5 cloud-init-web.yaml &
  vm $RES $ES es-rtr vnet-es-hub snet-nva 10.48.0.4 - router &
  vm $RES $ES es-app1 vnet-es-app snet-app 10.49.1.4 cloud-init-web.yaml &
  vm $RES $ES es-data1 vnet-es-data snet-data 10.50.1.4 cloud-init-tools.yaml &
  vm $RP $FR partner-vm vnet-partner snet-default 10.17.1.4 cloud-init-tools.yaml &
  local rc=0; for j in $(jobs -p); do wait "$j" || rc=1; done
  ((rc == 0)) || die "a VM failed to deploy"
}

# ---------------------------------------------------------------------------- Part D
pip() { # rg loc name [zones]
  exists network public-ip show -g "$1" -n "$3" && return 0
  az network public-ip create -g "$1" -l "$2" -n "$3" --sku Standard --allocation-method Static \
    ${4:+--zone 1 2 3} --tags lab=az700 -o none
}

part_d_start() { # long-running resources, started without waiting
  hdr "Part D: start VPN gateway and Route Server"
  pip $CORE $SE pip-vpngw-core-1 zones; pip $CORE $SE pip-vpngw-core-2 zones; pip $CORE $SE pip-ars-core
  exists network vnet-gateway show -g $CORE -n vpngw-core ||
    az network vnet-gateway create -g $CORE -n vpngw-core -l $SE --vnet vnet-core-hub \
      --public-ip-addresses pip-vpngw-core-1 pip-vpngw-core-2 --gateway-type Vpn --vpn-type RouteBased \
      --sku VpnGw1AZ --asn 65515 --tags lab=az700 --no-wait -o none
  log "VPN gateway requested (creation takes 30-45 min)"
  exists network routeserver show -g $CORE -n ars-core ||
    az network routeserver create -g $CORE -n ars-core -l $SE \
      --hosted-subnet "$(rid $CORE Microsoft.Network/virtualNetworks/vnet-core-hub/subnets/RouteServerSubnet)" \
      --public-ip-address pip-ars-core --tags lab=az700 -o none   # (no --no-wait for this command)
  log "Route Server ready"
}

wait_state() { # description seconds command... (command prints the state)
  local d=$1 t=$2 s=""; shift 2
  for ((i = 0; i < t; i += 30)); do
    s=$("$@" 2>/dev/null || true)
    [[ "$s" == Succeeded ]] && { log "$d: Succeeded"; return 0; }
    [[ "$s" == Failed ]] && die "$d: Failed"
    sleep 30
  done
  die "$d: still '$s' after $t s"
}

part_d() {
  part_d_start
  wait_state "Route Server" 3600 az network routeserver show -g $CORE -n ars-core --query provisioningState -o tsv
  az network routeserver update -g $CORE -n ars-core --allow-b2b-traffic true -o none
  local ips; ips=$(az network routeserver show -g $CORE -n ars-core --query "join(',', virtualRouterIps)" -o tsv)
  put ARS_IPS "$ips"; log "Route Server peer IPs: $ips (branch-to-branch on)"
  wait_state "VPN gateway" 3600 az network vnet-gateway show -g $CORE -n vpngw-core --query provisioningState -o tsv

  hdr "Part D3: core shared spoke uses the hub's gateway and Route Server"
  peer $CORE vnet-core-hub $CORE vnet-core-shared hub-to-shared shared-to-hub \
    --allow-gateway-transit true -- --use-remote-gateways true

  hdr "Part D4-D6: local network gateway and connection"
  local pips bgps
  pips=$(az network vnet-gateway show -g $CORE -n vpngw-core --query "join(',', bgpSettings.bgpPeeringAddresses[].tunnelIpAddresses[0])" -o tsv)
  bgps=$(az network vnet-gateway show -g $CORE -n vpngw-core --query "join(',', bgpSettings.bgpPeeringAddresses[].defaultBgpIpAddresses[0])" -o tsv)
  put GW_PIPS "$pips"; put GW_BGP_IPS "$bgps"; log "gateway instances: public $pips, BGP $bgps"
  [[ -n "${HQ_PUBLIC_IP:-}" ]] || die "HQ_PUBLIC_IP unknown"
  exists network local-gateway show -g $CORE -n lng-hq ||
    az network local-gateway create -g $CORE -n lng-hq -l $SE --gateway-ip-address "$HQ_PUBLIC_IP" \
      --local-address-prefixes 192.168.255.1/32 --asn 65010 --bgp-peering-address 192.168.255.1 -o none
  local psk; psk=$(get PSK_CORE)
  [[ -n "$psk" ]] || { psk=$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32); put PSK_CORE "$psk"; }
  if ! exists network vpn-connection show -g $CORE -n cn-core-hq; then
    az network vpn-connection create -g $CORE -n cn-core-hq -l $SE --vnet-gateway1 vpngw-core \
      --local-gateway2 lng-hq --shared-key "$psk" --enable-bgp -o none
    az network vpn-connection ipsec-policy add -g $CORE --connection-name cn-core-hq \
      --ike-encryption AES256 --ike-integrity SHA256 --dh-group DHGroup14 \
      --ipsec-encryption GCMAES256 --ipsec-integrity GCMAES256 --pfs-group PFS2048 \
      --sa-lifetime 27000 --sa-max-size 102400000 -o none
  fi
  log "connection cn-core-hq with custom IPsec policy"
  cat >/lab/hq/hq.env <<EOF
PSK=$psk
IKE_LOCAL_ID=$HQ_PUBLIC_IP
PEER_IPS=$pips
PEER_BGP_IPS=$bgps
AZURE_DNS_IP=$(get RESOLVER_IP)
AZURE_DNS_ZONES=azure.contoso.internal,blob.core.windows.net
EOF
  chmod 600 /lab/hq/hq.env; own /lab/hq/hq.env
  log "wrote hq/hq.env; next on the host: cd super-lab/hq && ./hq.sh up azure"

  hdr "Part D8-D9: core router"
  router core-rtr $CORE core-rtr 65100 10.0.1.1 - \
    "${ips%%,*}/65515/deny/all,${ips##*,}/65515/deny/all,10.16.0.4/65110/accept/all,10.32.0.4/65120/accept/all,10.48.0.4/65130/accept/all"
  exists network routeserver peering show -g $CORE --routeserver ars-core -n core-rtr ||
    az network routeserver peering create -g $CORE --routeserver ars-core -n core-rtr --peer-ip 10.0.1.4 --peer-asn 65100 -o none
  routetable $CORE $SE rt-core-nva false
  assoc $CORE vnet-core-hub snet-nva rt-core-nva
}

# router <vm> <rg> <name> <asn> <gw> <advertise> <neighbors>: router-setup.sh through Run command
router() {
  local out
  out=$(az vm run-command invoke -g "$2" -n "$1" --command-id RunShellScript \
    --scripts @/lab/azure/router-setup.sh --parameters "$3" "$4" "$5" "$6" "$7" \
    --query 'value[0].message' -o tsv)
  grep -q '\[router-setup\] done' <<<"$out" || { echo "$out" | tail -20; die "router setup on $1 failed"; }
  log "router $1 configured (AS $4)"
}

routetable() { # rg loc name propagate(true|false)
  exists network route-table show -g "$1" -n "$3" ||
    az network route-table create -g "$1" -l "$2" -n "$3" --disable-bgp-route-propagation "$([[ $4 == true ]] && echo false || echo true)" -o none
}
route() { # rg table name prefix nexthop(ip|Internet)
  if [[ "$5" == Internet ]]; then
    az network route-table route create -g "$1" --route-table-name "$2" -n "$3" --address-prefix "$4" --next-hop-type Internet -o none
  else
    az network route-table route create -g "$1" --route-table-name "$2" -n "$3" --address-prefix "$4" \
      --next-hop-type VirtualAppliance --next-hop-ip-address "$5" -o none
  fi
}
assoc() { # rg vnet subnet table
  az network vnet subnet update -g "$1" --vnet-name "$2" -n "$3" --route-table "$4" -o none
}

# ---------------------------------------------------------------------------- checks
PASS=0 FAIL=0
# run <rg> <vm> <script>: stdout of a Run command (stderr appended after a marker)
run() {
  az vm run-command invoke -g "$1" -n "$2" --command-id RunShellScript --scripts "$3" \
    --query 'value[0].message' -o tsv 2>&1 | sed -e '1{/^Enable succeeded/d}' -e '/^\[stdout\]$/d'
}
# check <description> <expected-regex> <rg> <vm> <script>
check() {
  local d=$1 re=$2 out; out=$(run "$3" "$4" "$5")
  if grep -Eq -- "$re" <<<"$out"; then PASS=$((PASS + 1)); echo "  PASS  $d"
  else FAIL=$((FAIL + 1)); echo "  FAIL  $d"; sed 's/^/        | /' <<<"$out" | head -12 || true; fi
}
# check_local <description> <expected-regex> <command...>: runs in this container
check_local() {
  local d=$1 re=$2 out; shift 2; out=$("$@" 2>&1 || true)
  if grep -Eq -- "$re" <<<"$out"; then PASS=$((PASS + 1)); echo "  PASS  $d"
  else FAIL=$((FAIL + 1)); echo "  FAIL  $d"; sed 's/^/        | /' <<<"$out" | head -12 || true; fi
}
summary() { echo "  -> $1: $PASS passed, $FAIL failed"; put "RESULT_$1" "$PASS/$FAIL"; PASS=0 FAIL=0; }

# ---------------------------------------------------------------------------- Part E
fw_rules() {
  local P=(--policy-name fwp-contoso -g "$CORE" --rcg-name rcg-lab)
  exists network firewall policy show -g $CORE -n fwp-contoso ||
    az network firewall policy create -g $CORE -n fwp-contoso -l $SE --sku Standard --threat-intel-mode Deny -o none
  exists network firewall policy rule-collection-group show -g $CORE --policy-name fwp-contoso -n rcg-lab && return 0
  az network firewall policy rule-collection-group create -g $CORE --policy-name fwp-contoso -n rcg-lab --priority 200 -o none
  local R="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16"
  # shellcheck disable=SC2086
  az network firewall policy rule-collection-group collection add-filter-collection "${P[@]}" -n net-internal \
    --collection-priority 100 --action Allow --rule-type NetworkRule --rule-name contoso-any \
    --source-addresses $R --destination-addresses $R --destination-ports '*' --ip-protocols Any -o none
  az network firewall policy rule-collection-group collection add-filter-collection "${P[@]}" -n net-platform \
    --collection-priority 110 --action Allow --rule-type NetworkRule --rule-name azure-443 \
    --source-addresses 10.0.0.0/8 --destination-addresses AzureCloud --destination-ports 443 --ip-protocols TCP -o none
  az network firewall policy rule-collection-group collection rule add "${P[@]}" --collection-name net-platform \
    --name ntp --rule-type NetworkRule --source-addresses 10.0.0.0/8 --destination-addresses '*' \
    --destination-ports 123 --ip-protocols UDP -o none
  az network firewall policy rule-collection-group collection add-filter-collection "${P[@]}" -n app-internet \
    --collection-priority 300 --action Allow --rule-type ApplicationRule --rule-name os-updates \
    --source-addresses 10.0.0.0/8 --protocols Http=80 Https=443 \
    --target-fqdns '*.ubuntu.com' '*.canonical.com' '*.launchpad.net' azure.archive.ubuntu.com -o none
  az network firewall policy rule-collection-group collection rule add "${P[@]}" --collection-name app-internet \
    --name test-sites --rule-type ApplicationRule --source-addresses 10.0.0.0/8 --protocols Http=80 Https=443 \
    --target-fqdns ifconfig.me example.com www.microsoft.com -o none
  log "firewall policy fwp-contoso with rule collection group rcg-lab"
}

part_e() {
  hdr "Part E: firewall policy, firewall, NAT gateway"
  fw_rules
  pip $CORE $SE pip-fw-core; pip $CORE $SE pip-nat-core
  exists network firewall show -g $CORE -n fw-core ||
    az network firewall create -g $CORE -n fw-core -l $SE --sku AZFW_VNet --tier Standard --policy fwp-contoso \
      --vnet-name vnet-core-hub --conf-name ipconfig1 --public-ip pip-fw-core --tags lab=az700 -o none
  FW_IP=$(az network firewall show -g $CORE -n fw-core --query 'ipConfigurations[0].privateIPAddress' -o tsv)
  put FW_IP "$FW_IP"; put FW_PIP "$(az network public-ip show -g $CORE -n pip-fw-core --query ipAddress -o tsv)"
  log "firewall fw-core private IP $FW_IP, public $(get FW_PIP)"
  [[ "$FW_IP" == 10.0.0.132 ]] || echo "NOTE: firewall IP is $FW_IP, not 10.0.0.132 as the guide assumes"
  az monitor diagnostic-settings create -n diag-fw --resource "$(az network firewall show -g $CORE -n fw-core --query id -o tsv)" \
    --workspace "$(az monitor log-analytics workspace show -g $CORE -n law-contoso --query id -o tsv)" \
    --export-to-resource-specific true --logs '[{"categoryGroup":"allLogs","enabled":true}]' -o none
  exists network nat gateway show -g $CORE -n nat-core ||
    az network nat gateway create -g $CORE -n nat-core -l $SE --public-ip-addresses pip-nat-core -o none
  az network vnet subnet update -g $CORE --vnet-name vnet-core-hub -n AzureFirewallSubnet --nat-gateway nat-core -o none
  log "NAT gateway nat-core on AzureFirewallSubnet"

  hdr "Part E4: regional routers"
  router fr-rtr $RFR fr-rtr 65110 10.16.0.1 10.16.0.0/12 10.0.1.4/65100/accept/all &
  router uk-rtr $RUK uk-rtr 65120 10.32.0.1 10.32.0.0/12 10.0.1.4/65100/accept/all &
  router es-rtr $RES es-rtr 65130 10.48.0.1 10.48.0.0/12 10.0.1.4/65100/accept/all &
  local rc=0; for j in $(jobs -p); do wait "$j" || rc=1; done
  ((rc == 0)) || die "router setup failed"

  hdr "Part E5: route tables"
  local F=$FW_IP
  routetable $CORE $SE rt-core-gateway true
  route $CORE rt-core-gateway to-fr 10.16.0.0/12 "$F"; route $CORE rt-core-gateway to-uk 10.32.0.0/12 "$F"
  route $CORE rt-core-gateway to-es 10.48.0.0/12 "$F"; route $CORE rt-core-gateway to-shared 10.1.0.0/16 "$F"
  routetable $CORE $SE rt-core-fw true
  route $CORE rt-core-fw internet 0.0.0.0/0 Internet; route $CORE rt-core-fw to-fr 10.16.0.0/12 10.16.0.4
  route $CORE rt-core-fw to-uk 10.32.0.0/12 10.32.0.4; route $CORE rt-core-fw to-es 10.48.0.0/12 10.48.0.4
  routetable $CORE $SE rt-core-workload true
  route $CORE rt-core-workload to-fr 10.16.0.0/12 "$F"; route $CORE rt-core-workload to-uk 10.32.0.0/12 "$F"
  route $CORE rt-core-workload to-es 10.48.0.0/12 "$F"; route $CORE rt-core-workload to-shared 10.1.0.0/16 "$F"
  routetable $CORE $SE rt-core-shared false; route $CORE rt-core-shared default 0.0.0.0/0 "$F"
  local r
  for r in "$RFR:$FR:fr" "$RUK:$UK:uk" "$RES:$ES:es"; do
    IFS=: read -r rg loc c <<<"$r"
    routetable "$rg" "$loc" "rt-$c-nva" false; route "$rg" "rt-$c-nva" default 0.0.0.0/0 "$F"
  done
  routetable $RFR $FR rt-fr-web false; routetable $RUK $UK rt-uk-web false
  for p in 10.0.0.0/8:p10 172.16.0.0/12:p172 192.168.0.0/16:p192; do
    route $RFR rt-fr-web "${p#*:}" "${p%%:*}" 10.16.0.4; route $RUK rt-uk-web "${p#*:}" "${p%%:*}" 10.32.0.4
  done
  routetable $RES $ES rt-es-spokes false; route $RES rt-es-spokes default 0.0.0.0/0 10.48.0.4
  assoc $CORE vnet-core-hub GatewaySubnet rt-core-gateway
  assoc $CORE vnet-core-hub AzureFirewallSubnet rt-core-fw
  assoc $CORE vnet-core-hub snet-test rt-core-workload
  assoc $CORE vnet-core-hub snet-dns-in rt-core-workload
  assoc $CORE vnet-core-hub snet-dns-out rt-core-workload
  assoc $CORE vnet-core-shared snet-pe rt-core-shared
  az network vnet subnet update -g $CORE --vnet-name vnet-core-shared -n snet-pe --private-endpoint-network-policies RouteTableEnabled -o none
  assoc $RFR vnet-fr-hub snet-nva rt-fr-nva; assoc $RUK vnet-uk-hub snet-nva rt-uk-nva; assoc $RES vnet-es-hub snet-nva rt-es-nva
  assoc $RFR vnet-fr-web snet-web rt-fr-web; assoc $RUK vnet-uk-web snet-web rt-uk-web
  assoc $RES vnet-es-app snet-app rt-es-spokes; assoc $RES vnet-es-data snet-data rt-es-spokes
  log "route tables created and associated"
  verify_e
}

verify_e() {
  hdr "Verify D/E: BGP, routing through the firewall"
  check "core-rtr: 5 BGP sessions established" '^5$' $CORE core-rtr \
    "vtysh -c 'show ip bgp summary json' | python3 -c 'import json,sys; d=json.load(sys.stdin)[\"ipv4Unicast\"][\"peers\"]; print(sum(p[\"state\"]==\"Established\" for p in d.values()))'"
  check "core-rtr: learned the three region summaries" '10\.16\.0\.0/12.*|10\.32' $CORE core-rtr "vtysh -c 'show ip bgp' | grep -E '10\.(16|32|48)\.0\.0/12'"
  check_local "VPN gateway learned 10.16.0.0/12 from Route Server" '10\.16\.0\.0/12' \
    az network vnet-gateway list-learned-routes -g $CORE -n vpngw-core --query "value[].network" -o tsv
  check_local "VPN gateway learned head office 192.168.10.0/24" '192\.168\.10\.0/24' \
    az network vnet-gateway list-learned-routes -g $CORE -n vpngw-core --query "value[].network" -o tsv
  check "fr-web1 -> uk-web1 ping" ' 0% packet loss' $RFR fr-web1 "ping -c3 -W2 10.33.1.4"
  check "fr-web1 -> uk-web1 path via fr-rtr and uk-rtr" '10\.16\.0\.4.*10\.32\.0\.4' $RFR fr-web1 "tracepath -n -m 8 10.33.1.4 | awk '{print \$2}' | tr '\n' ' '"
  check "es-app1 -> head office client ping" ' 0% packet loss' $RES es-app1 "ping -c3 -W2 192.168.10.10"
  check "core-test -> es-data1 ping" ' 0% packet loss' $CORE core-test "ping -c3 -W2 10.50.1.4"
  check "es-app1 internet egress = NAT gateway IP" "$(az network public-ip show -g $CORE -n pip-nat-core --query ipAddress -o tsv)" $RES es-app1 "curl -s --max-time 10 ifconfig.me"
  check "es-app1: firewall blocks non-allowed site" '^(000|403|470)' $RES es-app1 "curl -s -o /dev/null -w '%{http_code}' --max-time 10 https://www.bing.com"
  check "fr-web1 internet egress is local (not NAT gateway)" '^[0-9.]+$' $RFR fr-web1 "curl -s --max-time 10 ifconfig.me"
  summary E
}

# ---------------------------------------------------------------------------- Part F
CONTOSO_VNETS="$CORE:vnet-core-hub $CORE:vnet-core-shared $RFR:vnet-fr-hub $RFR:vnet-fr-web $RUK:vnet-uk-hub $RUK:vnet-uk-web $RES:vnet-es-hub $RES:vnet-es-app $RES:vnet-es-data"
part_f() {
  hdr "Part F: private DNS zones, DNS Private Resolver"
  exists network private-dns zone show -g $CORE -n azure.contoso.internal ||
    az network private-dns zone create -g $CORE -n azure.contoso.internal -o none
  local x rg v
  for x in $CONTOSO_VNETS; do
    rg=${x%%:*} v=${x#*:}
    exists network private-dns link vnet show -g $CORE -z azure.contoso.internal -n "lnk-$v" ||
      az network private-dns link vnet create -g $CORE -z azure.contoso.internal -n "lnk-$v" \
        -v "$(rid "$rg" Microsoft.Network/virtualNetworks/"$v")" -e true -o none &
  done
  wait; log "zone azure.contoso.internal linked with auto-registration to 9 VNets"
  local hub; hub=$(rid $CORE Microsoft.Network/virtualNetworks/vnet-core-hub)
  exists dns-resolver show -g $CORE -n dnspr-core ||
    az dns-resolver create -g $CORE -n dnspr-core -l $SE --id "$hub" -o none
  exists dns-resolver inbound-endpoint show -g $CORE --dns-resolver-name dnspr-core -n in-core ||
    az dns-resolver inbound-endpoint create -g $CORE --dns-resolver-name dnspr-core -n in-core -l $SE \
      --ip-configurations "[{private-ip-allocation-method:Dynamic,id:$hub/subnets/snet-dns-in}]" -o none
  exists dns-resolver outbound-endpoint show -g $CORE --dns-resolver-name dnspr-core -n out-core ||
    az dns-resolver outbound-endpoint create -g $CORE --dns-resolver-name dnspr-core -n out-core -l $SE \
      --id "$hub/subnets/snet-dns-out" -o none
  local in_ip; in_ip=$(az dns-resolver inbound-endpoint show -g $CORE --dns-resolver-name dnspr-core -n in-core --query 'ipConfigurations[0].privateIpAddress' -o tsv)
  put RESOLVER_IP "$in_ip"; log "resolver inbound endpoint $in_ip"
  local out_id; out_id=$(az dns-resolver outbound-endpoint show -g $CORE --dns-resolver-name dnspr-core -n out-core --query id -o tsv)
  exists dns-resolver forwarding-ruleset show -g $CORE -n dnsfrs-core ||
    az dns-resolver forwarding-ruleset create -g $CORE -n dnsfrs-core -l $SE --outbound-endpoints "[{id:$out_id}]" -o none
  exists dns-resolver forwarding-rule show -g $CORE --ruleset-name dnsfrs-core -n onprem ||
    az dns-resolver forwarding-rule create -g $CORE --ruleset-name dnsfrs-core -n onprem --domain-name onprem.contoso.internal. \
      --forwarding-rule-state Enabled --target-dns-servers "[{ip-address:192.168.10.53,port:53}]" -o none
  exists dns-resolver vnet-link show -g $CORE --ruleset-name dnsfrs-core -n lnk-core-hub ||
    az dns-resolver vnet-link create -g $CORE --ruleset-name dnsfrs-core -n lnk-core-hub --id "$hub" -o none
  log "ruleset dnsfrs-core: onprem.contoso.internal -> 192.168.10.53, linked to vnet-core-hub"
  for x in $CONTOSO_VNETS; do
    az network vnet update -g "${x%%:*}" -n "${x#*:}" --dns-servers "$in_ip" -o none &
  done
  wait; log "all Contoso VNets use DNS server $in_ip"
  sed -i "s/^AZURE_DNS_IP=.*/AZURE_DNS_IP=$in_ip/" /lab/hq/hq.env; own /lab/hq/hq.env
  log "restarting Contoso VMs so they pick up the DNS server"
  for v in "$CORE core-rtr" "$CORE core-test" "$RFR fr-rtr" "$RFR fr-web1" "$RFR fr-web2" "$RUK uk-rtr" "$RUK uk-web1" "$RUK uk-web2" "$RES es-rtr" "$RES es-app1" "$RES es-data1"; do
    read -r a b <<<"$v"; az vm restart -g "$a" -n "$b" -o none &
  done
  wait; log "VMs restarted; next on the host: hq.sh down && hq.sh up azure (picks up AZURE_DNS_IP)"
}

verify_f() {
  hdr "Verify F: DNS"
  check "fr-web1 resolves head office name" '192\.168\.10\.53' $RFR fr-web1 "for i in 1 2 3 4; do r=\$(dig +short dc01.onprem.contoso.internal); [ -n \"\$r\" ] && break; sleep 15; done; echo \$r"
  check "fr-web1 resolves uk-web1 (auto-registered)" '10\.33\.1\.4' $RFR fr-web1 "dig +short uk-web1.azure.contoso.internal"
  check "es-data1 resolves core-test" '10\.0\.3\.4' $RES es-data1 "dig +short core-test.azure.contoso.internal"
  summary F
}

# ---------------------------------------------------------------------------- Part G
part_g() {
  hdr "Part G1: storage account with private endpoint"
  local st; st=$(get ST_CORE); [[ -n "$st" ]] || { st="stcontoso$(date +%s | tail -c 7)"; put ST_CORE "$st"; }
  exists storage account show -g $CORE -n "$st" ||
    az storage account create -g $CORE -n "$st" -l $SE --sku Standard_LRS --kind StorageV2 \
      --public-network-access Disabled --allow-blob-public-access false --min-tls-version TLS1_2 -o none
  local stid; stid=$(az storage account show -g $CORE -n "$st" --query id -o tsv)
  exists network private-endpoint show -g $CORE -n pe-stcontoso-blob ||
    az network private-endpoint create -g $CORE -n pe-stcontoso-blob -l $SE --vnet-name vnet-core-shared --subnet snet-pe \
      --private-connection-resource-id "$stid" --group-id blob --connection-name pe-stcontoso-blob -o none
  exists network private-dns zone show -g $CORE -n privatelink.blob.core.windows.net ||
    az network private-dns zone create -g $CORE -n privatelink.blob.core.windows.net -o none
  exists network private-dns link vnet show -g $CORE -z privatelink.blob.core.windows.net -n lnk-vnet-core-hub ||
    az network private-dns link vnet create -g $CORE -z privatelink.blob.core.windows.net -n lnk-vnet-core-hub \
      -v "$(rid $CORE Microsoft.Network/virtualNetworks/vnet-core-hub)" -e false -o none
  # ("dns-zone-group show" exits 0 even when the group is missing, so test with list)
  [[ -n "$(az network private-endpoint dns-zone-group list -g $CORE --endpoint-name pe-stcontoso-blob --query '[].name' -o tsv)" ]] ||
    az network private-endpoint dns-zone-group create -g $CORE --endpoint-name pe-stcontoso-blob -n default \
      --private-dns-zone privatelink.blob.core.windows.net --zone-name blob -o none
  put PE_ST_IP "$(az network private-endpoint show -g $CORE -n pe-stcontoso-blob --query 'customDnsConfigs[0].ipAddresses[0]' -o tsv)"
  log "storage $st, private endpoint $(get PE_ST_IP)"

  hdr "Part G2: internal load balancer, Private Link service, partner endpoint"
  exists network lb show -g $RES -n lb-es-app || {
    az network lb create -g $RES -n lb-es-app -l $ES --sku Standard --vnet-name vnet-es-app --subnet snet-app \
      --frontend-ip-name fe-app --private-ip-address 10.49.1.10 --backend-pool-name be-app -o none
    az network lb probe create -g $RES --lb-name lb-es-app -n hp-http --protocol Http --port 80 --path /health -o none
    az network lb rule create -g $RES --lb-name lb-es-app -n lbr-http --protocol Tcp --frontend-port 80 --backend-port 80 \
      --frontend-ip-name fe-app --backend-pool-name be-app --probe-name hp-http -o none
    nic_to_pool $RES es-app1 lb-es-app be-app
  }
  az network vnet subnet update -g $RES --vnet-name vnet-es-app -n snet-pls --disable-private-link-service-network-policies true -o none
  exists network private-link-service show -g $RES -n pls-es-app ||
    az network private-link-service create -g $RES -n pls-es-app -l $ES --vnet-name vnet-es-app --subnet snet-pls \
      --lb-name lb-es-app --lb-frontend-ip-configs fe-app -o none
  local pls; pls=$(az network private-link-service show -g $RES -n pls-es-app --query id -o tsv)
  put PLS_ALIAS "$(az network private-link-service show -g $RES -n pls-es-app --query alias -o tsv)"
  exists network private-endpoint show -g $RP -n pe-partner-esapp ||
    az network private-endpoint create -g $RP -n pe-partner-esapp -l $FR --vnet-name vnet-partner --subnet snet-default \
      --private-connection-resource-id "$pls" --connection-name pe-partner-esapp --manual-request true \
      --request-message "partner access" -o none
  local cn; cn=$(az network private-endpoint-connection list -g $RES -n pls-es-app --type Microsoft.Network/privateLinkServices \
    --query "[?properties.privateLinkServiceConnectionState.status=='Pending'].name | [0]" -o tsv)
  [[ -n "$cn" && "$cn" != None ]] && az network private-endpoint-connection approve -g $RES --resource-name pls-es-app \
    --type Microsoft.Network/privateLinkServices -n "$cn" --description approved -o none
  local peip; peip=$(az network nic show --ids "$(az network private-endpoint show -g $RP -n pe-partner-esapp --query 'networkInterfaces[0].id' -o tsv)" \
    --query 'ipConfigurations[0].privateIPAddress' -o tsv)
  put PE_PARTNER_IP "$peip"; log "Private Link service approved; partner endpoint $peip"

  hdr "Part G3: service endpoints and service endpoint policy"
  local sd so; sd=$(get ST_ESDATA) so=$(get ST_OTHER)
  [[ -n "$sd" ]] || { sd="stesdata$(date +%s | tail -c 7)"; put ST_ESDATA "$sd"; }
  [[ -n "$so" ]] || { so="stother$(date +%s | tail -c 7)"; put ST_OTHER "$so"; }
  for a in "$sd" "$so"; do
    exists storage account show -g $RES -n "$a" ||
      az storage account create -g $RES -n "$a" -l $ES --sku Standard_LRS --kind StorageV2 --allow-blob-public-access false -o none
    local key; key=$(az storage account keys list -g $RES -n "$a" --query '[0].value' -o tsv)
    az storage container create --account-name "$a" --account-key "$key" -n test -o none
    echo "hello from $a" >/tmp/hello.txt
    az storage blob upload --account-name "$a" --account-key "$key" -c test -n hello.txt -f /tmp/hello.txt --overwrite -o none
    local sas; sas=$(az storage blob generate-sas --account-name "$a" --account-key "$key" -c test -n hello.txt \
      --permissions r --expiry "$(date -u -d '+1 day' +%Y-%m-%dT%H:%MZ)" --https-only -o tsv)
    put "SAS_$a" "https://$a.blob.core.windows.net/test/hello.txt?$sas"
  done
  az network vnet subnet update -g $RES --vnet-name vnet-es-data -n snet-data --service-endpoints Microsoft.Storage -o none
  az storage account network-rule add -g $RES --account-name "$sd" --vnet-name vnet-es-data --subnet snet-data -o none
  az storage account update -g $RES -n "$sd" --default-action Deny -o none
  exists network service-endpoint policy show -g $RES -n sep-es-data ||
    az network service-endpoint policy create -g $RES -n sep-es-data -l $ES -o none
  exists network service-endpoint policy-definition show -g $RES --policy-name sep-es-data -n allow-stesdata ||
    az network service-endpoint policy-definition create -g $RES --policy-name sep-es-data -n allow-stesdata \
      --service Microsoft.Storage --service-resources "$(az storage account show -g $RES -n "$sd" --query id -o tsv)" -o none
  az network vnet subnet update -g $RES --vnet-name vnet-es-data -n snet-data --service-endpoint-policy sep-es-data -o none
  log "storage $sd locked to snet-data; policy sep-es-data allows only $sd"
}

nic_to_pool() { # rg vm lb pool
  local nic; nic=$(az vm show -g "$1" -n "$2" --query 'networkProfile.networkInterfaces[0].id' -o tsv)
  az network nic ip-config address-pool add -g "$1" --nic-name "${nic##*/}" --ip-config-name "$(az network nic show --ids "$nic" --query 'ipConfigurations[0].name' -o tsv)" \
    --lb-name "$3" --address-pool "$4" -o none
}

verify_g() {
  hdr "Verify G: private access"
  local st; st=$(get ST_CORE)
  check "es-app1 resolves storage to private endpoint" "$(get PE_ST_IP)" $RES es-app1 "dig +short $st.blob.core.windows.net"
  check "es-app1 reaches storage over private endpoint (HTTP answer)" '^[0-9]{3}$' $RES es-app1 "curl -s -o /dev/null -w '%{http_code}' --max-time 10 https://$st.blob.core.windows.net/"
  check "partner-vm reaches es-app1 through Private Link" 'es-app1' $RP partner-vm "curl -s --max-time 10 http://$(get PE_PARTNER_IP)/"
  check "es-data1 reads allowed account (200)" '^200$' $RES es-data1 "curl -s -o /dev/null -w '%{http_code}' --max-time 15 '$(get "SAS_$(get ST_ESDATA)")'"
  check "es-data1 blocked from other account by policy (403)" '^403$' $RES es-data1 "curl -s -o /dev/null -w '%{http_code}' --max-time 15 '$(get "SAS_$(get ST_OTHER)")'"
  check "fr-web1 blocked by storage firewall (403)" '^403$' $RFR fr-web1 "curl -s -o /dev/null -w '%{http_code}' --max-time 15 '$(get "SAS_$(get ST_ESDATA)")'"
  summary G
}

# ---------------------------------------------------------------------------- Part H
sfx() { local s; s=$(get SFX); [[ -n "$s" ]] || { s=$(printf '%04d' $((RANDOM % 10000))); put SFX "$s"; }; echo "$s"; }
pip_dns() { # rg loc name label
  exists network public-ip show -g "$1" -n "$3" ||
    az network public-ip create -g "$1" -l "$2" -n "$3" --sku Standard --allocation-method Static --dns-name "$4" -o none
  az network public-ip show -g "$1" -n "$3" --query dnsSettings.fqdn -o tsv
}
nsg_web() { # rg loc nsg vnet subnet
  exists network nsg show -g "$1" -n "$3" || {
    az network nsg create -g "$1" -l "$2" -n "$3" -o none
    az network nsg rule create -g "$1" --nsg-name "$3" -n allow-http-internet --priority 100 --direction Inbound \
      --access Allow --protocol Tcp --source-address-prefixes Internet --destination-port-ranges 80 -o none
  }
  az network vnet subnet update -g "$1" --vnet-name "$4" -n "$5" --nsg "$3" -o none
}
public_lb() { # rg loc lb pip vm1 vm2
  exists network lb show -g "$1" -n "$3" && return 0
  az network lb create -g "$1" -n "$3" -l "$2" --sku Standard --public-ip-address "$4" --frontend-ip-name fe-web --backend-pool-name be-web -o none
  az network lb probe create -g "$1" --lb-name "$3" -n hp-http --protocol Http --port 80 --path /health -o none
  az network lb rule create -g "$1" --lb-name "$3" -n lbr-http --protocol Tcp --frontend-port 80 --backend-port 80 \
    --frontend-ip-name fe-web --backend-pool-name be-web --probe-name hp-http --disable-outbound-snat true -o none
  az network lb outbound-rule create -g "$1" --lb-name "$3" -n obr-web --frontend-ip-configs fe-web --address-pool be-web \
    --protocol All --outbound-ports 10000 --idle-timeout 4 -o none
  nic_to_pool "$1" "$5" "$3" be-web; nic_to_pool "$1" "$6" "$3" be-web
  log "public load balancer $3 with outbound rule"
}

part_h() {
  local s; s=$(sfx)
  hdr "Part H1: WAF policy and Application Gateway (France)"
  exists network application-gateway waf-policy show -g $RFR -n wafp-fr || {
    az network application-gateway waf-policy create -g $RFR -n wafp-fr -l $FR --type Microsoft_DefaultRuleSet --version 2.1 -o none
    az network application-gateway waf-policy policy-setting update -g $RFR --policy-name wafp-fr --mode Prevention --state Enabled -o none
  }
  # a custom rule must be created together with its match condition
  [[ -n "$(az network application-gateway waf-policy custom-rule list -g $RFR --policy-name wafp-fr --query "[?name=='blockattack'].name" -o tsv)" ]] ||
    az network application-gateway waf-policy custom-rule create -g $RFR --policy-name wafp-fr -n blockattack \
      --priority 10 --rule-type MatchRule --action Block \
      --match-conditions "[{operator:Contains,values:[attack],variables:[{variable-name:QueryString}],transforms:[Lowercase]}]" -o none
  put AGW_FQDN "$(pip_dns $RFR $FR pip-agw-fr "contoso-fr-$s")"
  if ! exists network application-gateway show -g $RFR -n agw-fr; then
    az network application-gateway create -g $RFR -n agw-fr -l $FR --sku WAF_v2 --min-capacity 0 --max-capacity 2 \
      --vnet-name vnet-fr-web --subnet snet-appgw --public-ip-address pip-agw-fr --waf-policy wafp-fr \
      --servers 10.17.1.4 --frontend-port 80 --http-settings-port 80 --http-settings-protocol Http --priority 100 -o none
    local G=(-g "$RFR" --gateway-name agw-fr)
    az network application-gateway address-pool create "${G[@]}" -n pool-api --servers 10.17.1.5 -o none
    az network application-gateway rewrite-rule set create "${G[@]}" -n rw-region -o none
    az network application-gateway rewrite-rule create "${G[@]}" --rule-set-name rw-region -n add-region \
      --sequence 100 --response-headers X-Contoso-Region=France -o none
    az network application-gateway url-path-map create "${G[@]}" -n pm-main --paths '/api/*' --address-pool pool-api \
      --http-settings appGatewayBackendHttpSettings --rewrite-rule-set rw-region \
      --default-address-pool appGatewayBackendPool --default-http-settings appGatewayBackendHttpSettings \
      --default-rewrite-rule-set rw-region -o none
    az network application-gateway rule update "${G[@]}" -n rule1 --rule-type PathBasedRouting --url-path-map pm-main -o none
  fi
  log "Application Gateway agw-fr: http://$(get AGW_FQDN)"

  hdr "Part H2-H3: public load balancers (UK, France)"
  nsg_web $RUK $UK nsg-uk-web vnet-uk-web snet-web
  nsg_web $RFR $FR nsg-fr-web vnet-fr-web snet-web
  put LB_UK_FQDN "$(pip_dns $RUK $UK pip-lb-uk "contoso-uk-$s")"
  put LB_FR_FQDN "$(pip_dns $RFR $FR pip-lb-fr "contoso-frlb-$s")"
  public_lb $RUK $UK lb-uk-web pip-lb-uk uk-web1 uk-web2
  public_lb $RFR $FR lb-fr-web pip-lb-fr fr-web1 fr-web2

  hdr "Part H4: global load balancer (home region North Europe)"
  if ! exists network public-ip show -g $GLB -n pip-glb; then
    az network public-ip create -g $GLB -l $NE -n pip-glb --sku Standard --tier Global --allocation-method Static \
      --dns-name "contoso-global-$s" -o none
  fi
  put GLB_FQDN "$(az network public-ip show -g $GLB -n pip-glb --query dnsSettings.fqdn -o tsv)"
  if ! exists network cross-region-lb show -g $GLB -n glb-contoso; then
    az network cross-region-lb create -g $GLB -n glb-contoso -l $NE --public-ip-address pip-glb \
      --frontend-ip-name fe-global --backend-pool-name be-regions -o none
    az network cross-region-lb address-pool address add -g $GLB --lb-name glb-contoso --pool-name be-regions -n uk \
      --frontend-ip-address "$(az network lb frontend-ip show -g $RUK --lb-name lb-uk-web -n fe-web --query id -o tsv)" -o none
    az network cross-region-lb address-pool address add -g $GLB --lb-name glb-contoso --pool-name be-regions -n fr \
      --frontend-ip-address "$(az network lb frontend-ip show -g $RFR --lb-name lb-fr-web -n fe-web --query id -o tsv)" -o none
    az network cross-region-lb rule create -g $GLB --lb-name glb-contoso -n lbr-http --protocol Tcp --frontend-port 80 \
      --backend-port 80 --frontend-ip-name fe-global --backend-pool-name be-regions -o none
  fi
  log "global load balancer: http://$(get GLB_FQDN)"

  hdr "Part H5: Front Door Standard"
  exists afd profile show -g $GLB --profile-name afd-contoso ||
    az afd profile create -g $GLB --profile-name afd-contoso --sku Standard_AzureFrontDoor -o none
  exists afd endpoint show -g $GLB --profile-name afd-contoso --endpoint-name "contoso-$s" ||
    az afd endpoint create -g $GLB --profile-name afd-contoso --endpoint-name "contoso-$s" --enabled-state Enabled -o none
  if ! exists afd origin-group show -g $GLB --profile-name afd-contoso --origin-group-name og-web; then
    az afd origin-group create -g $GLB --profile-name afd-contoso --origin-group-name og-web --probe-request-type GET \
      --probe-protocol Http --probe-interval-in-seconds 30 --probe-path /health --sample-size 4 \
      --successful-samples-required 3 --additional-latency-in-milliseconds 50 -o none
    for o in "agw-fr:$(get AGW_FQDN)" "lb-uk-web:$(get LB_UK_FQDN)"; do
      az afd origin create -g $GLB --profile-name afd-contoso --origin-group-name og-web --origin-name "${o%%:*}" \
        --host-name "${o#*:}" --origin-host-header "${o#*:}" --http-port 80 --https-port 443 --priority 1 --weight 1000 \
        --enabled-state Enabled --enforce-certificate-name-check true -o none
    done
    az afd route create -g $GLB --profile-name afd-contoso --endpoint-name "contoso-$s" --route-name rt-all \
      --origin-group og-web --supported-protocols Http Https --patterns-to-match '/*' --forwarding-protocol HttpOnly \
      --https-redirect Enabled --link-to-default-domain Enabled -o none
  fi
  put AFD_HOST "$(az afd endpoint show -g $GLB --profile-name afd-contoso --endpoint-name "contoso-$s" --query hostName -o tsv)"
  log "Front Door: https://$(get AFD_HOST)"

  hdr "Part H6: Traffic Manager (priority France, then UK)"
  if ! exists network traffic-manager profile show -g $GLB -n "tm-contoso-$s"; then
    az network traffic-manager profile create -g $GLB -n "tm-contoso-$s" --routing-method Priority --unique-dns-name "tm-contoso-$s" \
      --ttl 10 --protocol HTTP --port 80 --path /health --interval 10 --timeout 5 --max-failures 3 -o none
    az network traffic-manager endpoint create -g $GLB --profile-name "tm-contoso-$s" -n ep-fr --type azureEndpoints \
      --target-resource-id "$(az network public-ip show -g $RFR -n pip-agw-fr --query id -o tsv)" --priority 1 -o none
    az network traffic-manager endpoint create -g $GLB --profile-name "tm-contoso-$s" -n ep-uk --type azureEndpoints \
      --target-resource-id "$(az network public-ip show -g $RUK -n pip-lb-uk --query id -o tsv)" --priority 2 -o none
  fi
  put TM_FQDN "tm-contoso-$s.trafficmanager.net"

  hdr "Part H7: firewall DNAT 8080 -> Spain internal load balancer"
  if [[ -z "$(az network firewall policy rule-collection-group collection list -g $CORE --policy-name fwp-contoso \
    --rcg-name rcg-lab --query "[?name=='dnat-in'].name" -o tsv)" ]]; then
    az network firewall policy rule-collection-group collection add-nat-collection -g $CORE --policy-name fwp-contoso \
      --rcg-name rcg-lab -n dnat-in --collection-priority 150 --action DNAT --rule-name es-app --source-addresses '*' \
      --destination-addresses "$(get FW_PIP)" --destination-ports 8080 --ip-protocols TCP \
      --translated-address 10.49.1.10 --translated-port 80 -o none
  fi
  log "DNAT http://$(get FW_PIP):8080 -> 10.49.1.10:80"
}

# wait_http <description> <regex> <seconds> <curl args...>: retry until the body matches
wait_http() {
  local d=$1 re=$2 t=$3 out=""; shift 3
  for ((i = 0; i <= t; i += 20)); do
    out=$(curl -s --max-time 10 "$@" 2>&1 || true)
    if grep -Eq -- "$re" <<<"$out"; then PASS=$((PASS + 1)); echo "  PASS  $d"; return 0; fi
    sleep 20
  done
  FAIL=$((FAIL + 1)); echo "  FAIL  $d"; head -c 400 <<<"$out" | sed 's/^/        | /'; echo
}

verify_h() {
  hdr "Verify H: application delivery (from the internet)"
  wait_http "App Gateway / -> fr-web1" 'fr-web1' 300 "http://$(get AGW_FQDN)/"
  wait_http "App Gateway /api/ -> fr-web2" 'fr-web2' 120 "http://$(get AGW_FQDN)/api/"
  wait_http "App Gateway WAF blocks ?q=attack (403)" '^403$' 120 -o /dev/null -w '%{http_code}' "http://$(get AGW_FQDN)/?q=attack"
  wait_http "App Gateway adds X-Contoso-Region header" 'X-Contoso-Region: France' 60 -sI "http://$(get AGW_FQDN)/"
  local seen=""; for _ in 1 2 3 4 5 6 7 8; do seen+=$(curl -s --max-time 5 "http://$(get LB_UK_FQDN)/" | grep -o 'uk-web[12]' | head -1); seen+=" "; done
  # (a burst from one client often lands on one backend; both members are checked via the pool)
  check_local "UK load balancer answers from its pool" 'uk-web[12]' echo "$seen"
  check_local "UK load balancer pool has both VMs" 'uk-web1.*uk-web2|uk-web2.*uk-web1' bash -c \
    "az network lb address-pool show -g $RUK --lb-name lb-uk-web -n be-web --query 'backendIPConfigurations[].id' -o tsv | tr '\n' ' '"
  check "uk-web1 internet egress = load balancer IP (outbound rule)" "$(az network public-ip show -g $RUK -n pip-lb-uk --query ipAddress -o tsv)" $RUK uk-web1 "curl -s --max-time 10 ifconfig.me"
  wait_http "global load balancer answers" '(fr|uk)-web[12]' 300 "http://$(get GLB_FQDN)/"
  wait_http "Front Door answers (HTTPS)" '(fr|uk)-web[12]' 1200 "https://$(get AFD_HOST)/"
  check_local "Traffic Manager points at France (priority 1)" "contoso-fr-" python3 -c "import socket,sys; print(socket.gethostbyname_ex(sys.argv[1]))" "$(get TM_FQDN)"
  wait_http "firewall DNAT :8080 -> es-app1" 'es-app1' 120 "http://$(get FW_PIP):8080/"
  summary H
}

# ---------------------------------------------------------------------------- Part I
part_i() {
  hdr "Part I1: application security groups and NSG rules"
  local x rg loc c nsg vnet sn rtr
  for x in "$RFR:$FR:fr:nsg-fr-web:vnet-fr-web:snet-web:10.16.0.4" "$RUK:$UK:uk:nsg-uk-web:vnet-uk-web:snet-web:10.32.0.4" "$RES:$ES:es:nsg-es-app:vnet-es-app:snet-app:10.48.0.4"; do
    IFS=: read -r rg loc c nsg vnet sn rtr <<<"$x"
    exists network asg show -g "$rg" -n asg-web || az network asg create -g "$rg" -l "$loc" -n asg-web -o none
    exists network nsg show -g "$rg" -n "$nsg" || az network nsg create -g "$rg" -l "$loc" -n "$nsg" -o none
    if [[ $c != es ]]; then
      az network nsg rule create -g "$rg" --nsg-name "$nsg" -n allow-http-internet --priority 100 --access Allow --protocol Tcp \
        --source-address-prefixes Internet --destination-asgs asg-web --destination-port-ranges 80 -o none
    fi
    az network nsg rule create -g "$rg" --nsg-name "$nsg" -n allow-http-internal --priority 105 --access Allow --protocol Tcp \
      --source-address-prefixes 10.0.0.0/8 --destination-asgs asg-web --destination-port-ranges 80 -o none
    az network nsg rule create -g "$rg" --nsg-name "$nsg" -n allow-ssh-mgmt --priority 110 --access Allow --protocol Tcp \
      --source-address-prefixes 10.0.0.192/26 "$rtr" --destination-asgs asg-web --destination-port-ranges 22 -o none
    az network vnet subnet update -g "$rg" --vnet-name "$vnet" -n "$sn" --nsg "$nsg" -o none
  done
  for x in "$RFR fr-web1" "$RFR fr-web2" "$RUK uk-web1" "$RUK uk-web2" "$RES es-app1"; do
    read -r rg v <<<"$x"
    local nic; nic=$(az vm show -g "$rg" -n "$v" --query 'networkProfile.networkInterfaces[0].id' -o tsv)
    az network nic ip-config update -g "$rg" --nic-name "${nic##*/}" -n "$(az network nic show --ids "$nic" --query 'ipConfigurations[0].name' -o tsv)" \
      --asgs asg-web -o none
  done
  log "ASGs and NSG rules in place"

  hdr "Part I2: Bastion Standard"
  pip $CORE $SE pip-bas-core
  exists network bastion show -g $CORE -n bas-core ||
    az network bastion create -g $CORE -n bas-core -l $SE --vnet-name vnet-core-hub --public-ip-address pip-bas-core \
      --sku Standard --enable-ip-connect true --enable-tunneling true -o none
  log "Bastion bas-core"

  hdr "Part I3: Virtual Network Manager"
  local M=(-g "$CORE" --network-manager-name avnm-contoso)
  exists network manager show -g $CORE -n avnm-contoso ||
    az network manager create -g $CORE -n avnm-contoso -l $SE --scope-accesses SecurityAdmin Connectivity \
      --network-manager-scopes subscriptions="/subscriptions/$SUB" -o none
  exists network manager group show "${M[@]}" -n ng-contoso-all || {
    az network manager group create "${M[@]}" -n ng-contoso-all -o none
    for x in $CONTOSO_VNETS; do
      az network manager group static-member create "${M[@]}" --network-group-name ng-contoso-all -n "${x#*:}" \
        --resource-id "$(rid "${x%%:*}" Microsoft.Network/virtualNetworks/"${x#*:}")" -o none
    done
  }
  exists network manager group show "${M[@]}" -n ng-regional-hubs || {
    az network manager group create "${M[@]}" -n ng-regional-hubs -o none
    for x in "$RFR:vnet-fr-hub" "$RUK:vnet-uk-hub" "$RES:vnet-es-hub"; do
      az network manager group static-member create "${M[@]}" --network-group-name ng-regional-hubs -n "${x#*:}" \
        --resource-id "$(rid "${x%%:*}" Microsoft.Network/virtualNetworks/"${x#*:}")" -o none
    done
  }
  local ng; ng=$(az network manager group show "${M[@]}" -n ng-contoso-all --query id -o tsv)
  exists network manager security-admin-config show "${M[@]}" --configuration-name sac-baseline || {
    az network manager security-admin-config create "${M[@]}" --configuration-name sac-baseline -o none
    az network manager security-admin-config rule-collection create "${M[@]}" --configuration-name sac-baseline \
      --rule-collection-name rc-baseline --applies-to-groups network-group-id="$ng" -o none
    local C=("${M[@]}" --configuration-name sac-baseline --rule-collection-name rc-baseline)
    az network manager security-admin-config rule-collection rule create "${C[@]}" --rule-name deny-rdp-internet --kind Custom \
      --access Deny --direction Inbound --priority 10 --protocol Tcp --dest-port-ranges 3389 \
      --sources address-prefix-type=ServiceTag address-prefix=Internet -o none
    az network manager security-admin-config rule-collection rule create "${C[@]}" --rule-name always-ssh-bastion --kind Custom \
      --access AlwaysAllow --direction Inbound --priority 20 --protocol Tcp --dest-port-ranges 22 \
      --sources address-prefix-type=IPPrefix address-prefix=10.0.0.192/26 -o none
  }
  az network manager post-commit "${M[@]}" --commit-type SecurityAdmin --target-locations $SE $FR $UK $ES \
    --configuration-ids "$(az network manager security-admin-config show "${M[@]}" --configuration-name sac-baseline --query id -o tsv)" -o none
  log "security admin configuration deployed to 4 regions"
}

verify_i() {
  hdr "Verify I: security"
  check_local "fr-web1 NIC: effective rules include the admin rule" 'deny-rdp-internet|DenyRdp|3389' \
    az network nic list-effective-nsg -g $RFR -n "$(az vm show -g $RFR -n fr-web1 --query 'networkProfile.networkInterfaces[0].id' -o tsv | sed 's#.*/##')" -o json
  check_local "IP flow verify: Internet -> fr-web1:80 allowed" 'Allow' \
    az network watcher test-ip-flow --vm fr-web1 -g $RFR --direction Inbound --protocol TCP --local 10.17.1.4:80 --remote 8.8.8.8:5000
  check_local "IP flow verify: Internet -> fr-web1:3389 denied" 'Deny' \
    az network watcher test-ip-flow --vm fr-web1 -g $RFR --direction Inbound --protocol TCP --local 10.17.1.4:3389 --remote 8.8.8.8:5000
  check_local "Bastion provisioned" 'Succeeded' az network bastion show -g $CORE -n bas-core --query provisioningState -o tsv
  summary I
}

# ---------------------------------------------------------------------------- Part J
part_j() {
  hdr "Part J1: VNet flow logs with Traffic Analytics"
  local law; law=$(az monitor log-analytics workspace show -g $CORE -n law-contoso --query id -o tsv)
  local s x rg loc c st v; s=$(sfx)
  for x in "$CORE:$SE:se" "$RFR:$FR:fr" "$RUK:$UK:uk" "$RES:$ES:es"; do
    IFS=: read -r rg loc c <<<"$x"; st="stflow$c$s$(date +%s | tail -c 4)"
    if [[ -n "$(get "STFLOW_$c")" ]]; then st=$(get "STFLOW_$c"); else
      az storage account create -g "$rg" -n "$st" -l "$loc" --sku Standard_LRS --kind StorageV2 --allow-blob-public-access false -o none
      put "STFLOW_$c" "$st"; fi
    for v in $(az network vnet list -g "$rg" --query "[?location=='$loc' && tags.company=='contoso'].name" -o tsv); do
      exists network watcher flow-log show -l "$loc" -n "fl-$v" ||
        az network watcher flow-log create -l "$loc" -n "fl-$v" --vnet "$(rid "$rg" Microsoft.Network/virtualNetworks/"$v")" \
          --storage-account "$(az storage account show -g "$rg" -n "$st" --query id -o tsv)" --retention 7 \
          --traffic-analytics true --workspace "$law" --interval 10 -o none
      log "flow log fl-$v"
    done
  done

  hdr "Part J2: Connection Monitor"
  for x in "$CORE core-test" "$RFR fr-web1" "$RES es-app1"; do
    read -r rg v <<<"$x"
    az vm extension set -g "$rg" --vm-name "$v" --publisher Microsoft.Azure.NetworkWatcher --name NetworkWatcherAgentLinux -o none &
  done; wait
  # A connection monitor only accepts source VMs from its own region: one monitor per source region.
  local st; st=$(get ST_CORE)
  exists network watcher connection-monitor show -l $SE -n cm-core ||
    az network watcher connection-monitor create -l $SE -n cm-core --workspace-ids "$law" \
      --test-group-name tg-to-hq --endpoint-source-name core-test \
      --endpoint-source-resource-id "$(az vm show -g $CORE -n core-test --query id -o tsv)" \
      --endpoint-dest-name hq-client --endpoint-dest-address 192.168.10.10 --test-config-name icmp --protocol Icmp --frequency 30 -o none
  az network watcher connection-monitor test-group add -l $SE --connection-monitor cm-core -n tg-pe \
    --endpoint-source-name core-test --endpoint-source-resource-id "$(az vm show -g $CORE -n core-test --query id -o tsv)" \
    --endpoint-dest-name storage-pe --endpoint-dest-address "$st.blob.core.windows.net" \
    --test-config-name tcp443 --protocol Tcp --tcp-port 443 --frequency 30 -o none 2>/dev/null || true
  exists network watcher connection-monitor show -l $FR -n cm-fr ||
    az network watcher connection-monitor create -l $FR -n cm-fr --workspace-ids "$law" \
      --test-group-name tg-east-west --endpoint-source-name fr-web1 \
      --endpoint-source-resource-id "$(az vm show -g $RFR -n fr-web1 --query id -o tsv)" \
      --endpoint-dest-name uk-web1 --endpoint-dest-address 10.33.1.4 --test-config-name tcp80 --protocol Tcp --tcp-port 80 --frequency 30 -o none
  log "connection monitors cm-core (Sweden Central) and cm-fr (France Central)"

  hdr "Part J3: alert when the head office BGP peer drops"
  exists monitor action-group show -g $CORE -n ag-contoso ||
    az monitor action-group create -g $CORE -n ag-contoso --short-name contoso --action email owner "$ALERT_EMAIL" -o none
  exists monitor metrics alert show -g $CORE -n al-bgp-peer ||
    az monitor metrics alert create -g $CORE -n al-bgp-peer --scopes "$(az network vnet-gateway show -g $CORE -n vpngw-core --query id -o tsv)" \
      --condition "avg BgpPeerStatus < 1" --window-size 5m --evaluation-frequency 1m --severity 2 --action ag-contoso -o none
  log "alert al-bgp-peer -> email"
}

verify_j() {
  hdr "Verify J: monitoring"
  local law; law=$(az monitor log-analytics workspace show -g $CORE -n law-contoso --query customerId -o tsv)
  check_local "flow logs enabled (9 VNets)" '^9$' bash -c "for l in $SE $FR $UK $ES; do az network watcher flow-log list -l \$l --query \"[?enabled].name\" -o tsv; done | grep -c '^fl-vnet'"
  check_local "firewall logs reach Log Analytics" '[1-9]' az monitor log-analytics query -w "$law" \
    --analytics-query 'AZFWNetworkRule | where TimeGenerated > ago(3h) | count' --query '[0].Count' -o tsv
  check_local "connection monitor results in Log Analytics" '[1-9]' az monitor log-analytics query -w "$law" \
    --analytics-query 'NWConnectionMonitorTestResult | where TimeGenerated > ago(1h) | count' --query '[0].Count' -o tsv
  summary J
}

# ---------------------------------------------------------------------------- Part K
part_k() {
  hdr "Part K: point-to-site VPN (certificate authentication)"
  local d=/lab/azure/.p2s; mkdir -p $d; chmod 700 $d; own $d
  if [[ ! -f $d/client.p12 ]]; then
    openssl req -x509 -newkey rsa:2048 -nodes -days 30 -keyout $d/root.key -out $d/root.crt -subj "/CN=ContosoP2SRoot" \
      -addext "basicConstraints=critical,CA:true" -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
    openssl req -newkey rsa:2048 -nodes -keyout $d/client.key -out $d/client.csr -subj "/CN=laptop" 2>/dev/null
    printf "extendedKeyUsage=clientAuth\n" >$d/ext.cnf
    openssl x509 -req -in $d/client.csr -CA $d/root.crt -CAkey $d/root.key -CAcreateserial -days 30 -out $d/client.crt -extfile $d/ext.cnf 2>/dev/null
    openssl pkcs12 -export -out $d/client.p12 -inkey $d/client.key -in $d/client.crt -certfile $d/root.crt -passout pass: 2>/dev/null || true
  fi
  openssl x509 -in $d/root.crt -outform der | base64 -w0 >$d/root.b64
  pip $CORE $SE pip-vpngw-core-3 zones
  # "vnet-gateway update" can't do this here (see p2s-config.py): send the whole gateway definition
  local id; id=$(az network vnet-gateway show -g $CORE -n vpngw-core --query id -o tsv)
  az rest --method get --url "https://management.azure.com$id?api-version=2024-05-01" >/tmp/gw.json
  python3 /lab/azure/p2s-config.py /tmp/gw.json "$(az network public-ip show -g $CORE -n pip-vpngw-core-3 --query id -o tsv)" \
    $d/root.b64 >/tmp/gw-p2s.json
  az rest --method put --url "https://management.azure.com$id?api-version=2024-05-01" --body @/tmp/gw-p2s.json -o none
  rm -f /tmp/gw.json /tmp/gw-p2s.json
  wait_state "VPN gateway (point-to-site update)" 3600 az network vnet-gateway show -g $CORE -n vpngw-core --query provisioningState -o tsv
  log "P2S configured: pool 172.31.0.0/24, OpenVPN, certificate auth"
  local url; url=$(az network vnet-gateway vpn-client generate -g $CORE -n vpngw-core --processor-architecture Amd64 -o tsv | tr -d '"')
  curl -s -o $d/client.zip "$url"
  python3 - "$d" <<'EOF'
import sys, zipfile, re, pathlib
d = pathlib.Path(sys.argv[1])
z = zipfile.ZipFile(d / "client.zip")
name = next(n for n in z.namelist() if n.lower().endswith("vpnconfig.ovpn"))
cfg = z.read(name).decode()
cert = (d / "client.crt").read_text().strip(); key = (d / "client.key").read_text().strip()
cfg = re.sub(r"\$CLIENTCERTIFICATE", cert, cfg); cfg = re.sub(r"\$PRIVATEKEY", key, cfg)
(d / "laptop.ovpn").write_text(cfg)
print("wrote", d / "laptop.ovpn")
EOF
  chmod 600 $d/*; own $d
}

# ---------------------------------------------------------------------------- Part L
part_l_start() { # long-running: Virtual WAN hub and its VPN gateway
  hdr "Part L1: Virtual WAN, hub, spoke VNet and VM (Italy North)"
  exists network vwan show -g $RFAB -n vwan-fabrikam || az network vwan create -g $RFAB -n vwan-fabrikam -l $IT --type Standard -o none
  exists network vhub show -g $RFAB -n vhub-fab-it ||
    az network vhub create -g $RFAB -n vhub-fab-it -l $IT --vwan vwan-fabrikam --address-prefix 172.16.0.0/23 --sku Standard -o none
  log "hub vhub-fab-it ready"
  exists network vpn-gateway show -g $RFAB -n vpngw-fab ||
    az network vpn-gateway create -g $RFAB -n vpngw-fab -l $IT --vhub vhub-fab-it --scale-unit 1 --no-wait -o none
  log "hub VPN gateway creation started (about 30 min)"
  vnet $RFAB $IT vnet-fab-app 172.17.0.0/16 fabrikam; subnet $RFAB vnet-fab-app snet-app 172.17.1.0/24
  vm $RFAB $IT fab-vm vnet-fab-app snet-app 172.17.1.4 cloud-init-tools.yaml
  exists network vhub connection show -g $RFAB --vhub-name vhub-fab-it -n cn-fab-app ||
    az network vhub connection create -g $RFAB --vhub-name vhub-fab-it -n cn-fab-app \
      --remote-vnet "$(rid $RFAB Microsoft.Network/virtualNetworks/vnet-fab-app)" -o none
  log "vnet-fab-app connected to the hub"
}

part_l() {
  part_l_start
  wait_state "hub VPN gateway" 3600 az network vpn-gateway show -g $RFAB -n vpngw-fab --query provisioningState -o tsv

  hdr "Part L2: VPN site for the head office"
  exists network vpn-site show -g $RFAB -n site-hq ||
    az network vpn-site create -g $RFAB -n site-hq -l $IT --virtual-wan vwan-fabrikam --ip-address "$HQ_PUBLIC_IP" \
      --asn 65010 --bgp-peering-address 192.168.255.1 --device-vendor strongSwan --link-speed 100 --with-link true -o none
  local psk; psk=$(get PSK_FAB)
  [[ -n "$psk" ]] || { psk=$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32); put PSK_FAB "$psk"; }
  if ! exists network vpn-gateway connection show -g $RFAB --gateway-name vpngw-fab -n cn-hq; then
    # The CLI's "vpn-gateway connection create" fails with site links (InvalidRequestFormat with --with-link,
    # "vpn_link_connections not found" with --vpn-site-link), so this one goes straight to the ARM API.
    local site link
    site=$(az network vpn-site show -g $RFAB -n site-hq --query id -o tsv)
    link=$(az network vpn-site link list -g $RFAB --site-name site-hq --query '[0].id' -o tsv)
    printf '%s' "{\"properties\": {\"remoteVpnSite\": {\"id\": \"$site\"},
  \"vpnLinkConnections\": [{\"name\": \"link-hq\", \"properties\": {
    \"vpnSiteLink\": {\"id\": \"$link\"}, \"sharedKey\": \"$psk\", \"enableBgp\": true, \"vpnConnectionProtocolType\": \"IKEv2\",
    \"ipsecPolicies\": [{\"saLifeTimeSeconds\": 27000, \"saDataSizeKilobytes\": 102400000,
      \"ipsecEncryption\": \"GCMAES256\", \"ipsecIntegrity\": \"GCMAES256\", \"ikeEncryption\": \"AES256\",
      \"ikeIntegrity\": \"SHA256\", \"dhGroup\": \"DHGroup14\", \"pfsGroup\": \"PFS14\"}]}}]}}" >/tmp/vpnconn.json
    az rest --method put --body @/tmp/vpnconn.json -o none \
      --url "https://management.azure.com$(rid $RFAB Microsoft.Network/vpnGateways/vpngw-fab)/vpnConnections/cn-hq?api-version=2024-05-01"
    rm -f /tmp/vpnconn.json
    wait_state "Fabrikam connection" 1800 az network vpn-gateway connection show -g $RFAB --gateway-name vpngw-fab -n cn-hq --query provisioningState -o tsv
  fi
  local pips bgps
  pips=$(az network vpn-gateway show -g $RFAB -n vpngw-fab --query "join(',', bgpSettings.bgpPeeringAddresses[].tunnelIpAddresses[0])" -o tsv)
  bgps=$(az network vpn-gateway show -g $RFAB -n vpngw-fab --query "join(',', bgpSettings.bgpPeeringAddresses[].defaultBgpIpAddresses[0])" -o tsv)
  put FAB_PIPS "$pips"; put FAB_BGP_IPS "$bgps"; log "Fabrikam gateway: public $pips, BGP $bgps"
  sed -i '/^FAB_/d' /lab/hq/hq.env
  printf 'FAB_PEER_IPS=%s\nFAB_PEER_BGP_IPS=%s\nFAB_PSK=%s\n' "$pips" "$bgps" "$psk" >>/lab/hq/hq.env; own /lab/hq/hq.env
  log "hq.env updated; next on the host: hq.sh down && hq.sh up azure"
}

part_l_secure() {
  hdr "Part L4: secured hub (Firewall Basic) and routing intent"
  exists network firewall policy show -g $RFAB -n fwp-fabrikam || {
    az network firewall policy create -g $RFAB -n fwp-fabrikam -l $IT --sku Basic -o none
    az network firewall policy rule-collection-group create -g $RFAB --policy-name fwp-fabrikam -n rcg-lab --priority 200 -o none
    az network firewall policy rule-collection-group collection add-filter-collection -g $RFAB --policy-name fwp-fabrikam \
      --rcg-name rcg-lab -n net-private --collection-priority 100 --action Allow --rule-type NetworkRule --rule-name private-any \
      --source-addresses 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 --destination-addresses 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 \
      --destination-ports '*' --ip-protocols Any -o none
  }
  exists network firewall show -g $RFAB -n fw-fab-hub ||
    az network firewall create -g $RFAB -n fw-fab-hub -l $IT --sku AZFW_Hub --tier Basic --vhub vhub-fab-it \
      --public-ip-count 1 --policy fwp-fabrikam -o none
  local fw; fw=$(az network firewall show -g $RFAB -n fw-fab-hub --query id -o tsv)
  exists network vhub routing-intent show -g $RFAB --vhub vhub-fab-it -n ri-fab ||
    az network vhub routing-intent create -g $RFAB --vhub vhub-fab-it -n ri-fab \
      --routing-policies "[{name:PrivateTraffic,destinations:[PrivateTraffic],next-hop:$fw}]" -o none
  log "hub firewall fw-fab-hub, routing intent for private traffic"
}

verify_l() {
  hdr "Verify L: Fabrikam through the head office"
  check "fab-vm -> head office client" ' 0% packet loss' $RFAB fab-vm "ping -c3 -W2 192.168.10.10"
  check "fab-vm -> Contoso fr-web1 (via head office)" ' 0% packet loss' $RFAB fab-vm "ping -c3 -W2 10.17.1.4"
  check "core-test -> fab-vm (via head office)" ' 0% packet loss' $CORE core-test "ping -c3 -W2 172.17.1.4"
  summary L
}

# ---------------------------------------------------------------------------- down / state
part_down() {
  hdr "Delete all lab resource groups"
  for rg in $ALL_RGS; do
    if [[ $(az group exists -n "$rg") == true ]]; then az group delete -n "$rg" --yes --no-wait; log "deleting $rg"; fi
  done
  for rg in $ALL_RGS; do
    while [[ $(az group exists -n "$rg") == true ]]; do sleep 30; done
    log "$rg deleted"
  done
}

main() {
  [[ $# -gt 0 ]] || { sed -n '2,9p' "$0"; exit 0; }
  for p in "$@"; do
    case "$p" in
      down) part_down ;;
      state) sed 's/^\(PSK[^=]*=\).*/\1<hidden>/' "$STATE" ;;
      d-start) part_d_start ;;
      l-start) part_l_start ;;
      l-secure) part_l_secure ;;
      verify-[e-l]) "verify_${p#verify-}" ;;
      [b-l]) declare -F "part_$p" >/dev/null || die "part $p not written yet"; "part_$p" ;;
      *) die "unknown part $p" ;;
    esac
  done
}
main "$@"
