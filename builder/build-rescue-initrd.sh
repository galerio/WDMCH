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

# Upstream image is zero-padded to 4 MiB, so gzip exit 2 ("trailing garbage ignored") is expected.
gzip_rc=0
gzip -dc "${UPSTREAM_DIR}/upstream-rescue.cpio.gz_pad.img" > "$WORK_DIR/upstream.cpio" 2>/dev/null || gzip_rc=$?
if [ "$gzip_rc" -ne 0 ] && [ "$gzip_rc" -ne 2 ]; then
    printf 'ERROR: Failed to decompress upstream rescue initrd (gzip exit %d)\n' "$gzip_rc" >&2
    exit 1
fi
if [ ! -s "$WORK_DIR/upstream.cpio" ]; then
    printf 'ERROR: Decompressed upstream rescue cpio is empty\n' >&2
    exit 1
fi
(
    cd "$WORK_DIR/root"
    cpio -idmu --quiet < "$WORK_DIR/upstream.cpio"
)

# Install our declarative installer into /usr/local/sbin inside the rescue initrd
mkdir -p "$WORK_DIR/root/usr/local/sbin/lib" "$WORK_DIR/root/mnt"
cp -a "${REPO_ROOT}/installer/install-wdmch.sh"            "$WORK_DIR/root/usr/local/sbin/install-wdmch.sh"
cp -a "${REPO_ROOT}/installer/wdmch-update.sh"             "$WORK_DIR/root/usr/local/sbin/wdmch-update"
ln -sf wdmch-update                                        "$WORK_DIR/root/usr/local/sbin/wdmch-update.sh"
cp -a "${REPO_ROOT}/installer/backup-vendor-firmware.sh"   "$WORK_DIR/root/usr/local/sbin/backup-vendor-firmware.sh"
cp -a "${REPO_ROOT}/installer/lib/"*.sh                    "$WORK_DIR/root/usr/local/sbin/lib/"
chmod 0755 "$WORK_DIR/root/usr/local/sbin/"*.sh "$WORK_DIR/root/usr/local/sbin/wdmch-update" "$WORK_DIR/root/usr/local/sbin/lib/"*.sh

# Also expose commands in /bin so they work even if a non-login shell uses default PATH
mkdir -p "$WORK_DIR/root/bin"
for cmd in install-wdmch.sh wdmch-update wdmch-update.sh backup-vendor-firmware.sh mount-usb.sh; do
    ln -sf "/usr/local/sbin/${cmd}" "$WORK_DIR/root/bin/${cmd}"
done

# Login-shell wrapper for telnetd (BusyBox telnetd -l /bin/sh spawns a non-login
# shell that skips /etc/profile; invoking /bin/sh -l ensures PATH & banner load!)
cat > "$WORK_DIR/root/bin/wdmch-shell" <<'EOF'
#!/bin/sh
exec /bin/sh -l
EOF
chmod 0755 "$WORK_DIR/root/bin/wdmch-shell"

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

# Patch upstream /init so telnetd & serial console spawn login shells (loading
# /etc/profile) and mount-usb.sh runs automatically once SATA/USB settle.
if [ -f "$WORK_DIR/root/init" ]; then
    python3 - "$WORK_DIR/root/init" <<'PYEOF'
import sys

path = sys.argv[1]
txt = open(path, "r", encoding="utf-8").read()

if "telnetd -l /bin/sh" in txt:
    txt = txt.replace("telnetd -l /bin/sh", "telnetd -l /bin/wdmch-shell")
if "\nwait_for_sata_disk\n" in txt:
    txt = txt.replace(
        "\nwait_for_sata_disk\n",
        "\nwait_for_sata_disk\n/usr/local/sbin/mount-usb.sh 2>/dev/null || true\n",
        1,
    )
if "\n/bin/sh -i\n" in txt:
    txt = txt.replace("\n/bin/sh -i\n", "\n/bin/sh -l\n")

open(path, "w", encoding="utf-8", newline="\n").write(txt)
PYEOF
    chmod 0755 "$WORK_DIR/root/init"
    if ! grep -q '/bin/wdmch-shell' "$WORK_DIR/root/init"; then
        printf 'ERROR: Failed to patch telnetd login wrapper in rescue /init\n' >&2
        exit 1
    fi
fi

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
