#!/usr/bin/env bash
# Build sataboot-rootfs.bin: a minimal, fast ARM64 initramfs flashed to SATA
# ROOTFS_A / ROOTFS_B via verona-tool.
#
# Responsibilities:
#   1. Load exact matching 6.18.59 internal SATA PHY module (phy-rtk-sata.ko);
#      defer usb-storage/uas to fallback_rescue so attached USB drives never
#      race SATA spin-up or shadow LABEL=WDMCH_ROOT during normal boot
#   2. Smart-poll internal SATA link (/sys/bus/scsi/devices/*:0:0:0, excluding /usb)
#   3. Mount root filesystem by label (LABEL=WDMCH_ROOT) preferring non-USB disks
#   4. Hand off via exec switch_root /newroot /sbin/init (works with systemd, OpenRC, runit)
#   5. Automatic Network Rescue Mode fallback if root cannot be mounted (loads USB drivers)
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=config/sources.lock.env
. "${REPO_ROOT}/config/sources.lock.env"

BUILD_DIR="${1:-${REPO_ROOT}/build}"
mkdir -p "$BUILD_DIR"
BUILD_DIR="$(cd -- "$BUILD_DIR" && pwd)"
UPSTREAM_DIR="${BUILD_DIR}/upstream"
WORK_DIR="${BUILD_DIR}/sataboot-work"
OUT_BIN="${BUILD_DIR}/sataboot-rootfs.bin"

rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR/upstream-extract" "$WORK_DIR/root/bin" "$WORK_DIR/root/sbin" \
         "$WORK_DIR/root/usr/bin" "$WORK_DIR/root/usr/sbin" \
         "$WORK_DIR/root/etc" "$WORK_DIR/root/lib/modules" "$WORK_DIR/root/dev" \
         "$WORK_DIR/root/proc" "$WORK_DIR/root/sys" "$WORK_DIR/root/tmp" \
         "$WORK_DIR/root/run" "$WORK_DIR/root/newroot" "$WORK_DIR/mods"

# Extract static busybox + udhcpc script from verified upstream rescue initrd.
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
    cd "$WORK_DIR/upstream-extract"
    cpio -idmu --quiet < "$WORK_DIR/upstream.cpio"
)

if [ ! -x "$WORK_DIR/upstream-extract/bin/busybox" ]; then
    printf 'ERROR: Could not extract bin/busybox from upstream rescue initrd\n' >&2
    exit 1
fi

cp -a "$WORK_DIR/upstream-extract/bin/busybox" "$WORK_DIR/root/bin/busybox"
# Copy existing busybox applet symlinks across all standard PATH directories
for sdir in bin sbin usr/bin usr/sbin; do
    if [ -d "$WORK_DIR/upstream-extract/${sdir}" ]; then
        find "$WORK_DIR/upstream-extract/${sdir}" -maxdepth 1 -type l -exec cp -a {} "$WORK_DIR/root/${sdir}/" \;
    fi
done

# Fail fast at build time if any applet required by /init is missing
for req_applet in sh mount umount mkdir mknod insmod mdev sleep readlink blkid findfs switch_root devmem ip udhcpc sed head telnetd uname; do
    found_applet=0
    for sdir in bin sbin usr/bin usr/sbin; do
        if [ -e "$WORK_DIR/root/${sdir}/${req_applet}" ] || [ -L "$WORK_DIR/root/${sdir}/${req_applet}" ]; then
            found_applet=1
            break
        fi
    done
    if [ "$found_applet" -ne 1 ]; then
        printf 'ERROR: Required BusyBox applet "%s" missing from sataboot initrd\n' "$req_applet" >&2
        exit 1
    fi
done
if [ -f "$WORK_DIR/upstream-extract/etc/udhcpc.script" ]; then
    cp -a "$WORK_DIR/upstream-extract/etc/udhcpc.script" "$WORK_DIR/root/etc/udhcpc.script"
else
    cat > "$WORK_DIR/root/etc/udhcpc.script" <<'EOF'
#!/bin/sh
case "$1" in
    deconfig) ip addr flush dev "$interface" ;;
    bound|renew)
        ip addr flush dev "$interface"
        ip addr add "$ip/${subnet:-24}" dev "$interface"
        [ -n "${router:-}" ] && ip route replace default via "$router" dev "$interface"
        ;;
esac
EOF
    chmod 0755 "$WORK_DIR/root/etc/udhcpc.script"
fi

# Extract exact matching storage kernel modules from modules.tar.xz
tar -xJf "${UPSTREAM_DIR}/modules.tar.xz" -C "$WORK_DIR/mods"
for ko in phy-rtk-sata.ko usb-storage.ko uas.ko; do
    found="$(find "$WORK_DIR/mods" -name "$ko" | head -n 1)"
    if [ -z "$found" ]; then
        printf 'ERROR: Module %s not found in modules.tar.xz\n' "$ko" >&2
        exit 1
    fi
    cp -a "$found" "$WORK_DIR/root/lib/modules/${ko}"
done

cat > "$WORK_DIR/root/init" <<'EOF'
#!/bin/sh
export PATH=/bin:/sbin:/usr/bin:/usr/sbin

mkdir -p /dev /proc /sys /tmp /run /newroot
[ -c /dev/console ] || mknod /dev/console c 5 1
[ -c /dev/null ]    || mknod /dev/null c 1 3
exec </dev/console >/dev/console 2>&1

mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev

echo "[wdmch-boot] Starting Linux $(uname -r) SATA boot initrd..."

# Load ONLY internal SATA PHY during normal boot so attached USB drives/sticks
# cannot race SATA spin-up or shadow LABEL=WDMCH_ROOT. usb-storage/uas remain
# bundled for fallback_rescue() and are loaded later by udev once root is mounted.
[ -f /lib/modules/phy-rtk-sata.ko ] && insmod /lib/modules/phy-rtk-sata.ko 2>/dev/null || true

is_usb_block_dev() {
    dev_path="$1"
    dev_base="${dev_path##*/}"
    [ -n "$dev_base" ] || return 1
    blk_sys="/sys/class/block/${dev_base}"
    [ -e "$blk_sys" ] || return 1
    if command -v readlink >/dev/null 2>&1; then
        real_sys="$(readlink -f "$blk_sys" 2>/dev/null || true)"
        case "$real_sys" in
            */usb*) return 0 ;;
        esac
    fi
    return 1
}

# Wait dynamically for internal SATA link (host1/host2 on ahci_rtd1295).
# Breaks immediately on detection (~1-2s on SSD), while allowing up to 25s
# for high-capacity 3.5" mechanical NAS HDDs to complete cold spin-up.
i=0
while [ "$i" -lt 25 ]; do
    sata_ready=0
    for scsi_dev in /sys/bus/scsi/devices/*:0:0:0; do
        [ -e "$scsi_dev" ] || continue
        if command -v readlink >/dev/null 2>&1; then
            real_scsi="$(readlink -f "$scsi_dev" 2>/dev/null || true)"
            case "$real_scsi" in
                */usb*) continue ;;
                */sata*|*/ata*) sata_ready=1; break ;;
            esac
        fi
        case "$scsi_dev" in
            */1:0:0:0|*/2:0:0:0) sata_ready=1; break ;;
        esac
    done
    if [ "$sata_ready" -eq 1 ]; then
        echo "[wdmch-boot] Internal SATA disk detected after ${i}s."
        sleep 1
        break
    fi
    sleep 1
    i=$((i + 1))
done

mdev -s 2>/dev/null || true

# Open RTD1295 USB clock gate (CRT 0x0c bit4) and drive rear USB port VBUS
# (misc-gpio 19: dir @0x9801b100, out @0x9801b110), matching symops/monarch-6.18
# v6.18.59 initramfs. Called ONLY after WDMCH_ROOT is mounted (or in fallback_rescue)
# so attached USB drives never race internal SATA spin-up during boot.
enable_usb_power() {
    if [ -x /bin/busybox ]; then
        v=$(/bin/busybox devmem 0x9800000c 2>/dev/null) &&
            /bin/busybox devmem 0x9800000c 32 $((v | 0x10)) 2>/dev/null || true
        v=$(/bin/busybox devmem 0x9801b100 2>/dev/null) &&
            /bin/busybox devmem 0x9801b100 32 $((v | 0x80000)) 2>/dev/null || true
        v=$(/bin/busybox devmem 0x9801b110 2>/dev/null) &&
            /bin/busybox devmem 0x9801b110 32 $((v | 0x80000)) 2>/dev/null || true
        echo "[wdmch-boot] USB clock gate & VBUS GPIO19 enabled."
    fi
}

fallback_rescue() {
    echo "[wdmch-boot] ERROR: $1"
    echo "[wdmch-boot] Entering Network Rescue Fallback..."
    enable_usb_power
    for ko in /lib/modules/usb-storage.ko /lib/modules/uas.ko; do
        [ -f "$ko" ] && insmod "$ko" 2>/dev/null || true
    done
    mdev -s 2>/dev/null || true
    mkdir -p /dev/pts /etc
    mount -t devpts devpts /dev/pts 2>/dev/null || true
    [ -f /etc/passwd ] || echo "root::0:0:root:/:/bin/sh" > /etc/passwd
    ip link set lo up 2>/dev/null || ifconfig lo 127.0.0.1 up 2>/dev/null || true
    ip link set eth0 up 2>/dev/null || ifconfig eth0 up 2>/dev/null || true
    udhcpc -i eth0 -s /etc/udhcpc.script -t 8 -T 2 -n -q 2>/dev/null || true
    addr="$(ip -4 addr show eth0 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -n 1)"
    [ -n "$addr" ] || addr="$(ifconfig eth0 2>/dev/null | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p' | head -n 1)"
    if [ -z "$addr" ]; then
        ip addr add 192.168.1.222/24 dev eth0 2>/dev/null || ifconfig eth0 192.168.1.222 netmask 255.255.255.0 up 2>/dev/null || true
        addr="192.168.1.222"
    fi
    telnetd -l /bin/sh 2>/dev/null &
    echo "[wdmch-boot] Rescue shell available: telnet ${addr}"
    exec /bin/sh -i
}

# Locate root partition by filesystem label WDMCH_ROOT (preferring internal SATA, never USB)
ROOT_DEV=""
tries=0
while [ -z "$ROOT_DEV" ] && [ "$tries" -lt 8 ]; do
    if command -v blkid >/dev/null 2>&1; then
        for cand_dev in $(blkid 2>/dev/null | sed -n '/LABEL="WDMCH_ROOT"/s/:.*//p'); do
            [ -b "$cand_dev" ] || continue
            if is_usb_block_dev "$cand_dev"; then
                echo "[wdmch-boot] WARN: Ignoring external USB device ${cand_dev} with duplicate LABEL=WDMCH_ROOT"
                continue
            fi
            ROOT_DEV="$cand_dev"
            break
        done
    fi
    if [ -z "$ROOT_DEV" ] && command -v findfs >/dev/null 2>&1; then
        cand_dev="$(findfs LABEL=WDMCH_ROOT 2>/dev/null || true)"
        if [ -n "$cand_dev" ] && ! is_usb_block_dev "$cand_dev"; then
            ROOT_DEV="$cand_dev"
        fi
    fi
    [ -n "$ROOT_DEV" ] && break
    mdev -s 2>/dev/null || true
    sleep 1
    tries=$((tries + 1))
done

[ -n "$ROOT_DEV" ] || fallback_rescue "Could not locate filesystem LABEL=WDMCH_ROOT"

echo "[wdmch-boot] Mounting ${ROOT_DEV} (LABEL=WDMCH_ROOT)..."
mount -t ext4 -o ro "$ROOT_DEV" /newroot || fallback_rescue "Failed to mount ${ROOT_DEV}"

INIT_BIN=""
for cand in /sbin/init /lib/systemd/systemd /bin/init; do
    if [ -x "/newroot${cand}" ] || [ -L "/newroot${cand}" ]; then
        INIT_BIN="$cand"
        break
    fi
done
[ -n "$INIT_BIN" ] || fallback_rescue "No executable init found on ${ROOT_DEV}"

# Now that internal WDMCH_ROOT is mounted and validated, power the rear USB 3.0
# port so udev/eudev in the installed OS can hotplug external USB storage cleanly.
enable_usb_power

echo "[wdmch-boot] Switching root -> ${INIT_BIN}"
umount /proc /sys 2>/dev/null || true
mount --move /dev /newroot/dev 2>/dev/null || umount /dev 2>/dev/null || true
exec switch_root /newroot "$INIT_BIN"
fallback_rescue "switch_root failed unexpectedly"
EOF
chmod 0755 "$WORK_DIR/root/init"

(
    cd "$WORK_DIR/root"
    find . -print0 | LC_ALL=C sort -z | cpio --null -o -H newc --quiet | gzip -9 > "$OUT_BIN"
)

size_bytes="$(stat -c '%s' "$OUT_BIN")"
max_bytes=$((4 * 1024 * 1024))
if [ "$size_bytes" -gt "$max_bytes" ]; then
    printf 'ERROR: sataboot-rootfs.bin (%d bytes) exceeds 4 MiB safety ceiling\n' "$size_bytes" >&2
    exit 1
fi
printf '[sataboot] Built %s (%d bytes)\n' "$OUT_BIN" "$size_bytes"
