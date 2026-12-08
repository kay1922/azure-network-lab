#!/usr/bin/env bash
# lab.sh - Azure Route Server (ARS) + FRR NVA lab.
#
#   ./lab.sh login      device-code login (token kept in a Docker volume)
#   ./lab.sh login-sp   service-principal login (AZ_TENANT, AZ_CLIENT_ID; secret prompted)
#   ./lab.sh preflight  read-only checks: login, ASN, VM size, vCPU/public-IP quota
#   ./lab.sh up         build the lab, show a failing baseline ping, then turn on BGP
#   ./lab.sh test       routes, effective routes, ping/tracepath A->B, BGP summary
#   ./lab.sh down       delete the resource group (stops all billing)
#
# Helpers: status | ars | routes [vm] | bgp | nva '<cmd>' | run <vm> '<cmd>' | az <args> | shell
#          console-user [name]  sudo user + password on all VMs (portal Serial console)
#
# All az commands run inside the official Azure CLI container image unless
# LAB_NO_CONTAINER=1 (then the local `az` is used). Every name/IP below can be
# overridden from the environment, e.g. `RG=rg-test NVA_ASN=65010 ./lab.sh up`.
# shellcheck disable=SC2015  # `check && pass || fail`: pass() always returns 0
# shellcheck disable=SC2016  # backticks in --query strings are JMESPath literals
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

# Local settings: KEY=value lines in lab.env (git-ignored; see lab.env.example).
# Variables already set in the environment win over the file.
if [[ -r "$SCRIPT_DIR/lab.env" ]]; then
  while IFS='=' read -r _k _v || [[ -n "$_k" ]]; do
    [[ "$_k" =~ ^[A-Z_][A-Z0-9_]*$ ]] || continue # skips comments and blank lines
    [[ -v "$_k" ]] && continue
    _v=${_v%$'\r'}
    [[ "$_v" =~ ^\"(.*)\"$ || "$_v" =~ ^\'(.*)\'$ ]] && _v=${BASH_REMATCH[1]}
    printf -v "$_k" '%s' "$_v"
  done <"$SCRIPT_DIR/lab.env"
  unset _k _v
fi

# ----------------------------------------------------------------------------
# Configuration
# ----------------------------------------------------------------------------
: "${RG:=rg-ars-lab}"
: "${LOCATION:=swedencentral}"        # B1s/B2ats_v2 not offered in westeurope for new free subs
: "${AZ_SUBSCRIPTION:=}"                 # optional: subscription name or id
: "${AZ_TENANT:=}"                       # optional: Entra tenant id (login / login-sp)
: "${AZ_CLIENT_ID:=}"                    # service principal app id (login-sp)
# Serial-console user created by `up` on all VMs (sudo, password login on the
# serial console only: no public IPs, SSH password auth stays off).
# The password is never stored in the repo: set CONSOLE_PASSWORD in lab.env or the
# environment. Unset/empty: `up` asks for it (hidden prompt; empty answer, or
# LAB_YES=1 without a password, skips the user). Change it after deployment.
: "${CONSOLE_USER:=ubuntu}"
: "${CONSOLE_PASSWORD:=}"

: "${HUB_VNET:=vnet-hub}"
: "${HUB_PREFIX:=10.0.0.0/16}"
: "${ARS_SUBNET_PREFIX:=10.0.0.0/26}"    # subnet name is fixed: RouteServerSubnet (min /26)
: "${NVA_SUBNET:=nva-subnet}"
: "${NVA_SUBNET_PREFIX:=10.0.1.0/24}"

: "${SPOKE_A_VNET:=vnet-spoke-a}"
: "${SPOKE_A_PREFIX:=10.1.0.0/24}"
: "${SPOKE_A_SUBNET:=snet-a}"
: "${VM_A:=vm-a}"
: "${VM_A_IP:=10.1.0.4}"

: "${SPOKE_B_VNET:=vnet-spoke-b}"
: "${SPOKE_B_PREFIX:=10.2.0.0/24}"
: "${SPOKE_B_SUBNET:=snet-b}"
: "${VM_B:=vm-b}"
: "${VM_B_IP:=10.2.0.4}"

: "${NVA_VM:=nva}"
: "${NVA_NIC:=${NVA_VM}-nic}"
: "${NVA_IP:=10.0.1.4}"
: "${NVA_ASN:=65001}"
: "${SUMMARY_PREFIX:=10.0.0.0/8}"        # what the NVA advertises to ARS
: "${RT_NVA:=rt-nva-subnet}"             # route table on nva-subnet, BGP propagation off

: "${ARS_NAME:=ars-hub}"
: "${ARS_PIP:=pip-ars}"
: "${ARS_PEERING_NAME:=nva}"

# Free-subscription defaults (quota: 4 vCPUs per region and per VM family):
# 3 x Standard_F1als_v7 (1 vCPU/2 GiB) = 3 vCPUs. B1s is not offered to this
# subscription and Standard_B2ats_v2 hit AllocationFailed (no capacity) in
# swedencentral on 2026-12-07.
: "${VM_SIZE:=Standard_F1als_v7}"        # spoke VMs
: "${NVA_VM_SIZE:=Standard_F1als_v7}"
: "${VM_IMAGE:=Ubuntu2204}"
: "${OS_DISK_SKU:=StandardSSD_LRS}"
: "${ADMIN_USER:=azureuser}"
: "${VM_SECURITY_TYPE:=}"                # empty = CLI default (TrustedLaunch)

: "${AZ_IMAGE:=mcr.microsoft.com/azure-cli:2.94.0}"
: "${LAB_HOME_VOLUME:=ars-lab-home}"     # Docker volume mounted as /root (az token, ssh keys)
: "${LAB_YES:=0}"                        # 1 = skip confirmation prompts
: "${LAB_NO_CONTAINER:=0}"               # 1 = use local az instead of Docker

readonly ARS_ASN=65515                   # fixed by Azure
readonly LAB_TAG="lab=ars-nva"

CONFIG_VARS=(RG LOCATION AZ_SUBSCRIPTION AZ_TENANT AZ_CLIENT_ID CONSOLE_USER
  HUB_VNET HUB_PREFIX ARS_SUBNET_PREFIX NVA_SUBNET NVA_SUBNET_PREFIX NVA_SUBNET_GW
  SPOKE_A_VNET SPOKE_A_PREFIX SPOKE_A_SUBNET VM_A VM_A_IP
  SPOKE_B_VNET SPOKE_B_PREFIX SPOKE_B_SUBNET VM_B VM_B_IP
  NVA_VM NVA_NIC NVA_IP NVA_ASN SUMMARY_PREFIX RT_NVA ARS_NAME ARS_PIP ARS_PEERING_NAME
  VM_SIZE NVA_VM_SIZE VM_IMAGE OS_DISK_SKU ADMIN_USER VM_SECURITY_TYPE
  AZ_IMAGE LAB_HOME_VOLUME LAB_YES)

# ----------------------------------------------------------------------------
# Output helpers
# ----------------------------------------------------------------------------
if [[ -t 1 ]]; then
  C_B=$'\e[1m' C_G=$'\e[32m' C_R=$'\e[31m' C_Y=$'\e[33m' C_C=$'\e[36m' C_0=$'\e[0m'
else
  C_B='' C_G='' C_R='' C_Y='' C_C='' C_0=''
fi
log()  { printf '%s[%s]%s %s\n' "$C_C" "$(date +%H:%M:%S)" "$C_0" "$*"; }
warn() { printf '%sWARN:%s %s\n' "$C_Y" "$C_0" "$*" >&2; }
die()  { printf '%sERROR:%s %s\n' "$C_R" "$C_0" "$*" >&2; exit 1; }
hdr()  { printf '\n%s==== %s ====%s\n' "$C_B" "$*" "$C_0"; }
pass() { printf '%sPASS%s %s\n' "$C_G" "$C_0" "$*"; }
fail() { printf '%sFAIL%s %s\n' "$C_R" "$C_0" "$*"; FAILURES=$((FAILURES + 1)); }
FAILURES=0

confirm() {
  [[ "$LAB_YES" == 1 ]] && return 0
  [[ -t 0 ]] || die "no terminal to confirm on; set LAB_YES=1 to proceed"
  local ans
  read -r -p "$1 Type 'yes' to continue: " ans
  [[ "$ans" == yes ]] || die "aborted"
}

# ----------------------------------------------------------------------------
# IP / ASN helpers
# ----------------------------------------------------------------------------
ip2int() { local IFS=. a b c d; read -r a b c d <<<"$1"; echo $(((a << 24) | (b << 16) | (c << 8) | d)); }
int2ip() { local n=$1; echo "$(((n >> 24) & 255)).$(((n >> 16) & 255)).$(((n >> 8) & 255)).$((n & 255))"; }
# First host of a prefix = the Azure subnet default gateway (e.g. 10.0.1.0/24 -> 10.0.1.1).
first_host() {
  local net=${1%/*} len=${1#*/} mask
  mask=$(((0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF))
  int2ip $((($(ip2int "$net") & mask) + 1))
}
: "${NVA_SUBNET_GW:=$(first_host "$NVA_SUBNET_PREFIX")}"

# ARS: only 16-bit ASNs; reserved per Microsoft Learn (Route Server FAQ):
# Azure public 8074, 8075, 12076; Azure private 65515-65520; IANA 23456,
# 64496-64511, 65535-65551.
validate_asn() {
  local a=$1
  [[ "$a" =~ ^[0-9]+$ ]] || die "NVA_ASN '$a' is not a number"
  ((a >= 1 && a <= 65534)) || die "NVA_ASN $a: Route Server supports 16-bit ASNs only (1-65534)"
  case $a in 8074 | 8075 | 12076 | 23456) die "NVA_ASN $a is reserved by Azure/IANA" ;; esac
  ((a >= 64496 && a <= 64511)) && die "NVA_ASN $a is reserved (IANA documentation range)"
  ((a >= 65515 && a <= 65520)) && die "NVA_ASN $a is reserved by Azure (65515-65520)"
  return 0
}

# ----------------------------------------------------------------------------
# Container handling
# ----------------------------------------------------------------------------
in_container_or_reexec() {
  [[ "${LAB_IN_CONTAINER:-0}" == 1 || "$LAB_NO_CONTAINER" == 1 ]] && return 0
  command -v docker >/dev/null 2>&1 || die "docker not found (or set LAB_NO_CONTAINER=1 to use a local az)"
  local -a args=(run --rm -i -e LAB_IN_CONTAINER=1 -v "${LAB_HOME_VOLUME}:/root" -v "${SCRIPT_DIR}:/lab:ro" -w /lab)
  [[ -t 0 && -t 1 ]] && args+=(-t)
  local v
  for v in "${CONFIG_VARS[@]}"; do args+=(-e "$v=${!v}"); done
  # name only: docker copies the value from our environment (not visible in ps)
  [[ -n "${CONSOLE_PASSWORD:-}" ]] && { export CONSOLE_PASSWORD; args+=(-e CONSOLE_PASSWORD); }
  exec docker "${args[@]}" "$AZ_IMAGE" bash /lab/lab.sh "$@"
}

# ----------------------------------------------------------------------------
# az helpers
# ----------------------------------------------------------------------------
export AZURE_CORE_COLLECT_TELEMETRY=false

# exists <az show command...>: true if the resource exists.
exists() { "$@" -o none >/dev/null 2>&1; }

ensure_login() {
  az account show -o none 2>/dev/null || die "not logged in: run ./lab.sh login"
  [[ -n "$AZ_SUBSCRIPTION" ]] && az account set --subscription "$AZ_SUBSCRIPTION"
  log "subscription: $(az account show --query '[name, id]' -o tsv | paste -sd' ')"
}

ensure_rg() {
  [[ "$(az group exists -n "$RG")" == true ]] || die "resource group $RG not found: run ./lab.sh up"
}

# run_on <vm> <script>: run a shell snippet on a VM, print stdout/stderr.
run_on() {
  local vm=$1 script=$2
  az vm run-command invoke -g "$RG" -n "$vm" --command-id RunShellScript \
    --scripts "$script" --query 'value[0].message' -o tsv
}

nic_id_of() { az vm show -g "$RG" -n "$1" --query 'networkProfile.networkInterfaces[0].id' -o tsv; }

# Effective routes of a VM's NIC. Azure lists ~130 reserved prefixes with next
# hop None (source Default); they are hidden unless ROUTES_ALL=1, except the
# default 10.0.0.0/8 -> None route that BGP overrides in this lab.
effective_routes() {
  local filter="value[]"
  [[ "${ROUTES_ALL:-0}" == 1 ]] ||
    filter="value[?!(source=='Default' && nextHopType=='None') || contains(addressPrefix, '$SUMMARY_PREFIX')]"
  az network nic show-effective-route-table --ids "$(nic_id_of "$1")" \
    --query "$filter.{Source:source, State:state, Prefix:join(', ', addressPrefix), NextHopType:nextHopType, NextHopIP:join(', ', nextHopIpAddress)}" -o table
  [[ "${ROUTES_ALL:-0}" == 1 ]] || echo "(Azure-reserved next-hop-None prefixes hidden; ROUTES_ALL=1 to show)"
}

# true if the VM's NIC has an Active route <prefix> -> <next hop ip>
has_route() {
  local vm=$1 prefix=$2 nh=$3 n
  n=$(az network nic show-effective-route-table --ids "$(nic_id_of "$vm")" \
    --query "length(value[?contains(addressPrefix, '$prefix') && contains(nextHopIpAddress, '$nh') && state=='Active'])" -o tsv)
  [[ "${n:-0}" -ge 1 ]]
}

ars_learned()    { az network routeserver peering list-learned-routes    -g "$RG" --routeserver "$ARS_NAME" -n "$ARS_PEERING_NAME" "$@"; }
ars_advertised() { az network routeserver peering list-advertised-routes -g "$RG" --routeserver "$ARS_NAME" -n "$ARS_PEERING_NAME" "$@"; }

# Ping + tracepath from vm-a to vm-b (sh syntax: run-command may use /bin/sh).
PING_SCRIPT="echo '### ping -c 4 ${VM_B_IP}'
ping -c 4 -W 2 ${VM_B_IP}; echo \"PING_RC=\$?\"
echo '### tracepath -n -m 6 ${VM_B_IP}'
if command -v tracepath >/dev/null; then tracepath -n -m 6 ${VM_B_IP}; else echo 'tracepath not installed'; fi"

# ----------------------------------------------------------------------------
# preflight (read-only)
# ----------------------------------------------------------------------------
cmd_preflight() {
  hdr "Preflight (read-only)"
  ensure_login
  validate_asn "$NVA_ASN"
  log "NVA ASN $NVA_ASN ok; ARS ASN $ARS_ASN; NVA subnet gateway $NVA_SUBNET_GW"

  # VM size availability and vCPU need per family
  local -A need_family=() sku_cache=()
  local need_total=0 size family vcpus restr dctrl
  for size in "$NVA_VM_SIZE" "$VM_SIZE" "$VM_SIZE"; do
    [[ -n "${sku_cache[$size]:-}" ]] || sku_cache[$size]=$(az vm list-skus -l "$LOCATION" --size "$size" --resource-type virtualMachines \
      --query "[?name=='$size'] | [0].[family, capabilities[?name=='vCPUs'].value | [0], capabilities[?name=='DiskControllerTypes'].value | [0] || 'SCSI', join(',', restrictions[?type=='Location'].reasonCode)]" \
      -o tsv)
    { read -r family; read -r vcpus; read -r dctrl; read -r restr; } <<<"${sku_cache[$size]}" || true
    DISK_CTRL[$size]=$dctrl
    [[ -n "${family:-}" && "$family" != None ]] || die "VM size $size not offered in $LOCATION (set VM_SIZE / NVA_VM_SIZE)"
    [[ -z "${restr:-}" || "$restr" == None ]] || die "VM size $size is restricted in $LOCATION for this subscription ($restr); pick another VM_SIZE/NVA_VM_SIZE or LOCATION"
    need_family[$family]=$((${need_family[$family]:-0} + vcpus))
    need_total=$((need_total + vcpus))
  done
  log "VM sizes ok: nva=$NVA_VM_SIZE, spokes=$VM_SIZE; need $need_total vCPUs"

  # vCPU quota (existing lab VMs already count in currentValue: fine on re-runs)
  local name cur lim usage
  usage=$(az vm list-usage -l "$LOCATION" \
    --query "[?name.value=='cores' || contains('$(printf '%s,' "${!need_family[@]}")', name.value)].[name.value, currentValue, limit]" -o tsv)
  [[ -n "$usage" ]] || die "no vCPU quota data for $LOCATION: is Microsoft.Compute registered? (./lab.sh az provider register -n Microsoft.Compute --wait)"
  while read -r name cur lim; do
    local want=$need_total
    [[ "$name" != cores ]] && want=${need_family[$name]:-0}
    if ((cur + want > lim)); then
      if [[ "$(az group exists -n "$RG")" == true ]]; then
        warn "quota $name: $cur used + $want needed > $lim (ok if the lab VMs already exist)"
      else
        die "quota $name: $cur used + $want needed > limit $lim in $LOCATION. Delete other VMs, use a smaller VM_SIZE, or request a quota increase"
      fi
    else
      log "quota $name: $cur used / $lim limit, lab needs $want"
    fi
  done <<<"$usage"

  # Public IP quota (ARS needs one Standard static IP)
  local pip
  pip=$(az network list-usages -l "$LOCATION" \
    --query "[?name.value=='IPv4StandardSkuPublicIpAddresses' || name.value=='StandardSkuPublicIpAddresses'] | [0].[currentValue, limit]" -o tsv 2>/dev/null) || true
  if [[ -n "$pip" ]]; then
    { read -r cur; read -r lim; } <<<"$pip"
    ((cur < lim)) || exists az network public-ip show -g "$RG" -n "$ARS_PIP" ||
      die "Standard public IP quota exhausted ($cur/$lim) in $LOCATION"
    log "Standard public IPs: $cur used / $lim limit, lab needs 1"
  else
    warn "could not read public IP usage; continuing"
  fi

  # Resource providers
  local ns st
  for ns in Microsoft.Network Microsoft.Compute; do
    st=$(az provider show -n "$ns" --query registrationState -o tsv)
    log "provider $ns: $st"
  done
}

cost_banner() {
  cat <<EOF

${C_Y}${C_B}Cost (Azure Retail Prices API, Dec 2026, USD, pay-as-you-go list prices)${C_0}
  Azure Route Server : 0.45/h, billed while it exists (~10.80/day). The main cost.
  Public IP (ARS)    : 0.005/h (Standard static IPv4)
  3 VMs (nva ${NVA_VM_SIZE}, 2 x ${VM_SIZE}): ~0.065/h each for F1als_v7 (swedencentral)
  ${OS_DISK_SKU} 30 GB OS disks: cents/day
  Total ~0.65/h while the lab is up.
  Stopping VMs does NOT stop Route Server billing: run ./lab.sh down when done.
  Route Server takes ~20-60 min to deploy and ~10+ min to delete.
EOF
}

# ----------------------------------------------------------------------------
# up
# ----------------------------------------------------------------------------
create_vnet() { # name prefix
  if exists az network vnet show -g "$RG" -n "$1"; then log "vnet $1 exists"; return; fi
  log "create vnet $1 $2"
  az network vnet create -g "$RG" -n "$1" -l "$LOCATION" --address-prefixes "$2" --tags "$LAB_TAG" -o none
}

create_subnet() { # vnet name prefix [extra args]
  local vnet=$1 name=$2 prefix=$3; shift 3
  if exists az network vnet subnet show -g "$RG" --vnet-name "$vnet" -n "$name"; then log "subnet $vnet/$name exists"; return; fi
  log "create subnet $vnet/$name $prefix"
  az network vnet subnet create -g "$RG" --vnet-name "$vnet" -n "$name" --address-prefixes "$prefix" "$@" -o none
}

create_peering() { # vnet name remote-vnet [extra args]
  local vnet=$1 name=$2 remote=$3; shift 3
  if exists az network vnet peering show -g "$RG" --vnet-name "$vnet" -n "$name"; then log "peering $vnet/$name exists"; return; fi
  log "create peering $vnet -> $remote ($*)"
  az network vnet peering create -g "$RG" --vnet-name "$vnet" -n "$name" --remote-vnet "$remote" \
    --allow-vnet-access true --allow-forwarded-traffic true "$@" -o none
}

declare -A DISK_CTRL=()   # size -> DiskControllerTypes, filled by preflight
VM_COMMON=()
# Sizes that support only NVMe (e.g. *_v6/_v7) need --disk-controller-type NVMe.
disk_ctrl_args() { [[ "${DISK_CTRL[$1]:-SCSI}" == NVMe ]] && echo "--disk-controller-type NVMe"; return 0; }
vm_common_args() {
  VM_COMMON=(--image "$VM_IMAGE" --admin-username "$ADMIN_USER" --generate-ssh-keys
    --storage-sku "$OS_DISK_SKU" --os-disk-delete-option Delete --tags "$LAB_TAG" --no-wait)
  [[ -n "$VM_SECURITY_TYPE" ]] && VM_COMMON+=(--security-type "$VM_SECURITY_TYPE")
  return 0
}

create_spoke_vm() { # name vnet subnet ip
  if exists az vm show -g "$RG" -n "$1"; then log "vm $1 exists"; return; fi
  log "create vm $1 ($4) in $2/$3 [no public IP, no NSG]"
  # shellcheck disable=SC2046  # intentional word splitting of optional flag
  az vm create -g "$RG" -n "$1" -l "$LOCATION" --size "$VM_SIZE" "${VM_COMMON[@]}" $(disk_ctrl_args "$VM_SIZE") \
    --vnet-name "$2" --subnet "$3" --private-ip-address "$4" \
    --public-ip-address "" --nsg "" --nic-delete-option Delete -o none
}

wait_ars_ready() {
  local i ps rs
  for ((i = 0; i < 120; i++)); do
    { read -r ps; read -r rs; } < <(az network routeserver show -g "$RG" -n "$ARS_NAME" --query '[provisioningState, routingState]' -o tsv) || true
    [[ "$ps" == Succeeded && "$rs" == Provisioned ]] && { log "route server ready ($ps/$rs)"; return 0; }
    [[ "$ps" == Failed || "$rs" == Failed ]] && die "route server failed ($ps/$rs)"
    log "route server state: ${ps:-?}/${rs:-?} (waiting)"
    sleep 30
  done
  die "route server not ready after 60 min"
}

cmd_up() {
  ensure_login
  # Free, creates no resources; needed before quota can be read.
  local ns
  for ns in Microsoft.Network Microsoft.Compute; do
    [[ "$(az provider show -n "$ns" --query registrationState -o tsv)" == Registered ]] ||
      { log "register provider $ns"; az provider register -n "$ns" --wait; }
  done
  cmd_preflight
  cost_banner
  confirm "This creates billable resources in $RG ($LOCATION)."
  # Ask for the serial-console password now, not 20 minutes into the run.
  valid_console_user "$CONSOLE_USER"
  [[ "$LAB_YES" == 1 ]] || read_console_password "$CONSOLE_USER"
  [[ -z "${CONSOLE_PASSWORD:-}" ]] || check_console_password
  local t0=$SECONDS

  hdr "Resource group and VNets"
  az group create -n "$RG" -l "$LOCATION" --tags "$LAB_TAG" -o none
  create_vnet "$HUB_VNET" "$HUB_PREFIX"
  create_subnet "$HUB_VNET" RouteServerSubnet "$ARS_SUBNET_PREFIX"
  # New VNets get private subnets (no default outbound) since 2026-03-31.
  # VM subnets need egress: apt (FRR) and run-command result upload (443).
  # Default outbound is free; a NAT gateway would cost extra.
  create_subnet "$HUB_VNET" "$NVA_SUBNET" "$NVA_SUBNET_PREFIX" --default-outbound true
  create_vnet "$SPOKE_A_VNET" "$SPOKE_A_PREFIX"
  create_subnet "$SPOKE_A_VNET" "$SPOKE_A_SUBNET" "$SPOKE_A_PREFIX" --default-outbound true
  create_vnet "$SPOKE_B_VNET" "$SPOKE_B_PREFIX"
  create_subnet "$SPOKE_B_VNET" "$SPOKE_B_SUBNET" "$SPOKE_B_PREFIX" --default-outbound true

  hdr "Route table on $NVA_SUBNET (BGP propagation disabled)"
  if ! exists az network route-table show -g "$RG" -n "$RT_NVA"; then
    az network route-table create -g "$RG" -n "$RT_NVA" -l "$LOCATION" \
      --disable-bgp-route-propagation true --tags "$LAB_TAG" -o none
  fi
  az network vnet subnet update -g "$RG" --vnet-name "$HUB_VNET" -n "$NVA_SUBNET" --route-table "$RT_NVA" -o none
  log "$RT_NVA associated (disableBgpRoutePropagation=$(az network route-table show -g "$RG" -n "$RT_NVA" --query disableBgpRoutePropagation -o tsv))"

  # VMs first (in parallel, --no-wait) so the hourly Route Server clock starts later.
  hdr "VMs (no public IPs, no NSGs)"
  vm_common_args
  if ! exists az network nic show -g "$RG" -n "$NVA_NIC"; then
    log "create nic $NVA_NIC ($NVA_IP, IP forwarding on)"
    az network nic create -g "$RG" -n "$NVA_NIC" -l "$LOCATION" --vnet-name "$HUB_VNET" --subnet "$NVA_SUBNET" \
      --private-ip-address "$NVA_IP" --ip-forwarding true --tags "$LAB_TAG" -o none
  fi
  az network nic update -g "$RG" -n "$NVA_NIC" --ip-forwarding true -o none
  if exists az vm show -g "$RG" -n "$NVA_VM"; then
    log "vm $NVA_VM exists"
  else
    log "create vm $NVA_VM ($NVA_IP)"
    # shellcheck disable=SC2046
    az vm create -g "$RG" -n "$NVA_VM" -l "$LOCATION" --size "$NVA_VM_SIZE" "${VM_COMMON[@]}" $(disk_ctrl_args "$NVA_VM_SIZE") \
      --nics "$NVA_NIC" -o none
  fi
  create_spoke_vm "$VM_A" "$SPOKE_A_VNET" "$SPOKE_A_SUBNET" "$VM_A_IP"
  create_spoke_vm "$VM_B" "$SPOKE_B_VNET" "$SPOKE_B_SUBNET" "$VM_B_IP"

  hdr "Azure Route Server (before spoke peerings)"
  if ! exists az network public-ip show -g "$RG" -n "$ARS_PIP"; then
    log "create public IP $ARS_PIP (Standard, Static: still required by ARS)"
    az network public-ip create -g "$RG" -n "$ARS_PIP" -l "$LOCATION" --sku Standard \
      --allocation-method Static --version IPv4 --tags "$LAB_TAG" -o none
  fi
  if exists az network routeserver show -g "$RG" -n "$ARS_NAME"; then
    log "route server $ARS_NAME exists"
  else
    local subnet_id
    subnet_id=$(az network vnet subnet show -g "$RG" --vnet-name "$HUB_VNET" -n RouteServerSubnet --query id -o tsv)
    log "create route server $ARS_NAME: this takes 20-60 minutes, billing starts now"
    az network routeserver create -g "$RG" -n "$ARS_NAME" -l "$LOCATION" \
      --hosted-subnet "$subnet_id" --public-ip-address "$ARS_PIP" --tags "$LAB_TAG" -o none
  fi
  wait_ars_ready

  hdr "VNet peerings (hub: gateway transit, spokes: use remote Route Server)"
  create_peering "$HUB_VNET" "hub-to-${SPOKE_A_VNET}" "$SPOKE_A_VNET" --allow-gateway-transit true
  create_peering "$HUB_VNET" "hub-to-${SPOKE_B_VNET}" "$SPOKE_B_VNET" --allow-gateway-transit true
  create_peering "$SPOKE_A_VNET" "${SPOKE_A_VNET}-to-hub" "$HUB_VNET" --use-remote-gateways true
  create_peering "$SPOKE_B_VNET" "${SPOKE_B_VNET}-to-hub" "$HUB_VNET" --use-remote-gateways true
  az network vnet peering list -g "$RG" --vnet-name "$HUB_VNET" \
    --query '[].{name:name, state:peeringState, sync:peeringSyncLevel, gwTransit:allowGatewayTransit}' -o table

  hdr "Waiting for VMs"
  local vm
  for vm in "$NVA_VM" "$VM_A" "$VM_B"; do
    az vm wait -g "$RG" -n "$vm" --created --timeout 1800 -o none
    log "vm $vm ready"
  done
  log "NIC $NVA_NIC enableIPForwarding=$(az network nic show -g "$RG" -n "$NVA_NIC" --query enableIPForwarding -o tsv)"

  hdr "Serial console access"
  for vm in "$NVA_VM" "$VM_A" "$VM_B"; do enable_boot_diagnostics "$vm"; done
  if [[ -n "${CONSOLE_PASSWORD:-}" ]]; then
    apply_console_user "$CONSOLE_USER"
  else
    log "no CONSOLE_PASSWORD: console user skipped (later: ./lab.sh console-user $CONSOLE_USER)"
  fi

  local bgp_exists=0
  exists az network routeserver peering show -g "$RG" --routeserver "$ARS_NAME" -n "$ARS_PEERING_NAME" && bgp_exists=1

  hdr "Baseline: ${VM_A} -> ${VM_B} BEFORE BGP (expected to FAIL)"
  if ((bgp_exists)); then
    log "ARS peering already exists (re-run): baseline skipped"
  else
    log "effective routes on $VM_A: no route to $SPOKE_B_PREFIX yet (spokes are not peered)"
    effective_routes "$VM_A"
    local out
    out=$(run_on "$VM_A" "$PING_SCRIPT")
    echo "$out"
    if grep -q 'PING_RC=0' <<<"$out"; then
      warn "baseline ping succeeded: something already routes $VM_A -> $VM_B"
    else
      log "${C_G}baseline ping failed, as expected${C_0}"
    fi
  fi

  hdr "Configure the NVA (ip_forward, kernel route, FRR)"
  local -a ars_ips
  mapfile -t ars_ips < <(az network routeserver show -g "$RG" -n "$ARS_NAME" --query 'virtualRouterIps[]' -o tsv)
  ((${#ars_ips[@]} == 2)) || die "expected 2 route server IPs, got: ${ars_ips[*]:-none}"
  log "route server peer IPs: ${ars_ips[*]} (ASN $(az network routeserver show -g "$RG" -n "$ARS_NAME" --query virtualRouterAsn -o tsv))"
  local out
  out=$(az vm run-command invoke -g "$RG" -n "$NVA_VM" --command-id RunShellScript \
    --scripts "@${SCRIPT_DIR}/nva-setup.sh" \
    --parameters "$NVA_ASN" "$ARS_ASN" "${ars_ips[0]}" "${ars_ips[1]}" "$SUMMARY_PREFIX" "$NVA_SUBNET_GW" "$NVA_IP" \
    --query 'value[0].message' -o tsv)
  echo "$out"
  grep -q '\[nva-setup\] done' <<<"$out" || die "nva-setup.sh did not finish (see output above)"

  hdr "Route Server BGP peering with the NVA"
  if ((bgp_exists)); then
    log "peering $ARS_PEERING_NAME exists"
  else
    log "create ARS peering $ARS_PEERING_NAME -> $NVA_IP AS$NVA_ASN"
    az network routeserver peering create -g "$RG" --routeserver "$ARS_NAME" -n "$ARS_PEERING_NAME" \
      --peer-ip "$NVA_IP" --peer-asn "$NVA_ASN" -o none
  fi

  log "waiting for ARS to learn $SUMMARY_PREFIX from the NVA"
  local i learned=0
  for ((i = 0; i < 20; i++)); do
    if grep -qx "$SUMMARY_PREFIX" < <(ars_learned --query 'values(@)[][].network' -o tsv 2>/dev/null); then learned=1; break; fi
    sleep 20
  done
  ((learned)) || die "ARS has not learned $SUMMARY_PREFIX after ~7 min: check './lab.sh bgp'"
  ars_learned --query 'values(@)[]' -o table

  hdr "Done in $(((SECONDS - t0) / 60)) min"
  log "next: ./lab.sh test    (and ./lab.sh down when finished: Route Server bills hourly)"
}

# ----------------------------------------------------------------------------
# test
# ----------------------------------------------------------------------------
cmd_test() {
  ensure_login
  ensure_rg

  hdr "Route Server"
  az network routeserver show -g "$RG" -n "$ARS_NAME" \
    --query '{name:name, asn:virtualRouterAsn, ips:join(`, `, virtualRouterIps), provisioning:provisioningState, routing:routingState}' -o table
  az network routeserver peering list -g "$RG" --routeserver "$ARS_NAME" \
    --query '[].{name:name, peerIp:peerIp, peerAsn:peerAsn, state:provisioningState}' -o table

  hdr "ARS learned routes (from the NVA)"
  local learned
  learned=$(ars_learned --query 'values(@)[]' -o table)
  echo "$learned"
  grep -q "$SUMMARY_PREFIX" <<<"$learned" && pass "ARS learned $SUMMARY_PREFIX" || fail "ARS did not learn $SUMMARY_PREFIX"

  hdr "ARS advertised routes (to the NVA)"
  ars_advertised --query 'values(@)[]' -o table

  hdr "Effective routes on ${VM_A} NIC"
  effective_routes "$VM_A"
  has_route "$VM_A" "$SUMMARY_PREFIX" "$NVA_IP" &&
    pass "$VM_A: $SUMMARY_PREFIX -> $NVA_IP (source VirtualNetworkGateway = ARS)" ||
    fail "$VM_A: no active route $SUMMARY_PREFIX -> $NVA_IP"
  has_route "$VM_B" "$SUMMARY_PREFIX" "$NVA_IP" &&
    pass "$VM_B: $SUMMARY_PREFIX -> $NVA_IP (return path)" ||
    fail "$VM_B: no active route $SUMMARY_PREFIX -> $NVA_IP"

  hdr "${VM_A} (${VM_A_IP}) -> ${VM_B} (${VM_B_IP}): ping + tracepath"
  local out
  out=$(run_on "$VM_A" "$PING_SCRIPT")
  echo "$out"
  grep -q 'PING_RC=0' <<<"$out" && pass "ping $VM_A -> $VM_B" || fail "ping $VM_A -> $VM_B"
  grep -qE "^ *[0-9]+\\??: +${NVA_IP//./\\.}( |$)" <<<"$out" && pass "tracepath shows the NVA ($NVA_IP) as a hop" ||
    fail "NVA $NVA_IP not seen in tracepath"

  hdr "NVA: vtysh"
  cmd_bgp

  hdr "Summary"
  if ((FAILURES == 0)); then
    pass "all checks passed"
  else
    printf '%s%d check(s) failed%s\n' "$C_R" "$FAILURES" "$C_0"
    exit 1
  fi
}

cmd_bgp() {
  local ip1
  ip1=$(az network routeserver show -g "$RG" -n "$ARS_NAME" --query 'virtualRouterIps[0]' -o tsv)
  run_on "$NVA_VM" "vtysh -c 'show ip bgp summary'
echo '### show ip bgp (what the NVA originates / installed)'
vtysh -c 'show ip bgp'
echo '### received from ${ip1} (kept by soft-reconfiguration, denied by DENY-ALL)'
vtysh -c 'show ip bgp neighbors ${ip1} received-routes'
echo '### kernel routes'
ip route"
}

# ----------------------------------------------------------------------------
# down / misc
# ----------------------------------------------------------------------------
cmd_down() {
  ensure_login
  if [[ "$(az group exists -n "$RG")" != true ]]; then log "resource group $RG does not exist"; return 0; fi
  az resource list -g "$RG" --query '[].{name:name, type:type}' -o table
  confirm "Delete resource group $RG and everything above?"
  local t0=$SECONDS
  log "deleting $RG (Route Server deletion takes a while)"
  az group delete -n "$RG" --yes
  log "deleted in $(((SECONDS - t0) / 60)) min; billing for the lab has stopped"
}

# --- Serial console access ---------------------------------------------------
# A local sudo user with a password on all three VMs, for the portal Serial
# console (VM -> Help -> Serial console). The password goes through the VMAccess
# extension (encrypted protected settings), never through a run-command script.

valid_console_user() {
  [[ "$1" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "invalid Linux user name: $1"
  [[ "$1" != root ]] || die "pick a non-root user"
}

# read_console_password <user>: CONSOLE_PASSWORD from the environment, or a hidden
# prompt (asked twice). Prints nothing; sets CONSOLE_PASSWORD (may stay empty).
read_console_password() {
  [[ -n "${CONSOLE_PASSWORD:-}" ]] && return 0
  [[ -t 0 ]] || return 0
  local pw2
  read -r -s -p "Serial-console password for '$1' on all VMs (empty = skip): " CONSOLE_PASSWORD; echo
  [[ -z "$CONSOLE_PASSWORD" ]] && return 0
  read -r -s -p "Repeat password: " pw2; echo
  [[ "$CONSOLE_PASSWORD" == "$pw2" ]] || die "passwords do not match"
}

check_console_password() {
  ((${#CONSOLE_PASSWORD} >= 8)) || die "console password too short (min 8 characters)"
}

enable_boot_diagnostics() { # vm (idempotent; managed storage, needed by Serial console)
  [[ "$(az vm show -g "$RG" -n "$1" --query 'diagnosticsProfile.bootDiagnostics.enabled' -o tsv)" == true ]] && return 0
  log "$1: enable boot diagnostics (managed storage)"
  az vm boot-diagnostics enable -g "$RG" -n "$1" -o none
}

apply_console_user() { # user (uses CONSOLE_PASSWORD)
  local user=$1 vm
  for vm in "$NVA_VM" "$VM_A" "$VM_B"; do
    enable_boot_diagnostics "$vm"
    log "$vm: create/update user $user with password (VMAccess extension, ~1 min)"
    az vm user update -g "$RG" -n "$vm" -u "$user" -p "$CONSOLE_PASSWORD" -o none
  done
  for vm in "$NVA_VM" "$VM_A" "$VM_B"; do
    log "$vm: verify $user"
    run_on "$vm" "id $user; sudo -l -U $user | tail -n 1; systemctl is-active serial-getty@ttyS0.service"
  done
  log "Portal: VM -> Help -> Serial console, press Enter, log in as $user"
}

cmd_console_user() {
  ensure_login
  ensure_rg
  local user=${1:-$CONSOLE_USER}
  valid_console_user "$user"
  read_console_password "$user"
  [[ -n "${CONSOLE_PASSWORD:-}" ]] || die "no password: export CONSOLE_PASSWORD or run in a terminal"
  check_console_password
  apply_console_user "$user"
  unset CONSOLE_PASSWORD
}

cmd_status() {
  ensure_login
  ensure_rg
  az resource list -g "$RG" --query '[].{name:name, type:type}' -o table
  az vm list -g "$RG" -d --query '[].{vm:name, ip:privateIps, power:powerState}' -o table
}

usage() { sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; }

main() {
  local cmd=${1:-help}
  [[ $# -gt 0 ]] && shift
  case "$cmd" in
    help | -h | --help) usage; return 0 ;;
  esac
  in_container_or_reexec "$cmd" "$@"
  case "$cmd" in
    login)
      local -a targs=()
      [[ -n "$AZ_TENANT" ]] && targs=(--tenant "$AZ_TENANT")
      az login --use-device-code "${targs[@]}" -o none
      [[ -n "$AZ_SUBSCRIPTION" ]] && az account set --subscription "$AZ_SUBSCRIPTION"
      az account show --query '{subscription:name, id:id, user:user.name}' -o table ;;
    login-sp)
      # Service principal login: not subject to the interactive-sign-in checks
      # of Entra security defaults. The secret is read from the terminal, never
      # stored in a file; az keeps the resulting credential in the Docker volume.
      [[ -n "$AZ_TENANT" && -n "$AZ_CLIENT_ID" ]] || die "set AZ_TENANT and AZ_CLIENT_ID (see README: Login troubleshooting)"
      [[ -t 0 ]] || die "login-sp needs a terminal to read the secret"
      local secret
      read -r -s -p "Client secret for $AZ_CLIENT_ID: " secret; echo
      [[ -n "$secret" ]] || die "empty secret"
      az login --service-principal -u "$AZ_CLIENT_ID" -p "$secret" --tenant "$AZ_TENANT" -o none
      unset secret
      [[ -n "$AZ_SUBSCRIPTION" ]] && az account set --subscription "$AZ_SUBSCRIPTION"
      az account show --query '{subscription:name, id:id, user:user.name}' -o table ;;
    preflight) cmd_preflight ;;
    up)     cmd_up ;;
    test)   cmd_test ;;
    down)   cmd_down ;;
    status) cmd_status ;;
    console-user) cmd_console_user "$@" ;;
    routes) ensure_login; effective_routes "${1:-$VM_A}" ;;
    bgp)    ensure_login; cmd_bgp ;;
    ars)    ensure_login
            echo "## learned from NVA"; ars_learned --query 'values(@)[]' -o table
            echo "## advertised to NVA"; ars_advertised --query 'values(@)[]' -o table ;;
    nva)    [[ $# -ge 1 ]] || die "usage: ./lab.sh nva '<shell command>'"; run_on "$NVA_VM" "$*" ;;
    run)    [[ $# -ge 2 ]] || die "usage: ./lab.sh run <vm> '<shell command>'"; local vm=$1; shift; run_on "$vm" "$*" ;;
    az)     az "$@" ;;
    shell)  bash ;;
    *)      usage; die "unknown command: $cmd" ;;
  esac
}

main "$@"
