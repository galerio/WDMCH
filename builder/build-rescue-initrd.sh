#!/usr/bin/env bash
# Build rescue.root.sata.cpio.gz_pad.img (EXACTLY 4,194,304 bytes) by extending
# the verified symops/monarch-6.18 rescue initrd with our WDMCH installer scripts
# and automatic FAT32 USB stick mounting at /mnt.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

BUILD_DIR="${1:-${REPO_ROOT}/build}"
mkdir -p "$BUILD_DIR"
BUILD_DIR="$(cd -- "$BUILD_DIR" && pwd)"
UPSTREAM_DIR="${BUILD_DIR}/upstream"
WORK_DIR="${BUILD_DIR}/rescue-work"
OUT_IMG="${BUILD_DIR}/rescue.root.sata.cpio.gz_pad.img"
TARGET_BYTES=4194304

rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR/root"

(
    cd "$WORK_DIR/root"
    gzip -dc "${UPSTREAM_DIR}/upstream-rescue.cpio.gz_pad.img" 2>/dev/null | cpio -idmu --quiet 2>/dev/null || true
)

# Install our declarative installer into /usr/local/sbin inside the rescue initrd
mkdir -p "$WORK_DIR/root/usr/local/sbin/lib" "$WORK_DIR/root/mnt"
cp -a "${REPO_ROOT}/installer/install-wdmch.sh"            "$WORK_DIR/root/usr/local/sbin/install-wdmch.sh"
cp -a "${REPO_ROOT}/installer/wdmch-update.sh"             "$WORK_DIR/root/usr/local/sbin/wdmch-update"
ln -sf wdmch-update                                        "$WORK_DIR/root/usr/local/sbin/wdmch-update.sh"
cp -a "${REPO_ROOT}/installer/backup-vendor-firmware.sh"   "$WORK_DIR/root/usr/local/sbin/backup-vendor-firmware.sh"
cp -a "${REPO_ROOT}/installer/lib/"*.sh                    "$WORK_DIR/root/usr/local/sbin/lib/"
chmod 0755 "$WORK_DIR/root/usr/local/sbin/"*.sh "$WORK_DIR/root/usr/local/sbin/wdmch-update" "$WORK_DIR/root/usr/local/sbin/lib/"*.sh

# Convenience mount helper called on rescue login or manually
cat > "$WORK_DIR/root/usr/local/sbin/mount-usb.sh" <<'EOF'
#!/bin/sh
# Mount the first FAT32 USB partition containing wdmch-install.conf onto /mnt.
mkdir -p /mnt
if grep -qs ' /mnt ' /proc/mounts; then
    exit 0
fi
for dev in /dev/sd?1 /dev/sd?; do
    [ -b "$dev" ] || continue
    if mount -o ro "$dev" /mnt 2>/dev/null; then
        if [ -f /mnt/sata.uImage ] && [ -d /mnt/payload ]; then
            echo "[wdmch-rescue] Mounted USB installer at /mnt (${dev})"
            exit 0
        fi
        umount /mnt 2>/dev/null || true
    fi
done
echo "[wdmch-rescue] WARN: USB installer stick not auto-mounted; mount manually to /mnt"
exit 1
EOF
chmod 0755 "$WORK_DIR/root/usr/local/sbin/mount-usb.sh"

# Add PATH and auto-mount hook to /etc/profile for telnet/serial shells
mkdir -p "$WORK_DIR/root/etc"
cat > "$WORK_DIR/root/etc/profile" <<'EOF'
export PATH=/usr/local/sbin:/bin:/sbin:/usr/bin:/usr/sbin
/usr/local/sbin/mount-usb.sh 2>/dev/null || true
echo ""
echo "WDMCH 6.18 Rescue & Installer Shell"
echo "  Dry run : install-wdmch.sh --dry-run"
echo "  Install : install-wdmch.sh"
echo "  Upgrade : install-wdmch.sh --upgrade-boot-only --dry-run"
echo "  Backup  : backup-vendor-firmware.sh"
echo ""
EOF

TMP_GZ="${WORK_DIR}/rescue.cpio.gz"
(
    cd "$WORK_DIR/root"
    find . -print0 | LC_ALL=C sort -z | cpio --null -o -H newc --quiet | gzip -9 > "$TMP_GZ"
)

raw_size="$(stat -c '%s' "$TMP_GZ")"
if [ "$raw_size" -gt "$TARGET_BYTES" ]; then
    printf 'ERROR: Rescue initrd compressed size (%d bytes) exceeds fixed %d-byte bootloader contract!\n' \
        "$raw_size" "$TARGET_BYTES" >&2
    exit 1
fi

python3 -c "
import sys
data = open(sys.argv[1], 'rb').read()
target = int(sys.argv[3])
assert len(data) <= target
open(sys.argv[2], 'wb').write(data + b'\x00' * (target - len(data)))
" "$TMP_GZ" "$OUT_IMG" "$TARGET_BYTES"

final_size="$(stat -c '%s' "$OUT_IMG")"
if [ "$final_size" -ne "$TARGET_BYTES" ]; then
    printf 'ERROR: Final rescue initrd size is %d, expected exact %d\n' "$final_size" "$TARGET_BYTES" >&2
    exit 1
fi
printf '[rescue] Built %s (%d payload bytes, padded to exact %d bytes)\n' "$OUT_IMG" "$raw_size" "$final_size"
