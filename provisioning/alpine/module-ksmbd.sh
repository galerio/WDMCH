#!/bin/sh
# Install ksmbd-tools (Linux 6.18 in-kernel SMB3 server) on Alpine 3.24.
set -eu

apk add --no-cache ksmbd-tools
grep -qs '^ksmbd$' /etc/modules || printf 'ksmbd\n' >> /etc/modules
modprobe ksmbd || true

if [ -x /etc/init.d/ksmbd ]; then
    rc-update add ksmbd default || true
    rc-service ksmbd start || true
elif [ -x /etc/init.d/ksmbd-tools ]; then
    rc-update add ksmbd-tools default || true
    rc-service ksmbd-tools start || true
else
    printf '[module-ksmbd] NOTE: ksmbd-tools installed without an OpenRC init script; configure /etc/ksmbd/ksmbd.conf and start ksmbd.mountd manually.\n'
fi
