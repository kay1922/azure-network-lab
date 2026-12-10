# Azure Route Server + NVA (FRR) lab

This lab shows how an NVA uses BGP with Azure Route Server (ARS) to steer spoke-to-spoke
traffic through itself without any UDRs.

## Topology

```
                         hub  vnet-hub 10.0.0.0/16
   +-----------------------------------------------------------------+
   |  RouteServerSubnet 10.0.0.0/26          nva-subnet 10.0.1.0/24  |
   |  +---------------------------+   eBGP   +---------------------+ |
   |  | Azure Route Server        |<-------->| nva 10.0.1.4        | |
   |  | AS 65515                  | multihop | Ubuntu 22.04 + FRR  | |
   |  | 10.0.0.4, 10.0.0.5        |          | AS 65001            | |
   |  | Standard static public IP |          | IP forwarding on    | |
   |  +---------------------------+          | advertises 10/8     | |
   |                                         +---------------------+ |
   |                         rt-nva-subnet: BGP propagation DISABLED |
   +-----------------------------------------------------------------+
       ^ peering: hub side allow-gateway-transit,  ^
       | spoke side use-remote-gateways            |
   +---+--------------------+       +--------------+---------+
   | vnet-spoke-a 10.1.0.0/24|      | vnet-spoke-b 10.2.0.0/24|
   |  vm-a 10.1.0.4          |      |  vm-b 10.2.0.4          |
   +-------------------------+      +-------------------------+
          (spoke-a and spoke-b are NOT peered with each other)

   Data path after BGP:  vm-a -> 10.0.0.0/8 via 10.0.1.4 (route injected by ARS)
                         -> nva kernel: 10.0.0.0/8 via 10.0.1.1 (Azure fabric)
                         -> hub->spoke-b peering -> vm-b   (return path is symmetric)
```

Nothing has a public IP except the one ARS requires, and there are no NSGs. You reach the VMs only
through `az vm run-command invoke`.

## Requirements

- Docker. Every `az` call runs in `mcr.microsoft.com/azure-cli:2.94.0`, so you don't need a local
  Azure CLI. To use a local `az` instead, set `LAB_NO_CONTAINER=1`.
- An Azure subscription. A free subscription works; see the [cost section](#free-subscription-notes).

You never type a password into the scripts. `./lab.sh login` uses a **device code**: open
https://microsoft.com/devicelogin, enter the code, and sign in in your browser. The token is kept
in the Docker volume `ars-lab-home`. To remove it, run `docker volume rm ars-lab-home`.

### Login troubleshooting: `AADSTS530035` (blocked by security defaults)

Entra ID security defaults can block a device-code sign-in that they consider risky. A typical
case is starting the login on a remote server and finishing it in a browser on another machine.
Try these in order:

1. **Name your tenant and finish the sign-in quickly**, with MFA, in a browser where you're
   already signed in to portal.azure.com:
   `AZ_TENANT=<tenant-id> ./lab.sh login`
2. **Use a service principal** (recommended for a lab running on a VPS). Open **Cloud Shell
   (Bash)** in portal.azure.com and run:
   ```bash
   az account show --query '{sub:id, tenant:tenantId}' -o table
   az ad sp create-for-rbac -n sp-ars-lab --role Contributor --scopes /subscriptions/<sub-id>
   ```
   The output contains `appId`, `password` and `tenant`. On the VPS, run:
   `AZ_TENANT=<tenant> AZ_CLIENT_ID=<appId> ./lab.sh login-sp` and paste the password when
   prompted. The input is hidden. Treat the secret like a password: don't paste it into chat or
   save it in a file. Clean up when you're done: `az ad sp delete --id <appId>`.
3. **Run the lab in Cloud Shell itself.** Upload the three files, then run
   `LAB_NO_CONTAINER=1 ./lab.sh up`. Cloud Shell already has `az` and is already signed in.

Turning off security defaults in Entra ID would also work, but it weakens your account's
protection, so I don't recommend it.

## Run order

```bash
./lab.sh login        # once
./lab.sh preflight    # read-only: login, ASN, VM size availability, vCPU + public IP quota
./lab.sh up           # ~30-70 min, mostly Route Server deployment. Asks for confirmation.
./lab.sh test         # anytime after up; exits non-zero if a check fails
./lab.sh down         # delete rg-ars-lab. DO THIS when you're finished.
```

`routes` and `test` hide the ~130 Azure-reserved prefixes with next hop None (`100.64/10`, `25.x` and others).
Use `ROUTES_ALL=1 ./lab.sh routes vm-a` to see everything.

**Serial console (interactive shell).** `up` turns on boot diagnostics (managed storage) on all
three VMs. It also creates a sudo user **`ubuntu`** through the VMAccess extension. The password
is not stored in the repo. Put it in a git-ignored `lab.env` file
(`cp lab.env.example lab.env`, then set `CONSOLE_PASSWORD`), export `CONSOLE_PASSWORD`, or let `up`
ask for it at a hidden prompt. An empty answer skips the user, and so does `LAB_YES=1` without a
password. Change it after deployment: either run `passwd` on each VM, or run
`CONSOLE_PASSWORD='new-pass' ./lab.sh console-user`, which updates all three VMs. `CONSOLE_USER`
changes the name. Other settings from the top of `lab.sh` can go in `lab.env` too; variables set
in the environment win over the file.

To connect, open **portal → VM → Help → Serial console**, press Enter, and log in. On the NVA,
`sudo vtysh` gives you a live FRR shell. SSH password login stays off, and the VMs still have no
public IP, so the console is reachable only by people who can sign in to your Azure subscription.

Helpers: `./lab.sh ars` (ARS learned/advertised routes), `./lab.sh routes [vm]` (effective
routes, vm-a by default), `./lab.sh bgp` (vtysh on the NVA), `./lab.sh nva '<cmd>'`,
`./lab.sh run <vm> '<cmd>'`, `./lab.sh az <args>`, `./lab.sh status`, `./lab.sh shell`.

You can override every name, IP, ASN and size from the environment. Example:
`RG=rg-test LOCATION=westeurope VM_SIZE=Standard_F1als_v7 NVA_VM_SIZE=Standard_F1als_v7 ./lab.sh up`. See the top of `lab.sh` for the
full list. `NVA_ASN` is checked against the reserved ASNs: 8074, 8075, 12076, 23456,
64496-64511, 65515-65520 and 65535 or higher. ARS only supports 16-bit ASNs.

### What `up` does

1. Preflight checks, then a cost banner and a confirmation prompt (`LAB_YES=1` skips the prompt).
2. It creates the RG, the VNets and subnets, and `rt-nva-subnet` with
   `--disable-bgp-route-propagation true` on nva-subnet.
3. It starts the three VMs with `--no-wait`. The NVA NIC has `--ip-forwarding true`.
4. It creates the public IP and ARS. The VMs are created first so the hourly ARS billing starts later.
5. It creates the peerings, after ARS exists: hub to spoke with `--allow-gateway-transit`, spoke to
   hub with `--use-remote-gateways`, and `--allow-forwarded-traffic` on all four.
6. It turns on boot diagnostics and creates the serial-console user `ubuntu` (see above).
7. **Baseline:** it shows vm-a's effective routes and runs ping/tracepath from vm-a to vm-b. The
   ping is expected to **fail**.
8. It runs `nva-setup.sh` on the NVA: `ip_forward=1`, the kernel route `10.0.0.0/8 via 10.0.1.1`
   (a systemd unit), FRR with `bgpd=yes`, and the BGP configuration.
9. It creates the ARS peering to 10.0.1.4 / AS 65001 and waits until ARS has learned `10.0.0.0/8`.

`up` is idempotent: existing resources are skipped, so you can re-run it after an interruption.

## What to observe (`./lab.sh test`)

| Check | Expected |
|---|---|
| ARS learned routes | `10.0.0.0/8`, next hop `10.0.1.4`, asPath `65001`, once per ARS instance (two rows) |
| ARS advertised routes | `10.0.0.0/16`, `10.1.0.0/24`, `10.2.0.0/24`: the VNet prefixes the NVA hears |
| vm-a effective routes | `10.0.0.0/8` → `VirtualNetworkGateway` → `10.0.1.4`, plus `10.0.0.0/16` VNetPeering (more specific, so hub traffic goes direct). Before BGP, the same prefix was Azure's **system route `10.0.0.0/8` → None** (a drop), which is why the baseline ping fails. The BGP route replaces it. |
| ping vm-a → vm-b | 0% loss |
| tracepath vm-a → vm-b | hop 1 = `10.0.1.4` (the NVA's kernel decrements TTL; the Azure fabric doesn't), hop 2 = `10.2.0.4` |
| `show ip bgp summary` | 2 neighbors (the ARS IPs), state shows a prefix count, `PfxRcd` > 0 |
| `received-routes` | the ARS routes are visible (soft-reconfiguration) but `show ip bgp` contains only `10.0.0.0/8`, because the route-map DENY-ALL drops them on input |

Why each design choice matters:
- **DENY-ALL inbound.** If the NVA installed `10.1/24` and `10.2/24` from ARS, the next hop would
  be the ARS IPs. ARS is a route reflector, not a router, so traffic sent there would be dropped.
- **Route propagation disabled on nva-subnet.** Without it, ARS would program `10.0.0.0/8 → 10.0.1.4`
  onto the NVA's own NIC. The NVA would then forward the packet to 10.0.1.1, Azure would send it
  back to 10.0.1.4, and the packet would loop.
- **Kernel route via 10.0.1.1, not a blackhole.** The NVA needs a real next hop to forward to.
  It also gives the BGP `network` statement a RIB entry to originate.

## Experiments

The commands use the default names. Wait about 30-60 s after each BGP change before you check
the effective routes.

### 1. Stop bgpd and watch the route being withdrawn

```bash
./lab.sh nva 'systemctl stop frr; sleep 3; pgrep -x bgpd || echo "bgpd stopped"; ip route show 10.0.0.0/8'
./lab.sh ars                                   # learned routes: empty
./lab.sh routes vm-a                           # 10.0.0.0/8 has gone
./lab.sh run vm-a 'ping -c 3 -W 2 10.2.0.4'    # fails, although the NVA still forwards
./lab.sh nva 'systemctl start frr'             # route returns within ~a minute
```

A clean stop sends a BGP NOTIFICATION, so ARS withdraws the route at once. A crashed or frozen
NVA is detected only when the hold timer expires (ARS uses 60 s keepalive and 180 s hold).
Variant: `./lab.sh nva "vtysh -c 'conf t' -c 'router bgp 65001' -c 'neighbor ARS shutdown'"`
(undo it with `no neighbor ARS shutdown`).

### 2. Advertise a more specific prefix

```bash
./lab.sh nva "ip route replace 10.2.0.0/24 via 10.0.1.1 && vtysh -c 'conf t' -c 'router bgp 65001' \
  -c 'address-family ipv4 unicast' -c 'network 10.2.0.0/24' -c 'end' && vtysh -c 'show ip bgp'"
./lab.sh ars             # ARS now learns 10.0.0.0/8 and 10.2.0.0/24
./lab.sh routes vm-a     # 10.2.0.0/24 -> 10.0.1.4 is selected over /8 by longest prefix match
./lab.sh routes vm-b     # its own VNet route 10.2.0.0/24 (VnetLocal) still wins over BGP
```

Notes: the kernel route is required because FRR only originates a `network` that exists in its
RIB (import-check). The data path doesn't change, because the /8 already pointed at the NVA;
what you learn is how route selection works. Undo:
`./lab.sh nva "vtysh -c 'conf t' -c 'router bgp 65001' -c 'address-family ipv4 unicast' -c 'no network 10.2.0.0/24'; ip route del 10.2.0.0/24"`.

### 3. A UDR for the same prefix beats BGP

```bash
./lab.sh az network route-table create -g rg-ars-lab -n rt-spoke-a -l swedencentral -o none
./lab.sh az network route-table route create -g rg-ars-lab --route-table-name rt-spoke-a \
  -n blackhole-10-8 --address-prefix 10.0.0.0/8 --next-hop-type None -o none
./lab.sh az network vnet subnet update -g rg-ars-lab --vnet-name vnet-spoke-a -n snet-a \
  --route-table rt-spoke-a -o none
./lab.sh routes vm-a                          # User 10.0.0.0/8 None = Active, BGP 10.0.0.0/8 = Invalid
./lab.sh run vm-a 'ping -c 3 -W 2 10.2.0.4'   # fails: the UDR drops the traffic
```

For the same prefix, Azure picks routes in this order: **UDR > BGP > system**. Variant: use
`--next-hop-type VirtualAppliance --next-hop-ip-address 10.0.1.4`. The path is the same as before,
but the source is now `User`. This is how you would steer traffic without ARS. Undo:

```bash
./lab.sh az network vnet subnet update -g rg-ars-lab --vnet-name vnet-spoke-a -n snet-a --route-table null -o none
./lab.sh az network route-table delete -g rg-ars-lab -n rt-spoke-a
```

### 4. AS-path prepending

```bash
./lab.sh nva "vtysh -c 'conf t' -c 'route-map PREPEND permit 10' -c 'set as-path prepend 65001 65001 65001' \
  -c 'exit' -c 'router bgp 65001' -c 'address-family ipv4 unicast' -c 'neighbor ARS route-map PREPEND out' \
  -c 'end' -c 'clear ip bgp * soft out'"
./lab.sh ars             # asPath is now 65001-65001-65001-65001
./lab.sh routes vm-a     # unchanged: it is still the only path
```

With a single NVA, prepending changes nothing in the data plane. It matters with two NVAs that
advertise the same prefix: ARS prefers the shorter AS path, so the NVA that prepends becomes the
standby. Equal paths are programmed as ECMP. Undo it with `no neighbor ARS route-map PREPEND out`
and then `clear ip bgp * soft out`.

To go further, add a second NVA, for example `nva2` at 10.0.1.5. Run `nva-setup.sh` on it and
create a second ARS peering. Then use prepending to switch between active/standby and ECMP.

## Free subscription notes

Default region is **swedencentral**. The lab spec said westeurope, but westeurope doesn't offer
B1s or B2ats_v2 to this subscription. Some other EU regions (northeurope, germanywestcentral,
uksouth) list no VM sizes for it at all. `LOCATION` overrides the region.

**Prices** (Azure Retail Prices API, Dec 2026, USD list prices):

| Item | Price | Note |
|---|---|---|
| Azure Route Server | **0.45/h** (~10.80/day) | Priced globally. Billed from creation until deletion, including while it deploys. |
| Public IP (Standard static) | 0.005/h | Required by ARS |
| nva, vm-a, vm-b: `Standard_F1als_v7` (1 vCPU, 2 GiB) | ~0.065/h each | `Standard_B2ats_v2` (a free-tier size) got *AllocationFailed* (no capacity) in swedencentral on 2026-12-07 |
| 3 × 30 GB `StandardSSD_LRS` OS disks | a few cents/day | |
| **Total while up** | **~0.65/h** | One afternoon costs a few dollars. Running for a month would use up the $200 credit. |

Stopping the VMs does **not** stop Route Server billing: **run `./lab.sh down`**. Deleting ARS
takes ~10+ min.

- **vCPU quota.** This subscription has 4 vCPUs per region, and also 4 per VM family. The lab
  uses 3 (3 × Falsv7). `preflight` checks the quota, and checks that each
  size isn't restricted for the subscription. Before quota data appears, the `Microsoft.Compute`
  provider must be registered; `up` does this, and it's free.
- **NVMe.** `*_v7` sizes support only the NVMe disk controller. `lab.sh` reads this from the SKU
  and adds `--disk-controller-type NVMe` (a preview flag in CLI 2.94). The Ubuntu 22.04 Gen2
  image supports both NVMe and SCSI.
- **Public IP.** ARS still requires one Standard static IPv4. CLI 2.94 marks
  `--public-ip-address` as required, and Learn says it is needed for the management plane. The
  quota is 3 per region; the lab uses 1.
- **Outbound access.** Since 31 March 2026, new VNets get *private* subnets (no default outbound
  access). The NVA needs egress for `apt install frr`, and run-command needs outbound 443 to return
  its output. So `up` creates the three VM subnets with `--default-outbound true`. That is free;
  a NAT gateway would be the production-grade alternative, at extra cost.
  RouteServerSubnet is left alone.

## Using Juniper vSRX instead of FRR (not implemented)

Checked on 2026-12-08, read-only; `lab.sh` does not support it yet. vSRX works as a BGP NVA
next to Route Server, but a free subscription very likely can't deploy it:

- **Image:** `juniper-networks:vsrx-next-generation-firewall-payg`, SKUs `vsrx-azure-image-byol`
  (own Juniper license), `vsrx-azure-image-payg-b1` / `-b2` (license billed hourly). Latest
  version 25.2.22. **Gen1 only**, so it can't use the v7 (NVMe, Gen2) sizes the lab uses.
- **Size:** Juniper recommends `Standard_DS3_v2` (4 vCPU), which isn't offered to this
  subscription in swedencentral. `Standard_D2as_v5` is (2 vCPU, 8 GiB, 2 NICs, Gen1, about
  $0.092/h). With vm-a and vm-b that is 2+1+1 = 4 vCPU, exactly the free-trial limit.
- **Free-trial blockers:** the $200 credit doesn't cover Marketplace offers, and Marketplace
  purchases need pay-as-you-go, so PAYG vSRX is out. BYOL has no software charge but is still a
  Marketplace plan: its terms must be accepted first (`az vm image terms accept --urn ...`),
  otherwise deployment fails with `MarketplacePurchaseEligibilityFailed`. Accepting the terms is
  free and is the cheapest test of whether the subscription allows it.
- **License:** BYOL needs an evaluation license from Juniper's License Management System.
- **Changes to the lab:** two NICs (fxp0 management, ge-0/0/0 = 10.0.1.4 with IP forwarding).
  The Junos config replaces `frr.conf`: static `10.0.0.0/8 next-hop 10.0.1.1`; a BGP group with
  `multihop`, peer-as 65515 and both Route Server IPs; a reject-all import policy; an export
  policy for 10.0.0.0/8. vSRX is a stateful firewall that denies by default, so it also needs
  a security zone with `host-inbound-traffic protocols bgp` and an intra-zone permit policy
  (A->B traffic enters and leaves on the same interface). Run-command probably doesn't work on
  Junos, so configuration would go through the serial console or custom data.

Sources: [Juniper vSRX on Azure requirements](https://networkingdocs.hpe.com/documentation/us/en/software/vsrx/vsrx-consolidated-deployment-guide/vsrx-azure/topics/concept/security-vsrx-azure-system-requirements.html),
[deploying from Marketplace](https://www.juniper.net/documentation/us/en/software/vsrx/vsrx-consolidated-deployment-guide/vsrx-azure/topics/task/security-vsrx-azure-marketplace-deploying.html),
[Azure free account terms](https://azure.microsoft.com/pricing/offers/ms-azr-0044p/).

## Verified facts (Dec 2026, Azure CLI 2.94.0, Microsoft Learn)

- `RouteServerSubnet` is dedicated and at least /26. You can't put a UDR or an NSG on it.
- The NVA must peer with **both** ARS IPs using multihop eBGP. Limits: 16 peers and 4,000 routes
  per peer.
- `az network route-table create --disable-bgp-route-propagation` still exists. The spoke peering
  flag is still `--use-remote-gateways`, which the portal calls "use remote virtual network's
  gateway or Route Server". `az network vnet subnet update --route-table null` detaches a table.
- Ubuntu 22.04 ships FRR 8.1. The package defaults to `bgpd=no`, so `nva-setup.sh` turns it on.
  The generated `frr.conf` and every experiment command were tested against FRR 8.1.

## Files

- `lab.sh`: orchestration (runs itself inside the Azure CLI container).
- `nva-setup.sh`: runs on the NVA through run-command. It is idempotent: if the config hasn't
  changed, it doesn't restart FRR.
- `README.md`, `PORTAL-GUIDE.md`: this file, and the same lab built by hand in the Azure portal.
- `lab.env.example`: template for the git-ignored `lab.env` (console password, overrides).
- `super-lab/`: the AZ-700 super lab plan ([SUPER-LAB.md](super-lab/SUPER-LAB.md)) and its head office
  ([super-lab/hq](super-lab/hq/README.md)).
