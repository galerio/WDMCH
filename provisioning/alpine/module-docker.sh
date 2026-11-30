#!/bin/sh
# Install Docker Engine + Compose plugin on Alpine 3.24 ARM64.
set -eu

apk add --no-cache docker docker-cli-compose

mkdir -p /etc/docker
cat > /etc/docker/daemon.json <<'EOF'
{
  "storage-driver": "overlay2",
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
EOF

rc-update add cgroups boot || true
rc-update add docker default
rc-service cgroups start || true
rc-service docker start || true
