# AZ-700 super lab: plan

One Azure lab that covers every AZ-700 skill area by modelling a real company network.
Status: **phase 1 (head office) is built**; everything in Azure is still a plan.

## The story

Contoso is an international company. It has a head office, a main Azure hub (the "core" or
super hub) and three regional Azure sites. Two outside parties make it realistic: Fabrikam, a
recently acquired company with its own Azure network, and a partner company that consumes one
of Contoso's services privately. You connect as a remote employee from your laptop.

## Locations

1. **Head office (your VPS, Docker).** A router container (strongSwan for IPsec, FRR for BGP),
   a DNS server (dnsmasq, zone `onprem.contoso.internal`) and a test client. It connects to the
   core over two IPsec tunnels with BGP, and later also to Fabrikam. Costs nothing in Azure.
   Built in [`hq/`](hq/README.md).
2. **Core / super hub (Sweden Central).** VPN gateway (active-active, site-to-site to head office,
   point-to-site for your laptop with Entra ID sign-in), Route Server with a core router VM,
   Azure Firewall (Standard, Premium for one session) with a NAT gateway, Bastion Standard,
   DNS Private Resolver with all private DNS zones, a shared-services spoke with a storage account
   behind a private endpoint. Optional: an ExpressRoute gateway for one session.
3. **France Central, UK West, Spain Central (regional sites).** Each has a small hub with its own
   router VM and one or two workload spokes. France hosts Application Gateway with WAF, UK a
   public Standard Load Balancer with outbound rules and a dual-stack spoke, Spain an internal
   load balancer published as a Private Link service plus a spoke with service endpoints.
4. **Fabrikam (Italy North).** Virtual WAN with a secured hub (its own Azure Firewall, routing
   intent). It can't join Contoso's core directly (both sides are AS 65515, and a VNet with a
   gateway can't attach to a Virtual WAN hub), so it reaches Contoso through head office, using
   `as-override` on the head-office router.
5. **Partner (France Central).** A VNet whose range deliberately overlaps a Contoso spoke. It
   reaches the Spain application through a private endpoint to the Private Link service.
6. **Global services.** Front Door with WAF and Traffic Manager in front of France and UK; a
   global load balancer (home region North Europe) over the France and UK regional load balancers.

## Address and BGP plan

| Location | Range | BGP AS |
|---|---|---|
| Head office | 192.168.0.0/16 (LAN 192.168.10.0/24, BGP address 192.168.255.1) | 65010 |
| Core | 10.0.0.0/14 | Route Server and VPN gateway 65515, core router 65100 |
| France | 10.16.0.0/12 | 65110 |
| UK | 10.32.0.0/12 | 65120 |
| Spain | 10.48.0.0/12 | 65130 |
| Fabrikam | 172.16.0.0/12 | 65515 (fixed by Azure) |
| Partner | 10.17.0.0/16 (overlaps France on purpose) | none |
| Point-to-site users | 172.31.0.0/24 | none |

Each region announces only its summary.

## Traffic and routing

- **Region to region:** spoke, then regional router, then core firewall, then the other region.
  Alternative to compare: Virtual Network Manager peers the regional hubs directly.
- **Head office to Azure:** VPN gateway, then core firewall, then the region, and back the same
  way (symmetric return through the firewall is the usual trap).
- **Internet:** central exit through the core firewall; one region tries local exit.
- **Names:** every VNet uses the central resolver; head-office names are forwarded to dnsmasq,
  and head office resolves private Azure names through the resolver's inbound endpoint.
- **Two routing modes:** static (UDRs everywhere) and dynamic (the core router announces each
  region to Route Server with the firewall as next hop). The key lesson: Azure forwards by each
  subnet's route table, not by the BGP next hop routers agree on.

## Coverage of the AZ-700 skill areas

| Area | Where |
|---|---|
| IP addressing, IPv6 | address plan, Virtual Network Manager IP pools, dual-stack spoke (UK) |
| Name resolution | resolver, private zones, head-office dnsmasq, hybrid lookups both ways |
| Connectivity and routing | peering, global peering, gateway transit, Route Server, UDRs, NAT gateway, Virtual Network Manager |
| Monitoring | VNet flow logs and Traffic Analytics, Connection Monitor, tunnel-down alerts |
| VPN | head office to core and Fabrikam, laptop point-to-site |
| ExpressRoute | design exercises, optional gateway session |
| Virtual WAN | Fabrikam secured hub, routing intent |
| Load balancing | public, internal, outbound rules, global load balancer |
| Application Gateway and WAF | France |
| Front Door, Traffic Manager | global |
| Private access | private endpoint, Private Link service (to the partner), service endpoints and policies |
| Network security | Azure Firewall Standard and Premium, NSGs and ASGs, Virtual Network Manager security rules, Bastion, DDoS IP Protection for one session |

## Failure drills

Each scenario gets a "break it, then fix it" exercise: missing DNS zone link, a route that skips
the firewall in one direction, a VPN tunnel down, an NSG blocking Application Gateway's health
traffic, a Virtual Network Manager rule overriding an NSG, a wrong Front Door host header.

## Cost (pay-as-you-go, USD per hour while running)

| Part | ~$/h |
|---|---|
| Core baseline: VPN gateway, Route Server, resolver, Bastion, two VMs | 1.6 |
| Azure Firewall Standard (can be stopped) | 1.25 |
| Three regions with routers and test VMs | 0.6 |
| Application Gateway WAF v2 (can be stopped) | 0.47 |
| Fabrikam Virtual WAN with secured hub | 1.1 |
| Front Door, Traffic Manager, global load balancer | 0.1 |
| **Everything on** | **about 5** |

The network itself (VNets, peerings, route tables, NSGs, private zones) is free and can stay.
VPN gateway, Route Server and Virtual WAN can't be stopped: create and delete them per session.
Before the first Azure deployment: a budget with email alerts, plus an auto-delete timer per run.

## Facts checked (December 2026)

- Subscription is pay-as-you-go now: per region 10 vCPU, 20 Standard public IPs, 10 Global-tier
  public IPs (the free trial had 4, 3 and 0).
- West Europe refuses new customers for this subscription; North Europe, France Central,
  UK West, Spain Central, Italy North, Germany West Central and others accept resources.
- 1-vCPU sizes: Sweden Central, France Central, UK West (`Standard_F1als_v7`), Italy North and
  Spain Central (F1 and D1p v7). North Europe and Norway East only offer expensive small sizes.
- VPN gateway next to Route Server must be active-active with ASN 65515.
- Route Server accepts an internal load balancer's IP as next hop ("next hop IP support").
- Global load balancer home regions include North Europe; West Europe is closed to us.

Still to check in Azure: Route Server with the firewall's IP as next hop; the VPN tunnel from
Docker on the VPS through NAT; Italy North for Virtual WAN; current resolver and Virtual Network
Manager prices.

## Build phases

Step-by-step portal instructions for everything in Azure: [PORTAL-GUIDE.md](PORTAL-GUIDE.md)
(router script and cloud-init files in [azure/](azure/)).

1. **Head office containers on the VPS (done),** tested against a local stand-in VPN gateway.
2. Core: VNets, VPN gateway, Route Server, core router; real tunnels and BGP to head office.
3. Regions one at a time, routing in both modes.
4. Shared services: DNS, private endpoints, monitoring, Virtual Network Manager.
5. Security: firewall, NSGs, company-wide rules, Bastion.
6. Application delivery: Application Gateway, load balancers, Front Door, Traffic Manager,
   global load balancer.
7. Fabrikam and the partner.
8. Failure drills.
