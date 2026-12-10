# One image for every head-office role: router (strongSwan + FRR), dns (dnsmasq), client,
# and the local test stand-ins for Azure (fakegw, azvm).
FROM alpine:3.21
RUN apk add --no-cache bash tini iproute2 iputils bind-tools curl tcpdump mtr \
      strongswan frr dnsmasq
COPY entrypoint.sh /node/entrypoint.sh
RUN chmod +x /node/entrypoint.sh
ENTRYPOINT ["/sbin/tini", "--", "/node/entrypoint.sh"]
