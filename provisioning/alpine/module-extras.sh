#!/bin/sh
# Optional hardware and utility packages for Alpine 3.24.
set -eu
# shellcheck disable=SC1091
. /etc/wdmch-firstboot.conf

pkgs=""
[ "$INSTALL_SMARTMONTOOLS" = "yes" ] && pkgs="$pkgs smartmontools"
[ "$INSTALL_WIREGUARD" = "yes" ]     && pkgs="$pkgs wireguard-tools"
[ "$INSTALL_NUT_CLIENT" = "yes" ]    && pkgs="$pkgs nut"

if [ -n "$pkgs" ]; then
    # shellcheck disable=SC2086
    apk add --no-cache $pkgs
fi

# BusyBox OpenRC hardware watchdog (RTD119x/129x /dev/watchdog)
if [ "${ENABLE_WATCHDOG:-yes}" = "yes" ]; then
    mkdir -p /etc/conf.d
    cat > /etc/conf.d/watchdog <<'EOF'
# RTD119x/129x hardware watchdog (15s timeout, 5s keepalive interval)
WATCHDOG_OPTS="-T 15 -t 5"
WATCHDOG_DEV="/dev/watchdog"
EOF
    if [ -e /etc/init.d/watchdog ]; then
        rc-update add watchdog default || true
        rc-service watchdog restart || rc-service watchdog start || true
    fi
fi
