#!/usr/bin/env bash
# Build an ultra-minimal Debian 13 (Trixie) ARM64 rootfs tarball for WDMCH.
# Requires: debootstrap, qemu-aarch64-static (on x86_64), tar, xz (run as root).
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=config/sources.lock.env
. "${REPO_ROOT}/config/sources.lock.env"

BUILD_DIR="${1:-${REPO_ROOT}/build}"
mkdir -p "$BUILD_DIR"
BUILD_DIR="$(cd -- "$BUILD_DIR" && pwd)"
ROOTFS_DIR="${BUILD_DIR}/rootfs-debian13"
OUT_TAR="${BUILD_DIR}/debian13-arm64.tar.xz"

if [ "$(id -u)" -ne 0 ]; then
    printf 'ERROR: %s must run as root (for debootstrap/chroot)\n' "$0" >&2
    exit 1
fi

rm -rf "$ROOTFS_DIR"
mkdir -p "$ROOTFS_DIR"

INCLUDE_PKGS="systemd,systemd-sysv,dbus,systemd-resolved,udev,kmod,openssh-server,ca-certificates,curl,gnupg,iproute2,iputils-ping,chrony,e2fsprogs,dosfstools,btrfs-progs,zram-tools,util-linux,locales,apt-transport-https,xz-utils"

DEBOOTSTRAP_SCRIPT=""
if [ ! -e "/usr/share/debootstrap/scripts/${DEBIAN_SUITE}" ] && [ -e "/usr/share/debootstrap/scripts/sid" ]; then
    DEBOOTSTRAP_SCRIPT="/usr/share/debootstrap/scripts/sid"
fi

printf '[debian13] Running debootstrap (%s / %s)...\n' "$DEBIAN_SUITE" "$DEBIAN_ARCH"
if [ -n "$DEBOOTSTRAP_SCRIPT" ]; then
    debootstrap \
        --arch="$DEBIAN_ARCH" \
        --variant=minbase \
        --include="$INCLUDE_PKGS" \
        "$DEBIAN_SUITE" "$ROOTFS_DIR" "$DEBIAN_MIRROR" "$DEBOOTSTRAP_SCRIPT"
else
    debootstrap \
        --arch="$DEBIAN_ARCH" \
        --variant=minbase \
        --include="$INCLUDE_PKGS" \
        "$DEBIAN_SUITE" "$ROOTFS_DIR" "$DEBIAN_MIRROR"
fi

# Configure clean APT sources (main + security + updates, no recommends bloat)
cat > "${ROOTFS_DIR}/etc/apt/sources.list" <<EOF
deb ${DEBIAN_MIRROR} ${DEBIAN_SUITE} main contrib non-free-firmware
deb ${DEBIAN_MIRROR} ${DEBIAN_SUITE}-updates main contrib non-free-firmware
deb https://security.debian.org/debian-security ${DEBIAN_SUITE}-security main contrib non-free-firmware
EOF

cat > "${ROOTFS_DIR}/etc/apt/apt.conf.d/99-wdmch-minimal" <<'EOF'
APT::Install-Recommends "false";
APT::Install-Suggests "false";
EOF

# Configure systemd-resolved without stub listener so Docker DNS services
# (e.g. Pi-hole, AdGuard Home) can bind host port 53 without conflicts, while
# systemd-networkd populates upstream DHCP/static DNS into /run/systemd/resolve/resolv.conf.
mkdir -p "${ROOTFS_DIR}/etc/systemd/resolved.conf.d"
cat > "${ROOTFS_DIR}/etc/systemd/resolved.conf.d/99-wdmch-nostub.conf" <<'EOF'
[Resolve]
DNSStubListener=no
EOF
rm -f "${ROOTFS_DIR}/etc/resolv.conf"
ln -sf /run/systemd/resolve/resolv.conf "${ROOTFS_DIR}/etc/resolv.conf"

# Copy qemu-aarch64-static into chroot when host binfmt does not use the F flag
if [ "$(uname -m)" != "aarch64" ] && [ -x /usr/bin/qemu-aarch64-static ] && [ ! -x "${ROOTFS_DIR}/usr/bin/qemu-aarch64-static" ]; then
    cp /usr/bin/qemu-aarch64-static "${ROOTFS_DIR}/usr/bin/qemu-aarch64-static"
fi

# Enable systemd-networkd, systemd-resolved, ssh, chrony; clean apt cache & host keys
chroot "$ROOTFS_DIR" /bin/sh -c '
    systemctl enable systemd-networkd.service || true
    systemctl enable systemd-resolved.service || true
    systemctl enable ssh.service || true
    systemctl enable chrony.service || true
    apt-get clean
    rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*
    rm -f /etc/ssh/ssh_host_*
'

# Clear /etc/machine-id so every flashed WDMCH generates a unique machine-id and
# DHCP DUID on first boot (prevents LAN DHCP collisions across multiple units).
: > "${ROOTFS_DIR}/etc/machine-id"
rm -f "${ROOTFS_DIR}/var/lib/dbus/machine-id"

# Regenerate fresh unique SSH host keys on first boot
cat > "${ROOTFS_DIR}/etc/systemd/system/wdmch-ssh-keygen.service" <<'EOF'
[Unit]
Description=Generate SSH host keys if missing
Before=ssh.service
ConditionPathExistsGlob=!/etc/ssh/ssh_host_*_key

[Service]
Type=oneshot
ExecStart=/usr/bin/ssh-keygen -A

[Install]
WantedBy=multi-user.target
EOF
ln -sf /etc/systemd/system/wdmch-ssh-keygen.service \
    "${ROOTFS_DIR}/etc/systemd/system/multi-user.target.wants/wdmch-ssh-keygen.service"

rm -f "${ROOTFS_DIR}/usr/bin/qemu-aarch64-static"
printf '[debian13] Packing %s ...\n' "$OUT_TAR"
tar --numeric-owner -C "$ROOTFS_DIR" -cJf "$OUT_TAR" .
printf '[debian13] Built %s (%s)\n' "$OUT_TAR" "$(du -h "$OUT_TAR" | awk '{print $1}')"
