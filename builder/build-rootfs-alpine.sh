#!/usr/bin/env bash
# Build a minimal Alpine Linux 3.24 ARM64 rootfs tarball for WDMCH with
# OpenRC, eudev (required for automatic G2227 PMIC DVFS & 0W power-off),
# OpenSSH, chrony, and ext4/btrfs tools.
# Requires: qemu-aarch64-static (on x86_64), tar, xz (run as root).
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=config/sources.lock.env
. "${REPO_ROOT}/config/sources.lock.env"

BUILD_DIR="${1:-${REPO_ROOT}/build}"
UPSTREAM_DIR="${BUILD_DIR}/upstream"
ROOTFS_DIR="${BUILD_DIR}/rootfs-alpine324"
OUT_TAR="${BUILD_DIR}/alpine324-arm64.tar.xz"
MINIROOTFS="${UPSTREAM_DIR}/alpine-minirootfs-${ALPINE_RELEASE}-${ALPINE_ARCH}.tar.gz"

if [ "$(id -u)" -ne 0 ]; then
    printf 'ERROR: %s must run as root (for chroot/apk)\n' "$0" >&2
    exit 1
fi
if [ ! -f "$MINIROOTFS" ]; then
    printf 'ERROR: Missing %s — run make fetch first\n' "$MINIROOTFS" >&2
    exit 1
fi

rm -rf "$ROOTFS_DIR"
mkdir -p "$ROOTFS_DIR"
tar -xzf "$MINIROOTFS" -C "$ROOTFS_DIR"

cat > "${ROOTFS_DIR}/etc/apk/repositories" <<EOF
${ALPINE_MIRROR}/v${ALPINE_BRANCH}/main
${ALPINE_MIRROR}/v${ALPINE_BRANCH}/community
EOF

cp /etc/resolv.conf "${ROOTFS_DIR}/etc/resolv.conf"
if [ "$(uname -m)" != "aarch64" ] && [ -x /usr/bin/qemu-aarch64-static ]; then
    mkdir -p "${ROOTFS_DIR}/usr/bin"
    cp /usr/bin/qemu-aarch64-static "${ROOTFS_DIR}/usr/bin/qemu-aarch64-static"
fi

chroot "$ROOTFS_DIR" /bin/sh -c '
    set -eu
    apk update
    apk add --no-cache \
        alpine-base openrc busybox-openrc \
        eudev eudev-openrc kmod \
        openssh openssh-server \
        chrony tzdata ca-certificates curl \
        e2fsprogs btrfs-progs util-linux zram-init

    rc-update add devfs sysinit
    rc-update add dmesg sysinit
    rc-update add udev sysinit
    rc-update add udev-trigger sysinit
    rc-update add udev-settle sysinit
    rc-update add modules boot
    rc-update add hwclock boot
    rc-update add sysctl boot
    rc-update add hostname boot
    rc-update add bootmisc boot
    rc-update add networking boot
    rc-update add urandom boot
    rc-update add sshd default
    rc-update add chronyd default
    rc-update add local default
    rc-update add killprocs shutdown
    rc-update add mount-ro shutdown
    rc-update add savecache shutdown

    rm -f /etc/ssh/ssh_host_* /var/cache/apk/*
'

: > "${ROOTFS_DIR}/etc/resolv.conf"
rm -f "${ROOTFS_DIR}/usr/bin/qemu-aarch64-static"
touch "${ROOTFS_DIR}/etc/modules"

printf '[alpine324] Packing %s ...\n' "$OUT_TAR"
tar --numeric-owner -C "$ROOTFS_DIR" -cJf "$OUT_TAR" .
printf '[alpine324] Built %s (%s)\n' "$OUT_TAR" "$(du -h "$OUT_TAR" | awk '{print $1}')"
