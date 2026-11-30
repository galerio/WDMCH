#!/bin/sh
# Minimal nftables host firewall for Alpine 3.24 (OpenRC).
set -eu

apk add --no-cache nftables

cat > /etc/nftables.nft <<'EOF'
#!/usr/sbin/nft -f

table inet wdmch_filter {
    chain input {
        type filter hook input priority 0; policy drop;
        iifname "lo" accept
        ct state established,related accept
        ct state invalid drop
        ip protocol icmp accept
        ip6 nexthdr icmpv6 accept
        tcp dport 22 accept
        iifname { "docker0", "br-*", "podman*" } accept
    }
}
EOF

rc-update add nftables default
rc-service nftables start || true
