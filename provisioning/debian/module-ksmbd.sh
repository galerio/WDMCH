#!/bin/sh
# Install ksmbd-tools (Linux 6.18 in-kernel SMB3 server, ~5 MiB RAM).
set -eu

apt-get install -y ksmbd-tools
mkdir -p /etc/modules-load.d
printf 'ksmbd\n' > /etc/modules-load.d/ksmbd.conf
modprobe ksmbd || true
systemctl enable ksmbd-tools.service || true
