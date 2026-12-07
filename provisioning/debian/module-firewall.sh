#!/bin/sh
# Minimal nftables host firewall for Debian 13 (allows loopback, established,
# ICMP, SSH :22, optional SMB :445 when ksmbd/samba is selected; leaves
# container forward chain compatible with Docker/Podman).
set -eu

if [ -r /etc/wdmch-firstboot.conf ]; then
    # shellcheck disable=SC1091
    . /etc/wdmch-firstboot.conf
fi

apt-get install -y nftables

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
        # Allow local container bridge interfaces to reach host services if needed
        iifname "docker0" accept
        iifname "br-*" accept
        iifname "podman*" accept
    }
}
EOF
} > /etc/nftables.conf

systemctl enable nftables.service
systemctl restart nftables.service
