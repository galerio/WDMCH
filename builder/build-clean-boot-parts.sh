#!/usr/bin/env bash
# Generate 100% clean-room, open-source boot metadata partitions for blank SSDs:
#   1. fwtable-clean.bin  (p1 FW_TABLE, 1024 bytes, VERONA__ v1, audio slots disabled)
#   2. config-part.img.xz (p18 CONFIG, 32 MiB FAT32 containing 16-byte bootConfig)
#
# Zero proprietary Western Digital binaries are used.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

BUILD_DIR="${1:-${REPO_ROOT}/build}"
mkdir -p "$BUILD_DIR"
BUILD_DIR="$(cd -- "$BUILD_DIR" && pwd)"
CLEAN_DIR="${BUILD_DIR}/clean-boot"
mkdir -p "$CLEAN_DIR"

# 1. Synthesize clean-room VERONA FW_TABLE (1024 bytes)
python3 "${SCRIPT_DIR}/gen-clean-fwtable.py" -o "${CLEAN_DIR}/fwtable-clean.bin"

# 2. Synthesize clean-room p18 CONFIG (32 MiB FAT32 with 16-byte "bootConfig")
# Format verified against U-Boot cmd_boot.c:4257:
#   fatload sata 0:12 0x4000000 bootConfig 10
# Content: "0:F:0:;" zero-padded to 16 bytes -> BOOT_STATE_NO_OTA (boots active A/B slot,
# and our installer writes identical Linux 6.18.59 into BOTH A and B slots).
CFG_IMG="${CLEAN_DIR}/config-part.img"
BOOTCFG_FILE="${CLEAN_DIR}/bootConfig"

rm -f "$CFG_IMG" "${CFG_IMG}.xz" "$BOOTCFG_FILE"
printf '0:F:0:;\000\000\000\000\000\000\000\000\000' > "$BOOTCFG_FILE"

cfg_len="$(stat -c '%s' "$BOOTCFG_FILE")"
if [ "$cfg_len" -ne 16 ]; then
    printf 'ERROR: bootConfig must be exactly 16 bytes (got %d)\n' "$cfg_len" >&2
    exit 1
fi

truncate -s 32M "$CFG_IMG"

if command -v mkfs.vfat >/dev/null 2>&1; then
    mkfs.vfat -F 32 -n CONFIG "$CFG_IMG" >/dev/null
elif command -v mkfs.fat >/dev/null 2>&1; then
    mkfs.fat -F 32 -n CONFIG "$CFG_IMG" >/dev/null
else
    printf 'ERROR: mkfs.vfat / mkfs.fat (dosfstools) is required to build config-part.img\n' >&2
    exit 1
fi

if command -v mcopy >/dev/null 2>&1; then
    # Rootless FAT32 population via mtools (works in unprivileged CI containers!)
    MTOOLS_SKIP_CHECK=1 mcopy -i "$CFG_IMG" "$BOOTCFG_FILE" ::bootConfig
    MTOOLS_SKIP_CHECK=1 mdir -i "$CFG_IMG" :: | grep -qi 'bootConfig'
elif [ "$(id -u)" -eq 0 ]; then
    tmp_mnt="$(mktemp -d)"
    trap 'umount "$tmp_mnt" 2>/dev/null || true; rmdir "$tmp_mnt" 2>/dev/null || true' EXIT
    mount -o loop "$CFG_IMG" "$tmp_mnt"
    cp "$BOOTCFG_FILE" "${tmp_mnt}/bootConfig"
    sync
    umount "$tmp_mnt"
    rmdir "$tmp_mnt"
    trap - EXIT
else
    printf 'ERROR: mtools (mcopy) or root mount is required to populate config-part.img\n' >&2
    exit 1
fi

xz -9 -f "$CFG_IMG"
printf '[clean-boot] Built %s (%s)\n' "${CFG_IMG}.xz" "$(du -h "${CFG_IMG}.xz" | awk '{print $1}')"
