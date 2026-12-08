# Building the ARS + NVA lab by hand in the Azure portal

This is the same lab that `lab.sh up` builds, done step by step in https://portal.azure.com, with
the same names and IPs. Do the steps in this order. The order matters in two places: the NVA
must be the first VM in nva-subnet (so it gets 10.0.1.4), and Route Server must exist before
you create the spoke peerings.

> Portal labels change from time to time. The wording below matches the portal as of late 2026,
> but a checkbox may be worded slightly differently. What matters is the **setting** each step
> describes; the CLI flag is given in brackets so you can compare with `lab.sh`.

**Cost:** Route Server costs US$0.45/h from the moment you click Create until you delete it.
The whole lab costs about US$0.60/h. Do step 13 (delete) when you're done.

| Thing | Value |
|---|---|
| Region | Sweden Central |
| Resource group | `rg-ars-lab` |
| VM size (all 3) | `Standard_F1als_v7` (1 vCPU, 2 GiB). B1s is not offered to this subscription, and B2ats_v2 had no capacity. |
| Image | Ubuntu Server 22.04 LTS - x64 Gen2 |
| NVA ASN | 65001 · Route Server ASN 65515 (fixed) |

---

## 1. Resource group

**Resource groups → Create.** Name `rg-ars-lab`, region **Sweden Central** → Review + create → Create.

## 2. Hub VNet with two subnets

**Virtual networks → Create**
- **Basics:** RG `rg-ars-lab`, name `vnet-hub`, region Sweden Central.
- **IP addresses:**
  - Set the address space to `10.0.0.0/16`, and delete the `default` subnet the portal proposes.
  - **Add a subnet:** name it exactly **`RouteServerSubnet`**, range `10.0.0.0/26`. If there is a
    *Subnet purpose* dropdown, choose *Azure Route Server* and it fills in the name. Don't add an
    NSG or a route table; Route Server doesn't support either on its subnet.
  - **Add a subnet:** `nva-subnet`, `10.0.1.0/24`. **Untick "Enable private subnet (no default
    outbound access)".** The NVA needs internet to `apt install frr`, and Run command needs
    outbound 443 to return output. [`--default-outbound true`]
- Review + create → Create.

## 3. Spoke VNets

Repeat step 2 twice:

| VNet | Address space | Subnet | Private subnet |
|---|---|---|---|
| `vnet-spoke-a` | `10.1.0.0/24` | `snet-a` `10.1.0.0/24` | **unticked** |
| `vnet-spoke-b` | `10.2.0.0/24` | `snet-b` `10.2.0.0/24` | **unticked** |

**Don't** peer the spokes with each other.

## 4. Route table for nva-subnet (BGP propagation off)

**Route tables → Create:** RG `rg-ars-lab`, region Sweden Central, name `rt-nva-subnet`,
**Propagate gateway routes = No**. [`--disable-bgp-route-propagation true`]

Open the route table → **Settings → Subnets → Associate** → `vnet-hub` / `nva-subnet` → OK.

Add no routes. The table exists only to stop Route Server from programming `10.0.0.0/8 → 10.0.1.4`
onto the NVA's own NIC, which would make packets loop.

## 5. The three VMs

Create the **NVA first**, so it gets the first free address `10.0.1.4`. The spoke VMs likewise get
`.4` in their own subnets.

**Virtual machines → Create → Azure virtual machine**
- **Basics:**
  - Resource group `rg-ars-lab`; name `nva`; region Sweden Central.
  - Availability options: *No infrastructure redundancy required*.
  - Security type: Trusted launch (default).
  - Image: **Ubuntu Server 22.04 LTS - x64 Gen2**.
  - Size: *See all sizes* → **Standard_F1als_v7**.
  - Authentication: SSH public key, *Generate new key pair*. You won't use it; we only use Run command.
  - **Public inbound ports: None.**
- **Disks:** OS disk type *Standard SSD*. If a *Disk controller type* option appears, choose
  **NVMe**; v7 sizes support only NVMe. [`--disk-controller-type NVMe`]
- **Networking:**
  - Virtual network `vnet-hub`, subnet `nva-subnet`.
  - **Public IP: None.**
  - **NIC network security group: None.**
- Review + create → Create. Download the key when asked, or skip it.

Then repeat for the spokes:
- `vm-a`: VNet `vnet-spoke-a`, subnet `snet-a`, public IP None, NSG None.
- `vm-b`: VNet `vnet-spoke-b`, subnet `snet-b`, public IP None, NSG None.

If creation fails with **AllocationFailed**, Azure has no capacity for that size right now. Retry,
or pick another 1-vCPU size that your quota allows.

### 5b. NVA NIC: static IP and IP forwarding

Open **nva → Networking → Network settings** and click the network interface name:
- **Settings → IP configurations:**
  - Tick **Enable IP forwarding** → Apply. [`--ip-forwarding true`] Azure drops packets that
    aren't addressed to the NIC unless this is on.
  - Open `ipconfig1` and set **Allocation: Static**, IP `10.0.1.4` → Save.

### 5c. Serial console access (user `ubuntu`)

This gives you an interactive shell on each VM without a public IP or SSH. Do it for **nva,
vm-a and vm-b**. Pick your own password (below: `<your-password>`) and keep it out of
shared files and screenshots.

1. **Boot diagnostics:** Serial console needs them.
   - When creating the VM: **Monitoring** tab → Boot diagnostics → *Enable with managed storage
     account (recommended)*. This is usually the default.
   - On an existing VM: **VM → Help → Boot diagnostics → Settings** → *Enable with managed storage
     account* → Save.
2. **User with a password:** **VM → Help → Reset password** → mode *Reset password*,
   username `ubuntu`, password `<your-password>` → Update. This uses the same VMAccess extension as
   `lab.sh`: it creates the user if missing, gives it sudo, and sends the password encrypted.
   - The portal may refuse this password, because it can apply Azure's VM password rules (12+
     characters, 3 of 4 character types). If it does, either pick a stronger password, or set it
     with **Operations → Run command → RunShellScript**:
     ```sh
     id ubuntu || useradd -m -s /bin/bash -G sudo ubuntu
     echo 'ubuntu:<your-password>' | chpasswd
     ```
     Run command has no password rules, but the script text, password included, is stored with
     the VM's run-command history. Use it only for a lab password you will change.
3. **Connect:** **VM → Help → Serial console** → press Enter at the blank screen → log in as
   `ubuntu`.
   - On the NVA, `sudo vtysh` opens a live FRR shell (`show ip bgp summary`, `conf t`, ...).
   - To leave, type `exit`, or close the blade.

Serial console works only for people who can sign in to your Azure subscription with
VM Contributor rights or higher. SSH password login stays off.

## 6. Route Server

**Route Servers → Create**
- RG `rg-ars-lab`, name `ars-hub`, region Sweden Central.
- Virtual network `vnet-hub`; subnet `RouteServerSubnet` (preselected).
- **Public IP address: Create new**, `pip-ars`. Route Server still requires a Standard static
  public IP, which it uses only for Azure's management traffic.
- Leave *Routing preference* at its default.
- Review + create → Create. **This takes 20–60 minutes, and billing starts now.**

When it's done, open **ars-hub → Overview** and note:
- **ASN:** `65515`
- **Peer IPs:** two addresses, usually `10.0.0.4` and `10.0.0.5`. You need both in step 9.

## 7. VNet peerings (only after Route Server exists)

Open **vnet-hub → Settings → Peerings → Add**. The blade has one section for the *remote*
VNet and one for the *local* VNet, and it creates both directions at once.

| Field | Value |
|---|---|
| Remote peering link name | `vnet-spoke-a-to-hub` |
| Remote virtual network | `vnet-spoke-a` |
| Remote: Allow `vnet-spoke-a` to access `vnet-hub` | ✔ |
| Remote: Allow `vnet-spoke-a` to receive forwarded traffic from `vnet-hub` | ✔ |
| **Remote: Enable `vnet-spoke-a` to use `vnet-hub`'s remote gateway or route server** | ✔ [`--use-remote-gateways`] |
| Local peering link name | `hub-to-vnet-spoke-a` |
| Local: Allow `vnet-hub` to access `vnet-spoke-a` | ✔ |
| Local: Allow `vnet-hub` to receive forwarded traffic from `vnet-spoke-a` | ✔ |
| **Local: Allow gateway or route server in `vnet-hub` to forward traffic to `vnet-spoke-a`** | ✔ [`--allow-gateway-transit`] |

Repeat for `vnet-spoke-b`. Both peerings should show **Connected**, with peering sync status
**Fully in Sync**.

The "use remote gateway or route server" option can only be ticked once the hub actually has a
gateway or Route Server. That's why step 6 comes first.

## 8. Baseline: vm-a cannot reach vm-b

1. Open **vm-a → Networking → Network settings** and click the NIC. Then go to **Help →
   Effective routes**. There is no route for `10.2.0.0/24`: only `10.1.0.0/24` (VnetLocal),
   `10.0.0.0/16` (VNetPeering) and `0.0.0.0/0` (Internet).
2. Open **vm-a → Operations → Run command → RunShellScript** and run:
   ```sh
   ping -c 4 -W 2 10.2.0.4; tracepath -n -m 6 10.2.0.4
   ```
   You should see **100% packet loss**. The spokes aren't peered, and nothing routes between them yet.

## 9. Configure the NVA (FRR)

Open **nva → Operations → Run command → RunShellScript**. Paste the block below, followed by
the **whole content of `nva-setup.sh`**, and click **Run**. The first line supplies the script's
arguments, because the portal's Run command has no parameter field.

```sh
#!/bin/bash
# NVA_ASN ARS_ASN ARS_IP_1 ARS_IP_2 SUMMARY_PREFIX SUBNET_GW ROUTER_ID
set -- 65001 65515 10.0.0.4 10.0.0.5 10.0.0.0/8 10.0.1.1 10.0.1.4
# ---- paste nva-setup.sh below this line (its own shebang line is harmless) ----
```

Replace `10.0.0.4 10.0.0.5` with the Peer IPs from step 6 if yours differ. The script takes 1–3
minutes, mostly for `apt install frr`. It:
- turns on `net.ipv4.ip_forward`
- adds the kernel route `10.0.0.0/8 via 10.0.1.1` as a systemd unit
- installs FRR and sets `bgpd=yes`
- writes `/etc/frr/frr.conf`: eBGP multihop to both Route Server IPs, `network 10.0.0.0/8`,
  and an inbound `DENY-ALL` route-map with soft-reconfiguration

The output should end with `[nva-setup] done`. The BGP summary will show the neighbors in
`Active`/`Connect`, because Route Server doesn't know about the NVA yet.

## 10. Route Server peering with the NVA

Open **ars-hub → Settings → Peers → Add**: name `nva`, ASN **65001**, IPv4 address **10.0.1.4** → Add.
After about a minute, the peer's provisioning state is *Succeeded*.

## 11. Verify

1. **BGP on the NVA.** Run command on `nva`:
   ```sh
   vtysh -c 'show ip bgp summary'; vtysh -c 'show ip bgp'
   vtysh -c 'show ip bgp neighbors 10.0.0.4 received-routes'
   ```
   - Both neighbors should be established; the State/PfxRcd column shows a number.
   - `show ip bgp` should list only `10.0.0.0/8`, because the route-map drops what Route Server sends.
   - `received-routes` still shows `10.0.0.0/16`, `10.1.0.0/24` and `10.2.0.0/24`, thanks to
     soft-reconfiguration.
2. **What Route Server learned.** The portal doesn't show learned routes, so use Cloud Shell:
   ```sh
   az network routeserver peering list-learned-routes -g rg-ars-lab --routeserver ars-hub -n nva -o json
   ```
   Expect `10.0.0.0/8`, next hop `10.0.1.4`, AS path `65001`, once per Route Server instance.
3. **Effective routes** on vm-a's NIC (as in step 8): a new row `10.0.0.0/8` with source
   *Virtual network gateway* and next hop **10.0.1.4**. vm-b shows the same row, which is the
   return path.
4. **Ping / tracepath** via Run command on vm-a:
   ```sh
   ping -c 4 -W 2 10.2.0.4; tracepath -n -m 6 10.2.0.4
   ```
   Ping now works. tracepath shows hop 1 = `10.0.1.4` (the NVA) and hop 2 = `10.2.0.4`. The
   Azure fabric doesn't decrement TTL, but the NVA's Linux kernel does, so it shows up as a hop.

## 12. Experiments in the portal

The four experiments are described in `README.md`. In the portal:
1. **Stop bgpd:** Run command on nva: `systemctl stop frr`. Refresh vm-a's effective routes; the
   `10.0.0.0/8` row disappears, and ping fails. Bring it back with `systemctl start frr`.
2. **More specific prefix:** Run command on nva:
   ```sh
   ip route replace 10.2.0.0/24 via 10.0.1.1
   vtysh -c 'conf t' -c 'router bgp 65001' -c 'address-family ipv4 unicast' -c 'network 10.2.0.0/24'
   ```
   vm-a's effective routes now have `10.2.0.0/24 → 10.0.1.4`, selected over the /8 by longest
   prefix match.
3. **UDR beats BGP:**
   - **Route tables → Create** `rt-spoke-a` (propagation Yes).
   - **Routes → Add:** destination type IP addresses, `10.0.0.0/8`, next hop type **None**.
   - **Subnets → Associate** `vnet-spoke-a/snet-a`.
   - vm-a's effective routes now show the User route *Active* and the BGP route *Invalid*, and
     ping fails. Disassociate the table to undo.
4. **AS-path prepend:** Run command on nva:
   ```sh
   vtysh -c 'conf t' -c 'route-map PREPEND permit 10' -c 'set as-path prepend 65001 65001 65001' -c 'exit' \
     -c 'router bgp 65001' -c 'address-family ipv4 unicast' -c 'neighbor ARS route-map PREPEND out' \
     -c 'end' -c 'clear ip bgp * soft out'
   ```
   The learned routes in Cloud Shell (step 11.2) now show a longer AS path. The data path doesn't
   change, because there is only one NVA.

## 13. Delete everything

**Resource groups → rg-ars-lab → Delete resource group**, type the name to confirm, then Delete.
Route Server deletion takes 10+ minutes, and billing stops once it's gone.

Also delete the service principal if you created one for the CLI login (**Microsoft Entra ID → App
registrations → sp-ars-lab → Delete**), and the `NetworkWatcherRG` resource group if Azure
created it and you don't use it (it's free).
