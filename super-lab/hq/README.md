# Head office ("on-prem") for the AZ-700 super lab

The company's head office, run as Docker containers on this VPS. It connects to the Azure core
over two IPsec tunnels with BGP, like a real branch router talking to an active-active Azure VPN
gateway. See [../SUPER-LAB.md](../SUPER-LAB.md) for the whole lab.

## Containers

| Container | Role | Address |
|---|---|---|
| `cpe` | Router: strongSwan (IKEv2, route-based tunnels on xfrm interfaces) + FRR (BGP AS 65010) | LAN 192.168.10.1, BGP 192.168.255.1 |
| `dns` | dnsmasq: authoritative for `onprem.contoso.internal`, forwards Azure zones through the tunnel | 192.168.10.53 |
| `client` | Test machine with ping, dig, curl, mtr, tcpdump | 192.168.10.10 |

Local test mode adds stand-ins for Azure, on internal Docker networks only:

| Container | Role | Address |
|---|---|---|
| `fake0`, `fake1` | Two instances of an "Azure VPN gateway" (AS 65515), advertising 10.0.0.0/14 | "public" 203.0.113.20 / .21, BGP 10.0.0.4 / .5 |
| `azvm` | An "Azure VM" that also answers DNS for `azure.contoso.internal` | 10.0.1.10 |

## Commands

```bash
./hq.sh up local     # head office + stand-in Azure; nothing exposed, nothing in Azure
./hq.sh test         # tunnels, BGP, ECMP routes, ping, DNS both ways, failover of one instance
./hq.sh status       # containers, IPsec SAs, BGP summary
./hq.sh vtysh        # FRR shell on the router (show ip bgp, show ip route ...)
./hq.sh sh client    # shell on the client: ping 10.0.1.10, dig vm1.azure.contoso.internal
./hq.sh logs ipsec   # strongSwan log; `logs bgp` for FRR
./hq.sh down         # remove everything
```

`./hq.sh up azure` connects to the real Azure VPN gateway (phase 2). It needs `hq.env`
(copy `hq.env.example`: PSK, the VPS public IP, the gateway's public and BGP IPs). It publishes
UDP 500/4500 on the VPS and adds a `DOCKER-USER` firewall rule (sudo) so only the Azure gateway
IPs can reach them; `down` removes the rule.

## Design notes

- **Route-based tunnels.** Each tunnel is an xfrm interface with traffic selectors 0.0.0.0/0,
  the same model as Azure route-based gateways. strongSwan doesn't install routes; FRR does.
- **BGP over the tunnels** with a loopback source (192.168.255.1) and `ebgp-multihop 2`, the
  documented way to peer with both instances of an active-active Azure gateway from one device.
  The Azure local network gateway will use 192.168.255.1 as its BGP peer address.
- **ECMP over both tunnels** (`maximum-paths 2`). Return traffic may come back on the other
  tunnel, so reverse-path filtering is off on the router, as Azure active-active requires.
- **Proposals:** IKE `aes256-sha256-modp2048`, ESP `aes256gcm16-modp2048`. The Azure connection
  will get a matching custom IPsec policy (AES256/SHA256/DHGroup14, GCMAES256/PFS2048).
- **NAT traversal is forced** (`encap = yes`), because in Azure mode the router sits behind
  Docker's NAT on the VPS.
- **Isolation.** Tunnels, routes and BGP live inside the containers' network namespaces. The
  VPS's own routing table, OpenVPN and other containers are untouched. The router containers
  need `CAP_SYS_ADMIN` because FRR refuses to start without it.
- **Filters.** The router accepts only 10.0.0.0/8 and 172.16.0.0/12 from Azure, and announces
  only 192.168.10.0/24.
