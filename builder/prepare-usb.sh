#!/usr/bin/env bash
# Copy and verify the WDMCH FAT32 USB installer tree onto a mounted USB stick
# (or format a removable USB stick as MBR + single FAT32 partition).
set -euo pipefail

TREE=""
DEVICE=""
MOUNT_DIR=""

usage() {
    cat <<EOF
Usage:
  $(basename "$0") --mount /mnt/usb --tree dist/usb-tree      (copy & verify onto existing FAT32 stick)
  $(basename "$0") --device /dev/sdX --tree dist/usb-tree     (DESTRUCTIVE: MBR+FAT32 format, copy & verify)
  $(basename "$0") --verify /mnt/usb                          (read-only verification of prepared stick)
EOF
}

VERIFY_DIR=""
while [ $# -gt 0 ]; do
    case "$1" in
        --tree)   TREE="$2"; shift 2 ;;
        --device) DEVICE="$2"; shift 2 ;;
        --mount)  MOUNT_DIR="$2"; shift 2 ;;
        --verify) VERIFY_DIR="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) printf 'ERROR: Unknown option: %s\n' "$1" >&2; usage >&2; exit 1 ;;
    esac
done

verify_stick() {
    local dir="$1"
    printf '[verify] Checking USB stick layout at %s ...\n' "$dir"
    if [ -d "${dir}/boot" ]; then
        printf 'ERROR: Found forbidden boot/ directory — U-Boot reads fixed filenames from stick ROOT!\n' >&2
        exit 1
    fi
    for req in sata.uImage rescue.sata.dtb rescue.root.sata.cpio.gz_pad.img wdmch-install.conf SHA256SUMS; do
        if [ ! -s "${dir}/${req}" ]; then
            printf 'ERROR: Missing required file on stick: %s\n' "$req" >&2
            exit 1
        fi
    done
    local rsz
    rsz="$(stat -c '%s' "${dir}/rescue.root.sata.cpio.gz_pad.img")"
    if [ "$rsz" -ne 4194304 ]; then
        printf 'ERROR: rescue.root.sata.cpio.gz_pad.img size is %d (must be exact 4194304)\n' "$rsz" >&2
        exit 1
    fi
    (cd "$dir" && sha256sum -c SHA256SUMS)
    printf '[verify] USB stick passed all checks!\n'
}

if [ -n "$VERIFY_DIR" ]; then
    verify_stick "$VERIFY_DIR"
    exit 0
fi

[ -d "$TREE" ] || { printf 'ERROR: Missing --tree directory: %s\n' "$TREE" >&2; exit 1; }

if [ -n "$DEVICE" ]; then
    base="$(basename "$DEVICE")"
    rem="$(cat "/sys/block/${base}/removable" 2>/dev/null || echo 0)"
    if [ "$rem" != "1" ]; then
        printf 'ERROR: Refusing to format non-removable device %s\n' "$DEVICE" >&2
        exit 1
    fi
    printf 'WARNING: Formatting removable USB drive %s as MBR + FAT32 (WDMCH_USB).\n' "$DEVICE"
    printf 'Type YES to continue: '
    IFS= read -r ans
    [ "$ans" = "YES" ] || exit 1

    umount "${DEVICE}"?* 2>/dev/null || true
    printf 'label: dos\n,,c,*\n' | sfdisk --wipe always "$DEVICE"
    partprobe "$DEVICE" || true
    sleep 2
    mkfs.vfat -F 32 -n WDMCH_USB "${DEVICE}1"
    MOUNT_DIR="$(mktemp -d)"
    trap 'sync; umount "$MOUNT_DIR" 2>/dev/null || true; rmdir "$MOUNT_DIR" 2>/dev/null || true' EXIT
    mount "${DEVICE}1" "$MOUNT_DIR"
fi

[ -n "$MOUNT_DIR" ] && [ -d "$MOUNT_DIR" ] || { printf 'ERROR: Specify --mount or --device\n' >&2; exit 1; }

cp -r "${TREE}/." "${MOUNT_DIR}/"
sync
verify_stick "$MOUNT_DIR"
