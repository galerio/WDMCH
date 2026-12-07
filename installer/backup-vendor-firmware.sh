#!/bin/sh
# Read-only backup utility to extract vendor firmware partitions (p1, p7, p9..p18)
# from an existing WD My Cloud Home internal disk onto a USB drive.
# POSIX /bin/sh compatible.
set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=installer/lib/safety-checks.sh
. "${SCRIPT_DIR}/lib/safety-checks.sh"

SOURCE_DEV=""
OUT_DIR="/mnt/vendor-blobs-backup"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--device /dev/sdX] [--out-dir DIR]

Safely dumps read-only copies of WDMCH vendor partitions (p1 as fwtable1.bin,
and p7, p9..p18 as <N>.img) plus SHA256SUMS.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --device)  SOURCE_DEV="$2"; shift 2 ;;
        --out-dir) OUT_DIR="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) printf 'ERROR: Unknown option: %s\n' "$1" >&2; usage >&2; exit 1 ;;
    esac
done

[ -n "$SOURCE_DEV" ] || SOURCE_DEV="$(wdmch_detect_sata_disk)"

if [ ! -b "$SOURCE_DEV" ]; then
    printf 'ERROR: Source "%s" is not a block device\n' "$SOURCE_DEV" >&2
    exit 1
fi

REMOUNTED_MNT_RO=0
cleanup_backup() {
    sync || true
    if [ "$REMOUNTED_MNT_RO" -eq 1 ]; then
        mount -o remount,ro /mnt 2>/dev/null || true
    fi
}
trap cleanup_backup EXIT

# Rescue auto-mounts /mnt read-only (-o ro); temporarily remount rw when backing up onto /mnt
case "$OUT_DIR" in
    /mnt|/mnt/*)
        if [ -r /proc/mounts ] && awk '$2 == "/mnt" && ("," $4 ",") ~ /,ro,/ { found=1 } END { exit(found ? 0 : 1) }' /proc/mounts; then
            if mount -o remount,rw /mnt 2>/dev/null; then
                REMOUNTED_MNT_RO=1
            else
                printf 'ERROR: /mnt is mounted read-only and could not be remounted rw. Run "mount -o remount,rw /mnt" or pass --out-dir.\n' >&2
                exit 1
            fi
        fi
        ;;
esac

mkdir -p "$OUT_DIR"
printf 'Backing up vendor firmware partitions from %s to %s (read-only)...\n' "$SOURCE_DEV" "$OUT_DIR"

dd if="$(wdmch_part_path "$SOURCE_DEV" 1)" of="${OUT_DIR}/fwtable1.bin" bs=1M status=none
for p in 7 9 10 11 12 13 14 15 16 17 18; do
    part="$(wdmch_part_path "$SOURCE_DEV" "$p")"
    if [ ! -b "$part" ]; then
        printf 'ERROR: Expected partition %s not found\n' "$part" >&2
        exit 1
    fi
    printf '  Dumping p%d -> %s.img\n' "$p" "$p"
    dd if="$part" of="${OUT_DIR}/${p}.img" bs=1M status=none
done

(
    cd "$OUT_DIR"
    sha256sum fwtable1.bin 7.img 9.img 10.img 11.img 12.img 13.img 14.img 15.img 16.img 17.img 18.img > SHA256SUMS
)
sync
printf 'Backup completed. Checksums written to %s/SHA256SUMS\n' "$OUT_DIR"
