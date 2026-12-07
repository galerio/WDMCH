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
mkdir -p "$BUILD_DIR"
BUILD_DIR="$(cd -- "$BUILD_DIR" && pwd)"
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

chroot "$ROOTFS_DIR" /bin/sh -eu <<'EOF'
    apk update
    apk add --no-cache \
        alpine-base openrc busybox-openrc \
        eudev eudev-openrc kmod \
        openssh openssh-server \
        chrony tzdata ca-certificates curl xz \
        e2fsprogs btrfs-progs util-linux zram-init

    add_svc() {
        if [ -e "/etc/init.d/$1" ]; then
            rc-update add "$1" "$2"
        else
            printf 'WARN: OpenRC service /etc/init.d/%s not found; skipping\n' "$1"
        fi
    }

    add_svc devfs sysinit
    add_svc dmesg sysinit
    add_svc udev sysinit
    add_svc udev-trigger sysinit
    add_svc udev-settle sysinit
    add_svc modules boot
    add_svc hwclock boot
    add_svc sysctl boot
    add_svc hostname boot
    add_svc bootmisc boot
    add_svc networking boot
    add_svc urandom boot
    add_svc sshd default
    add_svc chronyd default
    add_svc local default
    add_svc killprocs shutdown
    add_svc mount-ro shutdown
    add_svc savecache shutdown

    rm -f /etc/ssh/ssh_host_* /var/cache/apk/*
EOF

: > "${ROOTFS_DIR}/etc/resolv.conf"
rm -f "${ROOTFS_DIR}/usr/bin/qemu-aarch64-static"
touch "${ROOTFS_DIR}/etc/modules"

# Monarch is headless (UART ttyS0 only, no VGA/HDMI): disable tty1..tty6
# respawn loops and enable the 115200 baud serial console login prompt.
if [ -f "${ROOTFS_DIR}/etc/inittab" ]; then
    sed -i 's|^tty[1-6]::|#&|' "${ROOTFS_DIR}/etc/inittab"
    if grep -q '^#ttyS0::respawn:' "${ROOTFS_DIR}/etc/inittab"; then
        sed -i 's|^#\(ttyS0::respawn:.*\)|\1|' "${ROOTFS_DIR}/etc/inittab"
    elif ! grep -q '^ttyS0::respawn:' "${ROOTFS_DIR}/etc/inittab"; then
        printf 'ttyS0::respawn:/sbin/getty -L 115200 ttyS0 vt100\n' >> "${ROOTFS_DIR}/etc/inittab"
    fi
fi

printf '[alpine324] Packing %s ...\n' "$OUT_TAR"
tar --numeric-owner -C "$ROOTFS_DIR" -cJf "$OUT_TAR" .
printf '[alpine324] Built %s (%s)\n' "$OUT_TAR" "$(du -h "$OUT_TAR" | awk '{print $1}')"
