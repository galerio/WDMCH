#!/bin/sh
# Optional hardware and utility packages for Debian 13.
set -eu
# shellcheck disable=SC1091
. /etc/wdmch-firstboot.conf

pkgs=""
[ "$INSTALL_SMARTMONTOOLS" = "yes" ] && pkgs="$pkgs smartmontools"
[ "$ENABLE_WATCHDOG" = "yes" ]       && pkgs="$pkgs watchdog"
[ "$INSTALL_WIREGUARD" = "yes" ]     && pkgs="$pkgs wireguard-tools"
[ "$INSTALL_NUT_CLIENT" = "yes" ]    && pkgs="$pkgs nut-client"

if [ -n "$pkgs" ]; then
    # shellcheck disable=SC2086
    apt-get install -y $pkgs
fi

if [ "$ENABLE_WATCHDOG" = "yes" ]; then
    cat > /etc/watchdog.conf <<'EOF'
watchdog-device = /dev/watchdog
watchdog-timeout = 15
interval = 5
realtime = yes
priority = 1
EOF
    systemctl enable --now watchdog.service || true
fi
