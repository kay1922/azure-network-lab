#!/usr/bin/env python3
"""Add point-to-site to the active-active core VPN gateway (PORTAL-GUIDE Part K).

Why not `az network vnet-gateway update`: in CLI 2.94 it treats three public IPs as
active-passive (rejected next to Route Server), and adding the first root certificate in the
same call crashes. The portal sends the whole gateway definition, so this script does too:
read the gateway JSON, add a third IP configuration plus the P2S settings, and print it for
`az rest --method put`.

Usage: p2s-config.py <gateway.json> <pip3-id> <root-cert-base64-file>  > body.json
"""
import json
import sys

gw = json.load(open(sys.argv[1]))
pip3, cert = sys.argv[2], open(sys.argv[3]).read().strip()
props = gw["properties"]
subnet = props["ipConfigurations"][0]["properties"]["subnet"]["id"]

names = [c["name"] for c in props["ipConfigurations"]]
if "p2s-ipconfig" not in names:
    props["ipConfigurations"].append({
        "name": "p2s-ipconfig",
        "properties": {"privateIPAllocationMethod": "Dynamic",
                       "subnet": {"id": subnet}, "publicIPAddress": {"id": pip3}}})
props["activeActive"] = True
props["vpnClientConfiguration"] = {
    "vpnClientAddressPool": {"addressPrefixes": ["172.31.0.0/24"]},
    "vpnClientProtocols": ["OpenVPN"],
    "vpnAuthenticationTypes": ["Certificate"],
    "vpnClientRootCertificates": [{"name": "ContosoP2SRoot", "properties": {"publicCertData": cert}}],
}
props["customRoutes"] = {"addressPrefixes": ["10.0.0.0/8", "192.168.0.0/16"]}
# read-only fields the PUT must not carry
for k in ("provisioningState", "resourceGuid", "inboundDnsForwardingEndpoint"):
    props.pop(k, None)
json.dump({"location": gw["location"], "tags": gw.get("tags", {}), "properties": props}, sys.stdout)
