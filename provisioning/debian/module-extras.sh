#!/bin/sh
# Optional hardware and utility packages for Debian 13.
set -eu
# shellcheck disable=SC1091
. /etc/wdmch-firstboot.conf

pkgs=""
[ "$INSTALL_SMARTMONTOOLS" = "yes" ] && pkgs="$pkgs smartmontools"
[ "$INSTALL_WIREGUARD" = "yes" ]     && pkgs="$pkgs wireguard-tools"
[ "$INSTALL_NUT_CLIENT" = "yes" ]    && pkgs="$pkgs nut-client"

if [ -n "$pkgs" ]; then
    # shellcheck disable=SC2086
    apt-get install -y $pkgs
fi

# Native systemd hardware watchdog (RTD119x/129x /dev/watchdog, no extra daemon needed)
if [ "$ENABLE_WATCHDOG" = "yes" ]; then
    mkdir -p /etc/systemd/system.conf.d
    cat > /etc/systemd/system.conf.d/99-wdmch-watchdog.conf <<'EOF'
[Manager]
RuntimeWatchdogSec=15s
RebootWatchdogSec=2min
EOF
    systemctl daemon-reexec || true
fi
