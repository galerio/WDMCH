#!/bin/sh
# Minimal nftables host firewall for Debian 13 (allows loopback, established,
# ICMP, SSH :22; leaves container forward chain compatible with Docker/Podman).
set -eu

apt-get install -y nftables

cat > /etc/nftables.conf <<'EOF'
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
        # Allow local container bridge interfaces to reach host services if needed
        iifname { "docker0", "br-*", "podman*" } accept
    }
}
EOF

systemctl enable --now nftables.service
