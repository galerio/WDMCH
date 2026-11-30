#!/bin/sh
# Install ksmbd-tools (Linux 6.18 in-kernel SMB3 server) on Alpine 3.24.
set -eu

apk add --no-cache ksmbd-tools
grep -qs '^ksmbd$' /etc/modules || printf 'ksmbd\n' >> /etc/modules
modprobe ksmbd || true
