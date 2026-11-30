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
