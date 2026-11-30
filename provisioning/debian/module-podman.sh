#!/bin/sh
# Install daemonless Podman container runtime on Debian 13 (Trixie) ARM64
# (saves ~90-100 MiB idle RAM compared to dockerd + containerd).
set -eu

apt-get install -y podman podman-compose uidmap slirp4netns fuse-overlayfs
