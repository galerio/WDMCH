#!/bin/sh
# Minimal nftables host firewall for Alpine 3.24 (OpenRC).
set -eu

if [ -r /etc/wdmch-firstboot.conf ]; then
    # shellcheck disable=SC1091
    . /etc/wdmch-firstboot.conf
fi

apk add --no-cache nftables

smb_rule=""
case "${FILESHARING:-none}" in
    ksmbd|samba)
        smb_rule="        tcp dport 445 accept"
        ;;
esac

{
    cat <<'EOF'
#!/usr/sbin/nft -f

table inet wdmch_filter
flush table inet wdmch_filter

table inet wdmch_filter {
    chain input {
        type filter hook input priority 0; policy drop;
        iifname "lo" accept
        ct state established,related accept
        ct state invalid drop
        ip protocol icmp accept
        ip6 nexthdr icmpv6 accept
        tcp dport 22 accept
EOF
    if [ -n "$smb_rule" ]; then
        printf '%s\n' "$smb_rule"
    fi
    cat <<'EOF'
        iifname "docker0" accept
        iifname "br-*" accept
        iifname "podman*" accept
    }
}
EOF
} > /etc/nftables.nft

rc-update add nftables default
rc-service nftables restart || rc-service nftables start || true
