# AZ-700 super lab: step-by-step guide for the Azure portal

This guide builds the whole super lab from [SUPER-LAB.md](SUPER-LAB.md) by hand in the Azure
portal, in the order that works. The head office already runs on your VPS ([hq/](hq/README.md)).

**Before you start, read this:**

- **Costs.** Parts A to C are free or cents. From Part D on, things bill by the hour. Each part
  starts with its cost. Part N says how to pause and delete.
- **Portal labels change.** I checked every setting against the current Azure CLI and Microsoft
  Learn, not against the live portal. If a label reads slightly differently, match it by
  meaning; each important setting also names the CLI flag in brackets so you can confirm with
  `az ... --help` in Cloud Shell.
- **Cloud Shell.** A few things can't be seen or done in the portal (for example, Route Server's
  learned routes). Those steps use Cloud Shell (the `>_` icon in the portal's top bar, Bash).
- **Order matters.** Some steps depend on earlier ones (for example, a spoke can only "use the
  remote gateway" once the gateway exists). Follow the parts in order the first time.

## Contents

- Part A: preparation (budget, resource groups, names, values sheet)
- Part B: virtual networks and peerings (free)
- Part C: virtual machines
- Part D: core connectivity: VPN gateway, head office tunnels, Route Server, core router
- Part E: Azure Firewall, route tables, regional routers
- Part F: DNS: Private Resolver, private zones, hybrid DNS
- Part G: private access: private endpoint, Private Link service, service endpoints
- Part H: application delivery: Application Gateway, load balancers, global load balancer, Front Door, Traffic Manager
- Part I: security: NSGs and ASGs, Bastion, Virtual Network Manager, Firewall Premium, DDoS
- Part J: monitoring: flow logs, Traffic Analytics, Connection Monitor, alerts
- Part K: point-to-site VPN for your laptop
- Part L: Fabrikam: Virtual WAN with a secured hub
- Part M: failure drills
- Part N: pause, stop and delete
- Appendix: router commands, values sheet

---

## Part A: preparation

### A1. Budget with email alerts (do this first)

Your subscription is pay-as-you-go with no spending limit.

1. Portal → **Cost Management + Billing** → **Cost Management** → **Budgets** → **+ Add**.
2. Scope: your subscription. Name `budget-az700`. Reset period: Monthly. Amount: e.g. 60 (EUR).
3. Alert conditions: Actual 33 %, Actual 66 %, Actual 100 %, Forecasted 100 %.
4. Alert recipients: your email. Create.

Budgets only send emails; they never stop anything. Deleting resources (Part N) is what stops cost.

### A1b. Resource providers

A new pay-as-you-go subscription has only a few resource providers registered. The portal
usually registers one the first time you create that kind of resource, but not always, and the
error is misleading (a storage account fails with **"SubscriptionNotFound"**). Check once:
**Subscriptions → your subscription → Settings → Resource providers** and make sure these show
**Registered** (select → Register): `Microsoft.Network`, `Microsoft.Compute`, `Microsoft.Storage`,
`Microsoft.Cdn` (Front Door), `Microsoft.Insights`, `Microsoft.OperationalInsights`,
`Microsoft.OperationsManagement` (Traffic Analytics).

### A2. Resource groups

Create these (portal → **Resource groups** → **+ Create**). Add the tag `lab = az700` to each.

| Resource group | Region | Holds |
|---|---|---|
| `rg-contoso-core` | Sweden Central | core hub, gateways, firewall, resolver, core VMs, Log Analytics |
| `rg-contoso-fr` | France Central | France hub, web spoke, Application Gateway |
| `rg-contoso-uk` | UK West | UK hub, web spoke |
| `rg-contoso-es` | Spain Central | Spain hub, app and data spokes, Private Link service |
| `rg-contoso-global` | North Europe | global load balancer, Front Door, Traffic Manager |
| `rg-partner` | France Central | partner VNet and VM |
| `rg-fabrikam` | Italy North | Fabrikam Virtual WAN |

Deleting a resource group deletes everything in it, which makes clean-up per site easy.

### A3. Log Analytics workspace

Portal → **Log Analytics workspaces** → **+ Create**: resource group `rg-contoso-core`, name
`law-contoso`, region Sweden Central. Pricing is per GB ingested; the lab stays small, but
remember flow logs and firewall logs add up if left running for weeks.

### A4. Values sheet

Copy the table in the Appendix somewhere handy. You'll fill in IPs that Azure assigns (gateway
public IPs, Route Server IPs, the firewall's private IP...) and reuse them in later steps.

---

## Part B: virtual networks and peerings (free)

### B1. How to create each VNet

Portal → **Virtual networks** → **+ Create**:

- **Basics:** resource group and region from the table below, name from the table.
- **Security:** leave Bastion, Firewall and DDoS off here (they're added in later parts).
- **IP addresses:** delete the default address space and subnet, add the address space from the
  table, then add each subnet. For every subnet:
  - **Untick "Enable private subnet"** (keep default outbound access). New VNets are private by
    default since 2026; without outbound access the VMs can't install packages before the
    firewall exists. (`az network vnet subnet create --default-outbound true`)
  - Subnets marked "delegate" get **Subnet delegation: Microsoft.Network/dnsResolvers**.
  - Leave NSG and route table empty for now.
- **Tags:** `lab = az700`, `company = contoso` (or `fabrikam`, `partner`).

### B2. The VNets

**Core, Sweden Central, `rg-contoso-core`**

| VNet | Address space | Subnets |
|---|---|---|
| `vnet-core-hub` | 10.0.0.0/16 | `GatewaySubnet` 10.0.0.0/27 · `RouteServerSubnet` 10.0.0.64/26 · `AzureFirewallSubnet` 10.0.0.128/26 · `AzureBastionSubnet` 10.0.0.192/26 · `snet-nva` 10.0.1.0/24 · `snet-dns-in` 10.0.2.0/28 (delegate) · `snet-dns-out` 10.0.2.16/28 (delegate) · `snet-test` 10.0.3.0/24 |
| `vnet-core-shared` | 10.1.0.0/16 | `snet-pe` 10.1.0.0/24 |

The four subnets with fixed names must be spelled exactly like that; Azure looks for them by name.
In the portal, pick them through the subnet "purpose" list (Virtual Network Gateway, Route Server,
Azure Firewall, Azure Bastion) so the name is filled in for you.

**France Central, `rg-contoso-fr`**

| VNet | Address space | Subnets |
|---|---|---|
| `vnet-fr-hub` | 10.16.0.0/16 | `snet-nva` 10.16.0.0/24 |
| `vnet-fr-web` | 10.17.0.0/16 | `snet-appgw` 10.17.0.0/24 · `snet-web` 10.17.1.0/24 |

**UK West, `rg-contoso-uk`**

| VNet | Address space | Subnets |
|---|---|---|
| `vnet-uk-hub` | 10.32.0.0/16 | `snet-nva` 10.32.0.0/24 |
| `vnet-uk-web` | 10.33.0.0/16 | `snet-web` 10.33.1.0/24 |

**Spain Central, `rg-contoso-es`**

| VNet | Address space | Subnets |
|---|---|---|
| `vnet-es-hub` | 10.48.0.0/16 | `snet-nva` 10.48.0.0/24 |
| `vnet-es-app` | 10.49.0.0/16 | `snet-app` 10.49.1.0/24 · `snet-pls` 10.49.2.0/24 |
| `vnet-es-data` | 10.50.0.0/16 | `snet-data` 10.50.1.0/24 |

**Partner, France Central, `rg-partner`**

| VNet | Address space | Subnets |
|---|---|---|
| `vnet-partner` | 10.17.0.0/16 (same as `vnet-fr-web`, on purpose) | `snet-default` 10.17.1.0/24 |

Fabrikam's network is created in Part L (a Virtual WAN hub isn't a normal VNet).

### B3. Peerings

Create peerings from one side; the portal creates both directions in one go. Open the first VNet
→ **Settings → Peerings** → **+ Add**. The page has two halves: "Remote virtual network summary"
(settings for the other VNet's side) and "Local virtual network summary" (this VNet's side).

**Regional hubs to the core.** From `vnet-core-hub`, add three peerings (`core-to-fr` /
`fr-to-core`, and the same for `uk` and `es`), remote VNet `vnet-fr-hub` etc. On **both** sides:

- Allow access to the other VNet: **on** (`--allow-vnet-access`)
- Allow forwarded traffic from the other VNet: **on** (`--allow-forwarded-traffic`)
- Gateway / Route Server options: **off** on both sides. The regional hubs reach the head office
  through the firewall (Part E), not through the gateway, so they must not learn gateway or
  Route Server routes.

Cross-region peering is "global VNet peering"; the portal handles it the same way.

**Regional spokes to their hub.** From `vnet-fr-hub`: peer with `vnet-fr-web`. From
`vnet-uk-hub`: with `vnet-uk-web`. From `vnet-es-hub`: with `vnet-es-app` and with
`vnet-es-data`. Same settings: access on, forwarded traffic on, gateway options off.

**Core shared spoke.** `vnet-core-hub` ↔ `vnet-core-shared` is created in **Part D3**, because it
uses the VPN gateway and Route Server, which must exist first.

**Partner:** no peering. The partner reaches Contoso only through Private Link (Part G).

### B4. Check

`vnet-core-hub` → Peerings shows three peerings as **Connected**. Each regional hub shows the core
plus its spokes. Peering is free; traffic over it is billed per GB (cents in this lab).

---

## Part C: virtual machines

Cost: about $0.065/h per VM. 13 VMs ≈ $0.85/h. You can stop (deallocate) VMs between sessions.

### C1. Settings shared by every VM

Portal → **Virtual machines** → **+ Create** → **Azure virtual machine**:

- **Basics:** image **Ubuntu Server 24.04 LTS - x64 Gen2**. Size **Standard_F1als_v7**
  (1 vCPU, 2 GiB). If a region doesn't offer it, pick another 1-vCPU F-series v7 size. No
  availability zone needed.
  - Authentication: SSH public key (let the portal generate a key pair and download it once), or
    a password if you prefer the serial console / Bastion with password.
  - Public inbound ports: **None**.
- **Disks:** OS disk **Standard SSD**, delete with VM. v7 sizes use the **NVMe** disk controller;
  if the portal asks, choose NVMe (`--disk-controller-type NVMe`).
- **Networking:** VNet and subnet from the table. **Public IP: None.** NIC network security group:
  **None** (NSGs come in Part I, on subnets). Delete NIC when VM is deleted: on.
- **Management / Monitoring:** boot diagnostics **with managed storage account** (needed for the
  serial console).
- **Advanced → Custom data:** paste the cloud-init file named in the table (from
  [azure/](azure/)), or leave empty.
- **Tags:** `lab = az700`.

After each VM is created, make its private IP **static**: VM → **Networking** → click the network
interface → **IP configurations** → `ipconfig1` → Allocation **Static**, IP from the table → Save.

### C2. The VMs

| VM | Resource group | VNet / subnet | Static IP | Custom data | Router? |
|---|---|---|---|---|---|
| `core-rtr` | rg-contoso-core | vnet-core-hub / snet-nva | 10.0.1.4 | none | yes |
| `core-test` | rg-contoso-core | vnet-core-hub / snet-test | 10.0.3.4 | cloud-init-tools.yaml | |
| `fr-rtr` | rg-contoso-fr | vnet-fr-hub / snet-nva | 10.16.0.4 | none | yes |
| `fr-web1` | rg-contoso-fr | vnet-fr-web / snet-web | 10.17.1.4 | cloud-init-web.yaml | |
| `fr-web2` | rg-contoso-fr | vnet-fr-web / snet-web | 10.17.1.5 | cloud-init-web.yaml | |
| `uk-rtr` | rg-contoso-uk | vnet-uk-hub / snet-nva | 10.32.0.4 | none | yes |
| `uk-web1` | rg-contoso-uk | vnet-uk-web / snet-web | 10.33.1.4 | cloud-init-web.yaml | |
| `uk-web2` | rg-contoso-uk | vnet-uk-web / snet-web | 10.33.1.5 | cloud-init-web.yaml | |
| `es-rtr` | rg-contoso-es | vnet-es-hub / snet-nva | 10.48.0.4 | none | yes |
| `es-app1` | rg-contoso-es | vnet-es-app / snet-app | 10.49.1.4 | cloud-init-web.yaml | |
| `es-data1` | rg-contoso-es | vnet-es-data / snet-data | 10.50.1.4 | cloud-init-tools.yaml | |
| `partner-vm` | rg-partner | vnet-partner / snet-default | 10.17.1.4 | cloud-init-tools.yaml | |

`partner-vm` has the same IP as `fr-web1`. That's the overlap Private Link solves (Part G).

### C3. Routers: enable IP forwarding on the NIC

For the four routers (`core-rtr`, `fr-rtr`, `uk-rtr`, `es-rtr`): VM → Networking → network
interface → **IP configurations** → **Enable IP forwarding: on** → Save
(`az network nic update --ip-forwarding true`). Without this Azure drops packets the router
forwards for other machines. The OS side is configured in Part D/E by the router script.

### C4. Check

Each web VM: **Run command** (VM → Operations → Run command → RunShellScript) with
`curl -s localhost` → shows the VM's name and region. If cloud-init hasn't finished yet, wait a
few minutes. You can also use **Help → Serial console** (needs a password user).

---

## Part D: core connectivity

Cost while running: VPN gateway $0.21/h + $0.015/h per connection; Route Server $0.45/h;
public IPs $0.005/h each. The gateway takes 30-45 minutes to create, Route Server 15-30 minutes:
start both, then do other steps while they deploy.

### D1. VPN gateway (active-active, BGP)

Portal → **Virtual network gateways** → **+ Create**:

- Name `vpngw-core`, region Sweden Central, gateway type **VPN**, SKU **VpnGw1AZ**
  (zone-redundant; non-AZ SKUs are being retired). Generation: the portal's default for the SKU.
- Virtual network `vnet-core-hub` (it finds `GatewaySubnet`).
- Public IP: create new `pip-vpngw-core-1` (Standard, static).
- **Active-active mode: Enabled** → second public IP: new `pip-vpngw-core-2`
  (`--public-ip-addresses` with two IPs). Required because Route Server shares this VNet.
- **Configure BGP: Enabled**, **ASN 65515** (the default; must stay 65515 next to Route Server).
  Leave custom APIPA addresses empty.
- Create. Continue with D2 while it deploys.

### D2. Route Server

Portal → search **Route Servers** → **+ Create**:

- Resource group `rg-contoso-core`, name `ars-core`, region Sweden Central, VNet
  `vnet-core-hub`, subnet `RouteServerSubnet`.
- Public IP: new `pip-ars-core` (Standard; Route Server uses it only for Azure's management,
  never for your traffic).
- Create. When done: **Settings → Configuration** → **Branch-to-branch: Enabled**
  (`az network routeserver update --allow-b2b-traffic true`). This lets the VPN gateway and the
  core router exchange routes through Route Server.
- **Overview** shows **Peer IPs** (two addresses in 10.0.0.64/26, typically 10.0.0.68 and
  10.0.0.69) and **ASN 65515**. Write both IPs in the values sheet.

### D3. Core shared spoke peering (after D1 and D2 have finished)

`vnet-core-hub` → Peerings → **+ Add**, remote `vnet-core-shared`:

- Both sides: allow access **on**, forwarded traffic **on**.
- Hub side (`vnet-core-hub`): **allow the gateway or Route Server in vnet-core-hub to forward
  traffic to vnet-core-shared** (`--allow-gateway-transit`) **on**.
- Spoke side (`vnet-core-shared`): **enable vnet-core-shared to use vnet-core-hub's remote
  gateway or Route Server** (`--use-remote-gateways`) **on**.

This is the classic hub-and-spoke: the spoke uses the hub's gateway and receives Route Server
routes. (The regional hubs deliberately don't; they go through the firewall.)

### D4. Gateway values for the head office

`vpngw-core` → **Settings → Configuration**. For each instance note: **public IP** and **default
BGP IP address** (in GatewaySubnet, e.g. 10.0.0.4 and 10.0.0.5). Same order: instance 0, then
instance 1. Cloud Shell alternative:

```bash
az network vnet-gateway show -g rg-contoso-core -n vpngw-core \
  --query "bgpSettings.bgpPeeringAddresses[].{ip:tunnelIpAddresses[0], bgp:defaultBgpIpAddresses[0]}" -o table
```

### D5. Local network gateway (the head office as Azure sees it)

Portal → **Local network gateways** → **+ Create**:

- Resource group `rg-contoso-core`, region Sweden Central, name `lng-hq`.
- Endpoint: **IP address** = your **VPS public IP**.
- Address space: **192.168.255.1/32** only. With BGP, the address space needs just the BGP peer
  address; real prefixes are learned through BGP.
- **Advanced → Configure BGP settings: Yes**, ASN **65010**, BGP peer IP **192.168.255.1**.

### D6. Connection head office ↔ core

`vpngw-core` → **Settings → Connections** → **+ Add**:

- Name `cn-core-hq`, type **Site-to-site (IPsec)**, local network gateway `lng-hq`.
- **Shared key (PSK):** a random 32-character string of letters and digits. Generate one on the
  VPS: `head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32`. Keep it for hq.env.
- IKE protocol **IKEv2**. **Enable BGP: on**. Use policy-based traffic selectors: **off**.
- **IPsec / IKE policy: Custom** (must match the head office exactly):
  - IKE phase 1: encryption **AES256**, integrity **SHA256**, DH group **DHGroup14**
  - IKE phase 2: IPsec encryption **GCMAES256**, IPsec integrity **GCMAES256**, PFS group **PFS2048**
  - SA lifetime: defaults (27000 s / 102400000 KB)
- DPD timeout 45 s, connection mode **Default** (both sides may start the tunnel).

### D7. Start the head office in Azure mode

On the VPS:

```bash
cd ~/projects/azure-lab/super-lab/hq
cp hq.env.example hq.env        # then edit hq.env:
#   PSK=<the shared key from D6>
#   IKE_LOCAL_ID=<VPS public IP>
#   PEER_IPS=<instance 0 public IP>,<instance 1 public IP>       (from D4)
#   PEER_BGP_IPS=<instance 0 BGP IP>,<instance 1 BGP IP>         (from D4)
#   AZURE_DNS_IP=  (leave empty until Part F)
./hq.sh down                     # if the local test stack is still running
./hq.sh up azure                 # opens UDP 500/4500 for the two gateway IPs only (asks sudo)
./hq.sh test
```

In the portal: `cn-core-hq` → status **Connected** (may take a minute). `vpngw-core` →
**Monitoring → BGP peers**: peer 192.168.255.1 (ASN 65010) **Connected** on both instances, and
the learned route 192.168.10.0/24. On the VPS, `./hq.sh vtysh` → `show ip bgp` lists 10.0.0.0/16
from Azure.

### D8. Core router and Route Server peering

1. Configure `core-rtr` with the router script: VM → **Run command → RunShellScript**. Paste this
   header line (with your Route Server IPs from D2), then the whole content of
   [azure/router-setup.sh](azure/router-setup.sh):

   ```bash
   set -- core-rtr 65100 10.0.1.1 - 10.0.0.68/65515/deny/all,10.0.0.69/65515/deny/all,10.16.0.4/65110/accept/all,10.32.0.4/65120/accept/all,10.48.0.4/65130/accept/all
   ```

   Meaning: AS 65100; it announces nothing of its own; it peers with both Route Server
   instances (accepting nothing from them, so it never installs routes that point at itself) and
   with the three regional routers (accepting their region summaries and passing them on). The
   regional sessions stay down until Part E.

2. Route Server → **Settings → Peers** → **+ Add**: name `core-rtr`, ASN **65100**, IPv4
   **10.0.1.4** (`az network routeserver peering create`).
3. Check after a minute: Run command on `core-rtr`: `vtysh -c 'show ip bgp summary'` → both
   Route Server peers **Established**. Then
   `vtysh -c 'show ip bgp neighbors 10.0.0.68 received-routes'`: Route Server sends the head
   office prefix 192.168.10.0/24 (learned from the VPN gateway, thanks to branch-to-branch).

### D9. Route table for the core router subnet

Portal → **Route tables** → **+ Create**: `rt-core-nva`, Sweden Central, **Propagate gateway
routes: No** (`--disable-bgp-route-propagation true`). No routes. Associate it with
`vnet-core-hub / snet-nva` (route table → Subnets → + Associate). This keeps Route Server's
routes (which point at the core router) off the router's own subnet.

---

## Part E: Azure Firewall, route tables, regional routers

Cost: Firewall Standard $1.25/h (stoppable, Part N), NAT gateway about $0.045/h.

### E1. Firewall policy

Portal → **Firewall Policies** → **+ Create**: `fwp-contoso`, `rg-contoso-core`, Sweden Central,
policy tier **Standard**. Threat intelligence mode: **Alert and deny**. Then **Rule collections**
→ add a rule collection group `rcg-lab` (priority 200) with:

1. **Network** rule collection `net-internal`, priority 100, action **Allow**. Rule
   `contoso-any`: source 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16; protocol Any; destination
   addresses the same three; ports `*`. (A lab-wide "allow internal" rule. Tighten it in the
   drills.)
2. **Network** rule collection `net-platform`, priority 110, **Allow**:
   - `azure-443`: source 10.0.0.0/8, TCP 443, destination type **Service tag** `AzureCloud`
     (lets Run command and the VM agent report back).
   - `ntp`: source 10.0.0.0/8, UDP 123, destination `*`.
3. **Application** rule collection `app-internet`, priority 300, **Allow**:
   - `os-updates`: source 10.0.0.0/8, protocols `http:80,https:443`, target FQDNs
     `*.ubuntu.com, *.canonical.com, *.launchpad.net, azure.archive.ubuntu.com`
   - `test-sites`: source 10.0.0.0/8, `http:80,https:443`, FQDNs `ifconfig.me, example.com,
     www.microsoft.com`

Everything else is denied by default. That's what you'll see in the logs.

### E2. Firewall

Portal → **Firewalls** → **+ Create**: `fw-core`, `rg-contoso-core`, Sweden Central, tier
**Standard**, management: **Use a Firewall Policy** → `fwp-contoso`. VNet: **use existing**
`vnet-core-hub`. Public IP: new `pip-fw-core`. Forced tunneling: off. Create (about 10 minutes).

**Overview** → note the **private IP** (normally **10.0.0.132**; the rest of this guide assumes
that value; if yours differs, use yours everywhere below).

**Diagnostic settings** → **+ Add**: all log categories, destination `law-contoso`,
**Resource specific** tables.

### E3. NAT gateway on the firewall subnet

Portal → **NAT gateways** → **+ Create**: `nat-core`, Sweden Central, new public IP
`pip-nat-core`, subnet `vnet-core-hub / AzureFirewallSubnet`. The firewall then uses the NAT
gateway for internet SNAT, which gives far more source ports than its own IP.

### E4. Configure the regional routers

Same as D8: Run command on each router, header line then
[azure/router-setup.sh](azure/router-setup.sh). Each announces its region's summary to the core
router:

```bash
set -- fr-rtr 65110 10.16.0.1 10.16.0.0/12 10.0.1.4/65100/accept/all
set -- uk-rtr 65120 10.32.0.1 10.32.0.0/12 10.0.1.4/65100/accept/all
set -- es-rtr 65130 10.48.0.1 10.48.0.0/12 10.0.1.4/65100/accept/all
```

(Use one line per router.) Do this **before** E5: the routers still have default internet
access to install FRR.

Check on `core-rtr`: `vtysh -c 'show ip bgp summary'` → five peers Established; `show ip bgp`
→ 10.16.0.0/12, 10.32.0.0/12, 10.48.0.0/12. In Cloud Shell:

```bash
az network routeserver peering list-learned-routes -g rg-contoso-core --routeserver ars-core -n core-rtr -o json
az network vnet-gateway list-learned-routes -g rg-contoso-core -n vpngw-core -o table
```

Route Server learned the three summaries from the core router and passed them to the VPN
gateway. On the VPS, `./hq.sh vtysh` → `show ip bgp` now lists them too: the head office knows
every region.

### E5. Route tables (static routing through the firewall)

Create each route table in the region of the subnets it serves (route tables are regional).
"VA" = next hop type **Virtual appliance**.

| Route table | Region | Propagate gateway routes | Routes | Associate with |
|---|---|---|---|---|
| `rt-core-gateway` | Sweden Central | **Yes** (required on GatewaySubnet) | 10.16.0.0/12, 10.32.0.0/12, 10.48.0.0/12, 10.1.0.0/16 → VA 10.0.0.132 | `vnet-core-hub / GatewaySubnet` |
| `rt-core-fw` | Sweden Central | **Yes** | 0.0.0.0/0 → **Internet**; 10.16.0.0/12 → VA 10.16.0.4; 10.32.0.0/12 → VA 10.32.0.4; 10.48.0.0/12 → VA 10.48.0.4 | `vnet-core-hub / AzureFirewallSubnet` |
| `rt-core-workload` | Sweden Central | Yes | 10.16.0.0/12, 10.32.0.0/12, 10.48.0.0/12, 10.1.0.0/16 → VA 10.0.0.132 | `vnet-core-hub / snet-test` (and `snet-dns-in`, `snet-dns-out` if the portal allows it on delegated subnets) |
| `rt-core-shared` | Sweden Central | **No** | 0.0.0.0/0 → VA 10.0.0.132 | `vnet-core-shared / snet-pe` |
| `rt-fr-nva` | France Central | No | 0.0.0.0/0 → VA 10.0.0.132 | `vnet-fr-hub / snet-nva` |
| `rt-fr-web` | France Central | No | 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 → VA 10.16.0.4 | `vnet-fr-web / snet-web` |
| `rt-uk-nva` | UK West | No | 0.0.0.0/0 → VA 10.0.0.132 | `vnet-uk-hub / snet-nva` |
| `rt-uk-web` | UK West | No | 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 → VA 10.32.0.4 | `vnet-uk-web / snet-web` |
| `rt-es-nva` | Spain Central | No | 0.0.0.0/0 → VA 10.0.0.132 | `vnet-es-hub / snet-nva` |
| `rt-es-spokes` | Spain Central | No | 0.0.0.0/0 → VA 10.48.0.4 | `vnet-es-app / snet-app`, `vnet-es-data / snet-data` |

Why each one:

- **GatewaySubnet:** traffic arriving from the head office (and later point-to-site users) for
  the regions and the shared spoke goes to the firewall. Route Server also offers routes for the
  regions (pointing at the core router); a UDR for the **same prefix** beats a BGP route, so the
  firewall wins. Never put 0.0.0.0/0 on GatewaySubnet and never disable propagation there.
- **AzureFirewallSubnet:** a route table here must contain 0.0.0.0/0 → Internet. The three
  region routes send inspected traffic on to the right regional router (across global peering:
  a next hop in a peered VNet is allowed). Propagation stays on so the firewall learns the head
  office routes from the gateway.
- **Core workload subnets:** same idea as GatewaySubnet, so replies go back through the firewall
  (otherwise Route Server's routes would send them to the core router: asymmetric, and the
  firewall drops half-seen TCP connections).
- **Regional router subnets:** everything leaves the region through the firewall.
- **Web spokes (France, UK):** only private ranges go to the regional router. Internet stays local,
  because these spokes host public endpoints (Part H): a public load balancer's replies must
  leave the same way the requests came in. This is the "local breakout" variant.
- **Spain spokes:** everything (internet included) goes through the router and then the
  firewall: "central breakout".
- **No route table** on `snet-appgw` (Application Gateway v2 doesn't support 0.0.0.0/0 to an
  appliance), on `RouteServerSubnet` (not allowed) or on `AzureBastionSubnet` (not allowed).

**Private endpoint subnet:** `vnet-core-shared` → Subnets → `snet-pe` → **Private endpoint
network policy: Route tables** (enable). Without it, private endpoints ignore UDRs and replies
would bypass the firewall.

### E6. Check the data path

- **Effective routes:** VM → Networking → NIC → **Help → Effective routes**. On `fr-web1`:
  10.0.0.0/8 → Virtual appliance 10.16.0.4 (user), 10.16.0.0/16 and 10.17.0.0/16 VNet/peering
  routes. On the core `GatewaySubnet` you can't open a NIC; use **Network Watcher → Next hop**
  from `core-test` instead.
- **Ping across regions:** Run command on `fr-web1`: `ping -c3 10.33.1.4` and
  `tracepath -n 10.33.1.4`. Expected hops: 10.16.0.4 (fr-rtr), then usually no visible firewall
  hop (Azure Firewall doesn't answer traceroute), then 10.32.0.4 (uk-rtr), then 10.33.1.4.
- **Head office to Azure:** on the VPS: `./hq.sh sh client` → `ping 10.17.1.4`.
- **Firewall logs:** `law-contoso` → Logs: `AZFWNetworkRule | take 50`. You see the flows,
  rule `contoso-any` allowed them.
- **Central internet:** Run command on `es-app1`: `curl -s ifconfig.me` → shows `pip-nat-core`'s
  IP. On `fr-web1` (local breakout) it shows a different, Azure default outbound IP.

---

## Part F: DNS

Cost: DNS Private Resolver about $0.18-0.25/h per endpoint (two endpoints; check the pricing
page); private zones $0.50/month each.

### F1. Private DNS zones

Portal → **Private DNS zones** → **+ Create** in `rg-contoso-core` (zones are global):

1. `azure.contoso.internal`. Then **Virtual network links** → **+ Add** one link per Contoso VNet
   (`vnet-core-hub`, `vnet-core-shared`, `vnet-fr-hub`, `vnet-fr-web`, `vnet-uk-hub`,
   `vnet-uk-web`, `vnet-es-hub`, `vnet-es-app`, `vnet-es-data`) with **Enable auto
   registration: on**. Every VM then gets a name like `fr-web1.azure.contoso.internal`
   automatically. (A VNet can have only one auto-registration zone.)
2. `privatelink.blob.core.windows.net` is created in Part G by the private endpoint wizard. After
   that, link it to `vnet-core-hub` (no auto registration).

### F2. DNS Private Resolver

Portal → **DNS private resolvers** → **+ Create**: `dnspr-core`, `rg-contoso-core`, Sweden
Central, VNet `vnet-core-hub`.

- **Inbound endpoints:** `in-core`, subnet `snet-dns-in`, IP **dynamic** (gets 10.0.2.4) or
  static 10.0.2.4.
- **Outbound endpoints:** `out-core`, subnet `snet-dns-out`.
- **Ruleset:** create `dnsfrs-core`, add rule `onprem`: domain **`onprem.contoso.internal.`**
  (with the trailing dot), state Enabled, destination **192.168.10.53 port 53** (the head office
  dnsmasq). Link the ruleset to **`vnet-core-hub`**.
  (Don't use a `.local` domain for this: Ubuntu's resolver treats `.local` as multicast DNS and
  never sends it to a DNS server, so lookups fail with SERVFAIL even though the resolver works.)

How it works: every VNet will use the inbound endpoint (10.0.2.4) as its DNS server. The resolver
answers from the private zones linked to `vnet-core-hub`, and forwards `onprem.contoso.internal`
through the outbound endpoint to the head office (via the VPN). Rulesets can only be linked to
VNets in their own region, which is why everything points at the central inbound endpoint.

### F3. Point all Contoso VNets at the resolver

For each Contoso VNet (core, France, UK, Spain): VNet → **Settings → DNS servers** → **Custom**
→ `10.0.2.4` → Save. Then restart the VMs (or run `sudo systemctl restart systemd-networkd`) so
they pick up the new DNS server.

Leave `vnet-partner` on Azure-provided DNS.

### F4. Head office uses the resolver

On the VPS, in `hq/hq.env`: `AZURE_DNS_IP=10.0.2.4` (zones are already listed in the example),
then `./hq.sh down && ./hq.sh up azure`.

### F5. Check

- Azure → head office: Run command on `fr-web1`: `dig +short dc01.onprem.contoso.internal` →
  192.168.10.53.
- Azure → Azure: `dig +short uk-web1.azure.contoso.internal` → 10.33.1.4.
- Head office → Azure: `./hq.sh sh client` → `dig +short fr-web1.azure.contoso.internal` →
  10.17.1.4.

The DNS queries cross the firewall (`contoso-any` allows them). For the drills: a rule that
blocks UDP 53 breaks name resolution in all regions at once.

---

## Part G: private access

### G1. Storage account with a private endpoint (core)

1. **Storage accounts** → **+ Create**: `rg-contoso-core`, name `stcontoso<random digits>`,
   Sweden Central, Standard, LRS. **Networking:** public network access **Disabled**. Create.
2. Storage account → **Networking → Private endpoint connections** → **+ Private endpoint**:
   name `pe-stcontoso-blob`, region Sweden Central, target sub-resource **blob**, VNet
   `vnet-core-shared`, subnet `snet-pe`. **Integrate with private DNS zone: Yes** (creates
   `privatelink.blob.core.windows.net` in `rg-contoso-core`).
3. Link the zone to `vnet-core-hub` (F1 step 2), so the resolver can answer for it.
4. Check from `es-app1` (Run command): `dig +short stcontoso<digits>.blob.core.windows.net` →
   a CNAME to `...privatelink.blob.core.windows.net` and **10.1.0.4**. From the head office
   client: the same name resolves to 10.1.0.4 through the tunnel.

### G2. Private Link service (Spain) and the partner

1. **Internal load balancer** for the Spain app: **Load balancers** → **+ Create**:
   `lb-es-app`, `rg-contoso-es`, Spain Central, SKU **Standard**, type **Internal**.
   Frontend `fe-app`: VNet `vnet-es-app`, subnet `snet-app`, static IP **10.49.1.10**.
   Backend pool `be-app`: add `es-app1`. Health probe `hp-http` HTTP port 80 path `/health`.
   Load balancing rule `lbr-http`: TCP 80 → 80, probe `hp-http`.
2. **Private Link service:** **Private Link Center** → **Private link services** → **+ Create**:
   `pls-es-app`, `rg-contoso-es`, Spain Central. Outbound settings: load balancer `lb-es-app`,
   frontend `fe-app`, **source NAT subnet `snet-pls`** (the portal turns off the subnet's Private
   Link service network policy for you), NAT IP: 1 dynamic. Access security: **Role-based access
   control only**. Create, then note its **Alias** (Overview).
3. **Private endpoint in the partner:** Private Link Center → **Private endpoints** → **+
   Create**: `pe-partner-esapp`, `rg-partner`, **France Central**. Resource: **Connect to an
   Azure resource by resource ID or alias** → paste the alias. VNet `vnet-partner`, subnet
   `snet-default`. Request message: "partner access".
4. **Approve:** `pls-es-app` → **Private endpoint connections** → select it → **Approve**.
5. Check: `pe-partner-esapp` → Overview shows its IP (e.g. 10.17.1.5). Run command on
   `partner-vm`: `curl -s http://10.17.1.5` → the `es-app1` page. The partner's own range
   overlaps Contoso's (`10.17.0.0/16`), yet it works: the partner only ever talks to its own
   private endpoint, and Azure NATs the traffic into Spain. On `es-app1`,
   `tail /var/log/nginx/access.log` shows the source as the NAT IP from `snet-pls`.

### G3. Service endpoints and a service endpoint policy (Spain data spoke)

1. Storage account `stesdata<digits>` in `rg-contoso-es`, Spain Central, Standard LRS.
   **Networking:** public network access **Enabled from selected virtual networks and IP
   addresses** → add existing VNet `vnet-es-data` / `snet-data` (the portal offers to enable the
   **Microsoft.Storage** service endpoint on the subnet; accept).
2. Create a container `test`, upload any small file, and generate a **SAS URL** for it
   (file → Generate SAS → read, 1 day).
3. From `es-data1`: `curl -s -o /dev/null -w '%{http_code}\n' '<SAS URL>'` → **200**.
   From `fr-web1`: **403** (AuthorizationFailure): the storage firewall only admits `snet-data`.
   Effective routes on `es-data1` now show a **VirtualNetworkServiceEndpoint** route for Storage
   that is more specific than the 0.0.0.0/0 UDR: storage traffic skips the firewall.
4. **Service endpoint policy:** create a second storage account `stother<digits>` (public access
   enabled) **also in Spain Central**, with its own container, file and SAS URL. It must be in the
   same region: the service endpoint only covers storage in the VNet's region, so an account
   elsewhere would go through the firewall and be blocked there, which proves nothing about the
   policy. Then **Service endpoint policies** →
   **+ Create** `sep-es-data`, Spain Central, resource: **only `stesdata<digits>`**. Associate it
   with `vnet-es-data / snet-data`. Now from `es-data1`: `stesdata` SAS URL → 200, `stother` SAS
   URL → **403**: the policy stops data being copied to other accounts (data exfiltration
   protection).

---

## Part H: application delivery

Cost: Application Gateway WAF v2 $0.468/h + capacity units (stoppable); Standard load
balancers about $0.025/h each; global load balancer similar; Front Door Standard $35/month
base (prorated); Traffic Manager cents.

### H1. Application Gateway with WAF (France)

1. **WAF policy:** **Web Application Firewall policies (WAF)** → **+ Create**: policy for
   **Regional WAF (Application Gateway)**, `wafp-fr`, `rg-contoso-fr`, France Central, policy
   mode **Prevention**, managed rule set **DRS 2.1** (default). **Custom rules** → add
   `blockattack` (custom rule names allow letters and digits only): priority 10, match type String, variable **QueryString**, operator Contains,
   value `attack`, action **Deny**.
2. **Application Gateway:** **Application gateways** → **+ Create**: `agw-fr`, `rg-contoso-fr`,
   France Central, tier **WAF V2**, autoscaling min 0 max 2, WAF policy `wafp-fr`, VNet
   `vnet-fr-web`, subnet `snet-appgw`.
   - Frontends: **Public**, new IP `pip-agw-fr`, with **DNS name label** `contoso-fr-<initials>`
     (Traffic Manager needs it in H5).
   - Backends: pool `pool-web` → `fr-web1`; pool `pool-api` → `fr-web2`.
   - Routing rule `rule-main`, priority 100: listener `lst-http` (public frontend, HTTP 80,
     **Basic**). Backend targets: pool `pool-web`, backend settings `bs-http` (HTTP 80,
     **override host name: pick from backend target** off is fine), then **Add multiple targets
     to create a path-based rule**: path `/api/*` → `pool-api`.
3. After creation: **Rewrites** → add a rewrite set to `rule-main` that adds a response header
   `X-Contoso-Region: France` (shows the rewrite feature).
4. **NSG note:** if you add an NSG to `snet-appgw` (Part I), it must allow inbound
   **GatewayManager** TCP 65200-65535 and **AzureLoadBalancer**; otherwise the gateway breaks.
5. Check: `curl -s http://contoso-fr-<initials>.francecentral.cloudapp.azure.com/` → `fr-web1`;
   `.../api/` → `fr-web2` JSON; `...?q=attack` → **403** from the WAF.
   **Backend health** blade: both pools Healthy.

### H2. Public load balancer with outbound rules (UK)

A Standard load balancer is **closed to inbound internet traffic unless an NSG allows it**.
First create `nsg-uk-web` (UK West) with rule 100 "Allow TCP 80 from Internet" and associate it
with `vnet-uk-web / snet-web` (the full rule set follows in Part I1). Do the same for France
(`nsg-fr-web` on `vnet-fr-web / snet-web`) before H3.

**Load balancers** → **+ Create**: `lb-uk-web`, `rg-contoso-uk`, UK West, **Standard**,
**Public**. Frontend `fe-web` with new IP `pip-lb-uk` (DNS label `contoso-uk-<initials>`).
Backend pool `be-web`: `uk-web1`, `uk-web2`. Probe `hp-http` HTTP 80 `/health`.

- Load balancing rule `lbr-http`: TCP 80, probe `hp-http`, **Outbound source network address
  translation: Use outbound rules** (don't let the rule create implicit SNAT).
- **Outbound rule** `obr-web`: frontend `fe-web`, backend `be-web`, protocol All, **manually
  choose ports**: 10000 per instance, idle timeout 4 min.

Check: `curl http://contoso-uk-<initials>.ukwest.cloudapp.azure.com` several times → alternates
`uk-web1` / `uk-web2`. Run command on `uk-web1`: `curl -s ifconfig.me` → `pip-lb-uk`'s IP
(outbound through the LB).

Optional dual-stack: add IPv6 space `fd00:33::/48` to `vnet-uk-web` and `fd00:33:0:1::/64` to
`snet-web`, add an IPv6 IP configuration on each web NIC, an IPv6 public IP as a second
frontend, and an IPv6 rule. (IPv6 internet reachability depends on your own connection.)

### H3. Regional public load balancer in France (for the global load balancer)

The global load balancer needs regional **public Standard** load balancers as backends. Create
`lb-fr-web` exactly like H2 in France Central (`pip-lb-fr`, pool `fr-web1` + `fr-web2`, rule
with outbound rules). A VM can be in Application Gateway's pool and a load balancer's pool at the
same time.

### H4. Global (cross-region) load balancer

1. **Public IP:** **Public IP addresses** → **+ Create**: `pip-glb`, `rg-contoso-global`,
   **North Europe** (a "home region"), SKU Standard, **Tier: Global**
   (`--tier Global`), DNS label `contoso-global-<initials>`.
2. **Load balancers** → **+ Create**: `glb-contoso`, `rg-contoso-global`, North Europe, SKU
   **Standard**, type **Public**, **Tier: Global**. Frontend `fe-global` with `pip-glb`. Backend
   pool `be-regions`: add the **frontend IP configurations** of `lb-uk-web` and `lb-fr-web`
   (`az network cross-region-lb address-pool address add --frontend-ip-address <id>`).
   Rule `lbr-http`: TCP 80. (No probe: the global load balancer uses the regional ones' health.)
3. Check: `curl http://contoso-global-<initials>.northeurope.cloudapp.azure.com` → answered by
   the region closest to you. Stop nginx on both UK web VMs (Run command
   `systemctl stop nginx`) and watch traffic go to France. (The home region only hosts the
   configuration; traffic still enters at the closest Microsoft edge.)

If the portal refuses a backend region, check the "participating regions" list on Microsoft
Learn's global load balancer page.

### H5. Front Door Standard

**Front Door and CDN profiles** → **+ Create** → **Azure Front Door** → **Custom create**:
`afd-contoso`, `rg-contoso-global`, tier **Standard**.

- **Endpoint** `contoso-<initials>` → gets `contoso-<initials>-<hash>.z01.azurefd.net`.
- **Origin group** `og-web`: health probe HTTP `/health` every 30 s.
  Origins: `agw-fr` (origin type **Public IP address** or **Custom**, host name =
  `pip-agw-fr`'s DNS name, origin host header the same, HTTP 80, priority 1, weight 1000) and
  `lb-uk-web` (host `pip-lb-uk`'s DNS name, priority 1, weight 1000).
- **Route** `rt-all`: patterns `/*`, accepted protocols HTTP and HTTPS, **forwarding protocol
  HTTP only**, redirect to HTTPS **on**, caching off.
- **Security policy**: Front Door WAF policy `wafafd` (Standard tier supports custom rules;
  managed rule sets need Premium): custom rule rate limit 100 requests/min per client IP.

Check: open `https://contoso-<initials>-<hash>.z01.azurefd.net` (first propagation takes up to
20 minutes). Reload: answers from France and UK.

Exam topic, optional: lock Application Gateway to Front Door only: add a WAF custom rule on
`wafp-fr` that allows only requests whose `X-Azure-FDID` header equals your Front Door ID, and
an NSG on `snet-appgw` allowing port 80 only from service tag **AzureFrontDoor.Backend**.

### H6. Traffic Manager

**Traffic Manager profiles** → **+ Create**: `tm-contoso-<initials>`, routing method
**Priority**, `rg-contoso-global`. **Configuration:** protocol HTTP, port 80, path `/health`,
probing interval 10 s, DNS TTL 10 s. **Endpoints:**

- `ep-fr`: type **Azure endpoint**, resource type Public IP address, `pip-agw-fr`, priority 1.
- `ep-uk`: Azure endpoint, `pip-lb-uk`, priority 2.

Check: `nslookup tm-contoso-<initials>.trafficmanager.net` → France's name. Stop nginx on both
France web VMs → after about 30 s, `ep-fr` shows Degraded and DNS answers with UK. Try
**Performance** and **Weighted** routing afterwards. Traffic Manager only answers DNS; it never
sees the traffic itself (unlike Front Door and the global load balancer).

### H7. Publish the Spain app through the firewall (DNAT)

`fwp-contoso` → **Rule collections** → **+ Add** a **DNAT** collection `dnat-in`, priority 150
(collection priorities start at 100 and must be unique in the group; DNAT collections are always
evaluated first anyway):
rule `es-app`: source `*`, protocol TCP, destination **`pip-fw-core`'s IP**, port **8080**,
translated address **10.49.1.10** (the internal load balancer), translated port 80.

Check: `curl http://<pip-fw-core IP>:8080` from anywhere → the `es-app1` page. In its nginx log
the client appears as a firewall private IP (10.0.0.13x): Azure Firewall source-NATs DNAT
traffic so the reply comes back through it. (With the NAT gateway on the firewall subnet, inbound
DNAT still uses the firewall's own public IP.)

---

## Part I: security

### I1. NSGs and an application security group

1. **Application security groups** → `asg-web` in each web region (France Central, UK West, Spain
   Central; an ASG is regional). Add each web VM's NIC to its region's ASG: VM → Networking →
   **Application security groups** → Add.
2. **Network security groups**, one per web subnet (`nsg-fr-web`, `nsg-uk-web`, `nsg-es-app`)
   associated with `snet-web` / `snet-app`. (If you created `nsg-fr-web` and `nsg-uk-web` in
   Part H already, just add the missing rules.) Inbound rules:
   - 100 Allow TCP 80 from **Internet** to `asg-web` (France and UK only: they're public).
   - 105 Allow TCP 80 from **10.0.0.0/8** to `asg-web` (Spain: covers the firewall, which
     source-NATs DNAT traffic to its private IP, and the Private Link NAT range 10.49.2.0/24).
   - 110 Allow TCP 22 from 10.0.0.192/26 (Bastion) and from the region's router IP to `asg-web`.
   The default rules stay underneath: `AllowVnetInBound` (65000) still allows internal traffic,
   `AllowAzureLoadBalancerInBound` (65001) keeps health probes working. Don't add a broad
   "deny VirtualNetwork" rule: it would also block Application Gateway, which reaches the
   backends from `snet-appgw`.
3. **Check:** VM → Networking → NIC → **Effective security rules**; Network Watcher →
   **IP flow verify** from `fr-web1` port 22 to 10.0.3.4 → which rule allows or denies it.

### I2. Bastion

`vnet-core-hub` → **Bastion** → **Deploy Bastion** → configure manually: `bas-core`, tier
**Standard**, subnet `AzureBastionSubnet`, new public IP `pip-bas-core`. Advanced: **IP-based
connection** on, **native client support** on.

Bastion reaches VMs in `vnet-core-hub` and in **directly peered** VNets (the regional hubs, so
the routers). For spoke VMs (one peering further away) use **IP-based connection**: Bastion
→ Connect via IP address → e.g. 10.17.1.4. If that fails (routing to spokes goes through the
firewall and Bastion's subnet can't have a route table), hop through the regional router
(`ssh` from `fr-rtr` to 10.17.1.4) or use the serial console.

Cost: Bastion Standard $0.29/h. Delete it when you don't need it.

### I3. Azure Virtual Network Manager

1. **Network managers** → **+ Create**: `avnm-contoso`, `rg-contoso-core`, Sweden Central.
   Scope: your subscription. Features: **Connectivity**, **Security admin** (and **IP address
   management** if offered).
2. **Network groups:**
   - `ng-contoso-all`: dynamic membership by Azure Policy, condition "Tags → company equals
     contoso".
   - `ng-regional-hubs`: static members `vnet-fr-hub`, `vnet-uk-hub`, `vnet-es-hub`.
3. **Security admin configuration** `sac-baseline` → rule collection `rc-baseline` targeting
   `ng-contoso-all`:
   - Priority 10, **Deny**, inbound, TCP 3389 from Internet: no RDP from the internet, ever,
     whatever an NSG says.
   - Priority 20, **Always allow**, inbound, TCP 22 from 10.0.0.192/26 (Bastion): Bastion works
     even if a local NSG forgets it.
   **Deploy** the configuration to Sweden Central, France Central, UK West, Spain Central.
4. Check: `fr-web1` → Effective security rules now shows the admin rules above the NSG.
   IP flow verify reports which one decided.
5. **Connectivity experiment:** connectivity configuration `cc-hub-mesh`, topology **Mesh**,
   group `ng-regional-hubs`. Deploy, then look at the routers' effective routes:
   "ConnectedGroup" routes now link the three regional hubs directly, without the core. Discuss:
   would spoke traffic now bypass the firewall? (Only if you also add region routes on the router
   subnets.) Remove the deployment afterwards.
6. **IP address management (if available):** pool `pool-contoso` 10.0.0.0/8 with child pools
   per region (10.16.0.0/12 ...). Associate the existing VNets and look at the utilisation view.

Check the current Virtual Network Manager price on the pricing page; it's charged per managed
subscription or VNet per hour.

### I4. Firewall Premium session (optional, one hour)

Premium costs $1.75/h. To try IDPS and URL categories:

1. Create policy `fwp-contoso-premium` (tier **Premium**) by **copying** the rules of
   `fwp-contoso` (or start from the policy's export).
2. `fw-core` → **Overview** → **Change SKU / Upgrade to Premium** → choose the Premium policy.
   (If the portal offers no in-place upgrade, delete and recreate the firewall with tier Premium.)
3. Policy → **IDPS**: mode **Alert and deny**. Test from `es-app1`:
   `curl -A "BlackSun" http://example.com` (a user agent that triggers a known signature) and
   look for `AZFWIdpsSignature` in `law-contoso`.
4. Optional TLS inspection needs Key Vault, an intermediate CA certificate and a managed identity;
   follow Microsoft Learn's "Azure Firewall Premium certificates" if you want it.
5. Downgrade or delete afterwards.

### I5. DDoS IP Protection (optional, one hour)

`pip-agw-fr` → **Settings → Protect** (or **DDoS protection**) → **IP protection: Enable**.
$0.27/h per protected IP. Look at the metrics "Under DDoS attack or not" and the mitigation
policies. Disable afterwards. Never create a **DDoS Network Protection plan** in the lab
(about $2,944/month).

---

## Part J: monitoring

### J1. VNet flow logs and Traffic Analytics

Flow logs need a storage account **in the same region as the VNet**. Create one cheap account
per region (`stflowse<digits>`, `stflowfr<digits>`, `stflowuk<digits>`, `stflowes<digits>`,
Standard LRS).

**Network Watcher** → **Flow logs** → **+ Create**: flow log type **Virtual network**, target the
region's VNets, storage account of that region, retention 7 days. **Traffic analytics: on**,
interval **10 minutes**, workspace `law-contoso`. (NSG flow logs can no longer be created; VNet
flow logs replace them.)

After 20-30 minutes: Network Watcher → **Traffic analytics** → see flows between regions, through
the firewall, blocked flows, top talkers.

### J2. Connection Monitor

A connection monitor only accepts **source VMs from its own region**, so create one per source
region. **Network Watcher** → **Connection monitor** → **+ Create** (the portal installs the
Network Watcher agent on the source VMs), workspace `law-contoso`, test frequency 30 s:

| Monitor (region) | Test group | Source | Destination | Test |
|---|---|---|---|---|
| `cm-core` (Sweden Central) | `tg-to-hq` | `core-test` | 192.168.10.10 (external address) | ICMP |
| `cm-core` (Sweden Central) | `tg-pe` | `core-test` | `stcontoso<digits>.blob.core.windows.net` | TCP 443 |
| `cm-fr` (France Central) | `tg-east-west` | `fr-web1` | 10.33.1.4 (`uk-web1`) | TCP 80 |

The topology view shows each path hop by hop, including the firewall and the VPN gateway.
Leave it running during the failure drills.

### J3. Alerts

1. **Monitor** → **Alerts** → **+ Create alert rule**, scope `vpngw-core`, signal **BGP Peer
   Status**, condition average < 1 over 5 minutes. Action group `ag-contoso` → email to you.
2. Optional: scope `vpngw-core`, signal **Tunnel Ingress Bytes**, split by dimension
   **ConnectionName** = `cn-core-hq`, condition total = 0 over 15 minutes.
3. Test it: `./hq.sh down` on the VPS for 10 minutes → emails arrive. `./hq.sh up azure` again.

---

## Part K: point-to-site VPN for your laptop

The active-active gateway needs a **third public IP** for point-to-site.

### K1. Certificates (on the VPS)

```bash
mkdir -p ~/p2s && cd ~/p2s
openssl req -x509 -newkey rsa:2048 -nodes -days 365 -keyout root.key -out root.crt \
  -subj "/CN=ContosoP2SRoot" -addext "basicConstraints=critical,CA:true" \
  -addext "keyUsage=critical,keyCertSign,cRLSign"
openssl req -newkey rsa:2048 -nodes -keyout client.key -out client.csr -subj "/CN=laptop"
openssl x509 -req -in client.csr -CA root.crt -CAkey root.key -CAcreateserial -days 365 \
  -out client.crt -extfile <(printf "extendedKeyUsage=clientAuth")
openssl pkcs12 -export -legacy -out client.p12 -inkey client.key -in client.crt -certfile root.crt
openssl x509 -in root.crt -outform der | base64 -w0; echo    # "public certificate data"
```

Keep `root.key` and `client.key` private (outside the git repository).

### K2. Gateway configuration

`vpngw-core` → **Point-to-site configuration** → **Configure now**:

- Address pool **172.31.0.0/24**.
- Tunnel type **OpenVPN (SSL)** (or IKEv2 and OpenVPN).
- Authentication type **Azure certificate**: root certificate name `ContosoP2SRoot`, public
  certificate data = the base64 line from K1.
- Public IP for point-to-site: new `pip-vpngw-core-3` (asked because the gateway is
  active-active).
- Save (takes a few minutes), then **Download VPN client**.

Routes for regions: point-to-site clients receive the hub's routes; to also send the regions
through the tunnel, add custom routes in Cloud Shell:

```bash
az network vnet-gateway update -g rg-contoso-core -n vpngw-core --custom-routes 10.0.0.0/8 192.168.0.0/16
```

(Then download the client package again.) GatewaySubnet's route table (E5) already sends this
traffic through the firewall; the return path works because the gateway announces the client
pool 172.31.0.0/24 into the VNet.

### K3. Connect from the Mac

Use the **OpenVPN** profile from the downloaded zip (`OpenVPN/vpnconfig.ovpn`) with OpenVPN
Connect or Tunnelblick: paste `client.crt` into the `<cert>` section and `client.key` into
`<key>` as the file's comments describe. Connect, then `ping 10.17.1.4` and
`curl http://10.33.1.4`.

Microsoft Entra ID sign-in is the alternative (authentication type **Azure Active Directory**,
Azure VPN Client app). It needs a user that belongs to your tenant; a personal Microsoft account
invited as a guest may not work, so certificates are the reliable choice here.

---

## Part L: Fabrikam (Virtual WAN with a secured hub)

Cost while running: hub about $0.25/h + routing infrastructure $0.10/h + VPN scale unit about
$0.36/h + Firewall Basic in the hub $0.395/h ≈ $1.1/h. The hub and its gateway take 30+ minutes.

### L1. Virtual WAN, hub and spoke

1. **Virtual WANs** → **+ Create**: `vwan-fabrikam`, `rg-fabrikam`, Italy North, type
   **Standard**.
2. `vwan-fabrikam` → **Hubs** → **+ New hub**: Italy North, `vhub-fab-it`, private address space
   **172.16.0.0/23**, virtual hub capacity: default (2 routing infrastructure units).
   **Site to site** tab: create VPN gateway **Yes**, 1 scale unit. Create.
3. Spoke VNet: `vnet-fab-app` in `rg-fabrikam`, Italy North, 172.17.0.0/16, subnet `snet-app`
   172.17.1.0/24; VM `fab-vm` (C1 settings, static IP 172.17.1.4, cloud-init-tools.yaml).
4. `vwan-fabrikam` → **Virtual network connections** → **+ Add connection**: hub `vhub-fab-it`,
   VNet `vnet-fab-app`, propagate to default route table.

### L2. VPN site to the head office

1. `vwan-fabrikam` → **VPN sites** → **+ Create site**: `site-hq`, Italy North, device vendor
   `strongSwan`, private address space empty (BGP). **Links:** `link-vps`, speed 100, IP = your
   VPS public IP, **BGP address 192.168.255.1**, **ASN 65010**.
2. `vhub-fab-it` → **VPN (Site to site)** → select `site-hq` → **Connect VPN sites**: PSK (a new
   random key), protocol IKEv2, **Propagate default route: off**, **Use policy based traffic
   selector: off**, IPsec policy **Custom** with the same values as D6. One difference: Virtual
   WAN names the PFS group **PFS14** (the classic gateway calls the same group PFS2048).
3. **View/Configure** the hub's VPN gateway → note instance 0 and 1 public IPs and BGP IPs
   (inside 172.16.0.0/23).

### L3. Head office side

The head office router needs two more tunnels (to the Fabrikam gateway) and `as-override`
towards both Azure sides: Contoso and Fabrikam both use AS 65515, so without it each side
would reject the other's routes (its own AS already in the path). **This extension of
`hq.sh` is not built yet**; ask for it when you reach this part. Afterwards: Contoso VMs reach
172.17.1.4 through the head office, and Fabrikam reaches Contoso the same way, like two companies
joined through a shared datacenter after a merger.

### L4. Secured hub and routing intent

1. **Firewall Manager** → **Azure Firewall Policies** → create `fwp-fabrikam` (tier **Basic**),
   Italy North, with a network rule allowing 172.16.0.0/12, 10.0.0.0/8, 192.168.0.0/16 among
   each other, and an application rule for `*.ubuntu.com`.
2. **Firewall Manager** → **Virtual hubs** → select `vhub-fab-it` → **Convert to secured hub**
   (or the hub → **Azure Firewall and Firewall Manager**): tier **Basic**, policy `fwp-fabrikam`,
   1 public IP.
3. `vhub-fab-it` → **Routing intent and routing policies**: **Private traffic: Azure Firewall**
   (and optionally **Internet traffic: Azure Firewall**). Save.
4. Check: `fab-vm` effective routes show 0.0.0.0/0 and the private ranges → hub firewall;
   firewall logs in the hub show branch ↔ VNet traffic.

---

## Part M: failure drills

Do one at a time. For each: break it, watch what fails (tests, Connection Monitor, logs), find
the cause with the tools, fix it.

| # | Break it | Symptom | Where to look |
|---|---|---|---|
| 1 | Remove the `vnet-core-hub` link from `privatelink.blob.core.windows.net` | storage name resolves to a public IP everywhere | `dig`, zone → Virtual network links |
| 2 | Delete the 10.32.0.0/12 route from `rt-core-gateway` | head office → UK still pings, but bypasses the firewall (Route Server route via core router) | Next hop from Network Watcher, firewall logs missing the flow |
| 3 | Delete the 10.16.0.0/12 route from `rt-core-fw` | France unreachable from everywhere | firewall `AZFWNetworkRule` shows allowed, effective routes of the firewall subnet (Next hop) |
| 4 | `./hq.sh down` on the VPS | tunnels down, alert email, BGP peers not connected | `vpngw-core` → BGP peers, connection status, alert |
| 5 | NSG on `snet-appgw` without GatewayManager 65200-65535 | Application Gateway backend health Unknown, config updates fail | Backend health blade, NSG effective rules |
| 6 | Add a security admin rule priority 5 **Deny** TCP 22 from any, deploy | SSH via Bastion fails although the NSG allows it (and the "Always allow" at priority 20 loses to the lower number) | Effective security rules, IP flow verify |
| 7 | Front Door origin host header set to a wrong name | Front Door returns 404 or a WAF block | Front Door logs, Application Gateway access logs |
| 8 | Remove `snet-data` from `stesdata`'s networking | 403 from `es-data1` | storage logs, service endpoint routes |
| 9 | Firewall rule denying UDP 53 to 10.0.2.4 (priority before `contoso-any`) | DNS fails in every region, head office still resolves its own zone | firewall logs, `dig` |
| 10 | Stop `core-rtr` | head office loses routes to the regions (withdrawn), but Azure-to-Azure still works (UDRs) | `./hq.sh vtysh` → `show ip bgp`, gateway learned routes |

Drill 10 shows the core idea of the lab: BGP only decided what the head office learns; Azure
forwarded packets according to the route tables the whole time.

---

## Part N: pause, stop and delete

**Things that can be stopped and keep their configuration:**

- **VMs:** VM → Stop (deallocate). No compute cost; disks still cost cents.
- **Azure Firewall** (Cloud Shell, PowerShell):
  ```powershell
  $fw = Get-AzFirewall -Name fw-core -ResourceGroupName rg-contoso-core
  $fw.Deallocate(); Set-AzFirewall -AzureFirewall $fw
  # start again:
  $vnet = Get-AzVirtualNetwork -Name vnet-core-hub -ResourceGroupName rg-contoso-core
  $pip  = Get-AzPublicIpAddress -Name pip-fw-core -ResourceGroupName rg-contoso-core
  $fw.Allocate($vnet, $pip); Set-AzFirewall -AzureFirewall $fw
  ```
- **Application Gateway** (Cloud Shell, Bash): `az network application-gateway stop -g rg-contoso-fr -n agw-fr`
  (`start` to resume).

**Things that can't be stopped, only deleted:** VPN gateway, Route Server, Virtual WAN hub and
its gateways, Bastion, DNS resolver, NAT gateway, load balancers, Front Door. Delete them at the
end of a session and recreate next time (or delete the whole site).

**Free to keep:** VNets, subnets, peerings (traffic is billed, the peering isn't), route tables,
NSGs, ASGs, private DNS zones (cents), Virtual Network Manager configuration (check its price).
Public IPs cost $0.005/h each while they exist.

**Delete everything:** resource groups in this order: `rg-fabrikam`, `rg-contoso-global`,
`rg-partner`, `rg-contoso-fr`, `rg-contoso-uk`, `rg-contoso-es`, `rg-contoso-core`. Then
`./hq.sh down` on the VPS (removes the firewall rule for UDP 500/4500). Check **Cost Management →
Cost analysis** the next day.

---

## Appendix

### Router command lines

Paste one header line, then the content of [azure/router-setup.sh](azure/router-setup.sh), into
**Run command → RunShellScript** on the router VM. Replace the Route Server IPs if yours differ.

| Router | Header line |
|---|---|
| core-rtr | `set -- core-rtr 65100 10.0.1.1 - 10.0.0.68/65515/deny/all,10.0.0.69/65515/deny/all,10.16.0.4/65110/accept/all,10.32.0.4/65120/accept/all,10.48.0.4/65130/accept/all` |
| fr-rtr | `set -- fr-rtr 65110 10.16.0.1 10.16.0.0/12 10.0.1.4/65100/accept/all` |
| uk-rtr | `set -- uk-rtr 65120 10.32.0.1 10.32.0.0/12 10.0.1.4/65100/accept/all` |
| es-rtr | `set -- es-rtr 65130 10.48.0.1 10.48.0.0/12 10.0.1.4/65100/accept/all` |

Useful checks (Run command): `vtysh -c 'show ip bgp summary'`, `vtysh -c 'show ip bgp'`,
`ip route`, `vtysh -c 'show ip bgp neighbors <ip> received-routes'`.

### Values sheet

| Value | Where it comes from | Used in | Your value |
|---|---|---|---|
| VPS public IP | your VPS | D5, D7, L2 | |
| Gateway instance 0 public IP / BGP IP | D4 | D7 (hq.env) | |
| Gateway instance 1 public IP / BGP IP | D4 | D7 (hq.env) | |
| VPN pre-shared key (core) | D6 | D7 (hq.env) | (keep secret) |
| Route Server peer IPs | D2 | D8, appendix | |
| Firewall private IP | E2 | E5, all route tables | |
| Firewall public IP | E2 | H7 | |
| Resolver inbound IP | F2 | F3, F4 | |
| Storage private endpoint IP | G1 | G1 checks | |
| Private Link service alias | G2 | G2 step 3 | |
| Partner private endpoint IP | G2 | G2 check | |
| DNS names of `pip-agw-fr`, `pip-lb-uk`, `pip-glb` | H1, H2, H4 | H5, H6 | |
| Fabrikam gateway instance IPs / BGP IPs | L2 | L3 | |

### Address and BGP plan

| Location | Range | AS |
|---|---|---|
| Head office (VPS) | 192.168.10.0/24, BGP 192.168.255.1 | 65010 |
| Core | 10.0.0.0/16 hub, 10.1.0.0/16 shared | gateway and Route Server 65515, core-rtr 65100 |
| France | 10.16.0.0/12 (hub 10.16/16, web 10.17/16) | 65110 |
| UK | 10.32.0.0/12 (hub 10.32/16, web 10.33/16) | 65120 |
| Spain | 10.48.0.0/12 (hub 10.48/16, app 10.49/16, data 10.50/16) | 65130 |
| Partner | 10.17.0.0/16 (overlaps France web) | none |
| Fabrikam | hub 172.16.0.0/23, app 172.17.0.0/16 | 65515 (Azure) |
| Point-to-site clients | 172.31.0.0/24 | none |
