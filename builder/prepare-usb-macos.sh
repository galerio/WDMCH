#!/usr/bin/env bash
# Copy and verify the WDMCH FAT32 USB installer tree onto a mounted USB stick
# on macOS (or format an external USB stick as MBR + FAT32 via diskutil).
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

TREE="${REPO_ROOT}/dist/usb-tree"
TREE_EXPLICIT=0
KIT_TAG=""
NO_AUTO_FETCH=0
DEVICE=""
MOUNT_DIR=""
CONFIG_PATH=""
SSH_KEYS_PATH=""
ASSUME_YES=0
VERIFY_DIR=""

usage() {
    cat <<EOF
Usage:
  $(basename "$0") --mount /Volumes/WDMCH_USB [--tree dist/usb-tree]   (copy & verify onto existing FAT32 stick)
  $(basename "$0") --device /dev/diskN [--tree dist/usb-tree]          (DESTRUCTIVE: MBR+FAT32 format via diskutil, copy & verify)
  $(basename "$0") --verify /Volumes/WDMCH_USB                         (read-only verification of prepared stick)

Options:
  --tree DIR         Assembled USB kit directory (default: dist/usb-tree; auto-downloaded if missing)
  --kit-tag TAG      Download a specific GitHub release tag (e.g. v0.1.0-alpha.1)
  --no-auto-fetch    Do not auto-download the kit if missing
  --config FILE      Copy custom wdmch-install.conf onto the USB stick root
  --ssh-keys FILE    Copy SSH public key(s) to authorized_keys on the USB stick root
  --yes              Skip interactive confirmation prompt when formatting --device
  -h, --help         Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --tree)          TREE="$2"; TREE_EXPLICIT=1; shift 2 ;;
        --kit-tag)       KIT_TAG="$2"; shift 2 ;;
        --no-auto-fetch) NO_AUTO_FETCH=1; shift ;;
        --device)        DEVICE="$2"; shift 2 ;;
        --mount)         MOUNT_DIR="$2"; shift 2 ;;
        --config)        CONFIG_PATH="$2"; shift 2 ;;
        --ssh-keys)      SSH_KEYS_PATH="$2"; shift 2 ;;
        --yes)           ASSUME_YES=1; shift ;;
        --verify)        VERIFY_DIR="$2"; shift 2 ;;
        -h|--help)       usage; exit 0 ;;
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
    rsz="$(stat -f '%z' "${dir}/rescue.root.sata.cpio.gz_pad.img")"
    if [ "$rsz" -ne 4194304 ]; then
        printf 'ERROR: rescue.root.sata.cpio.gz_pad.img size is %d (must be exact 4194304)\n' "$rsz" >&2
        exit 1
    fi
    (cd "$dir" && shasum -a 256 -c SHA256SUMS)
    printf '[verify] USB stick passed all checks!\n'
}

guard_macos_usb_disk() {
    local dev="$1"
    if [ "$(uname -s)" != "Darwin" ]; then
        printf 'ERROR: prepare-usb-macos.sh must run on macOS (Darwin).\n' >&2
        exit 1
    fi

    local disk_id="${dev#/dev/}"
    if [[ ! "$disk_id" =~ ^disk[0-9]+$ ]]; then
        printf 'ERROR: Specify a whole disk identifier like /dev/disk2 (got "%s").\n' "$dev" >&2
        exit 1
    fi

    local root_info root_whole
    root_info="$(diskutil info / 2>/dev/null || true)"
    root_whole="$(printf '%s\n' "$root_info" | awk -F: '/Part of Whole:/ { gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2; exit }')"
    if [ "$disk_id" = "$root_whole" ]; then
        printf 'SAFETY GUARD: Refusing to format %s — it is the macOS root system disk!\n' "$dev" >&2
        exit 1
    fi

    # Check APFS physical stores backing "/" so synthesized containers never hide the physical disk
    local root_apfs_stores
    root_apfs_stores="$(diskutil apfs list 2>/dev/null | awk '/APFS Physical Store Disk:/ { print $NF }' || true)"
    while IFS= read -r st; do
        [ -n "$st" ] || continue
        local st_whole
        st_whole="$(diskutil info "$st" 2>/dev/null | awk -F: '/Part of Whole:/ { gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2; exit }' || true)"
        if [ "$disk_id" = "$st_whole" ]; then
            printf 'SAFETY GUARD: Refusing to format %s — it is an APFS Physical Store for macOS!\n' "$dev" >&2
            exit 1
        fi
    done <<< "$root_apfs_stores"

    local info internal proto removable_media ejectable
    info="$(diskutil info "$disk_id" 2>/dev/null || true)"
    if [ -z "$info" ]; then
        printf 'ERROR: Could not inspect disk %s via diskutil.\n' "$dev" >&2
        exit 1
    fi
    internal="$(printf '%s\n' "$info" | awk -F: '/Device Location:/ { gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2; exit }')"
    proto="$(printf '%s\n' "$info" | awk -F: '/Protocol:/ { gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2; exit }')"
    removable_media="$(printf '%s\n' "$info" | awk -F: '/Removable Media:/ { gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2; exit }')"
    ejectable="$(printf '%s\n' "$info" | awk -F: '/Ejectable:/ { gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2; exit }')"

    if [ "$internal" = "Internal" ]; then
        printf 'SAFETY GUARD: Refusing to format internal disk %s.\n' "$dev" >&2
        exit 1
    fi
    if [ "$proto" != "USB" ] && [ "$removable_media" != "Removable" ] && [ "$ejectable" != "Yes" ]; then
        printf 'SAFETY GUARD: Refusing to format non-USB / non-removable disk %s (Protocol=%s).\n' "$dev" "$proto" >&2
        exit 1
    fi
}

if [ -n "$VERIFY_DIR" ]; then
    verify_stick "$VERIFY_DIR"
    exit 0
fi

if [ ! -s "${TREE}/sata.uImage" ]; then
    if [ "$NO_AUTO_FETCH" -eq 0 ] && { [ "$TREE_EXPLICIT" -eq 0 ] || [ "$TREE" = "dist/usb-tree" ] || [ "$TREE" = "${REPO_ROOT}/dist/usb-tree" ]; }; then
        printf '[prepare-usb-macos] Local kit not found in %s — auto-downloading from GitHub Releases...\n' "$TREE"
        fetch_args=(--dest "$TREE")
        [ -n "$KIT_TAG" ] && fetch_args+=(--tag "$KIT_TAG")
        bash "${SCRIPT_DIR}/fetch-kit.sh" "${fetch_args[@]}"
    else
        printf 'ERROR: Missing WDMCH USB kit directory: %s\n' "$TREE" >&2
        exit 1
    fi
fi

if [ -n "$DEVICE" ]; then
    guard_macos_usb_disk "$DEVICE"
    if [ "$ASSUME_YES" -ne 1 ]; then
        printf 'WARNING: Formatting external USB drive %s as MBR + FAT32 (WDMCH_USB).\n' "$DEVICE"
        printf 'Type YES to continue: '
        IFS= read -r ans
        [ "$ans" = "YES" ] || exit 1
    fi

    diskutil unmountDisk "$DEVICE" >/dev/null || true
    diskutil eraseDisk FAT32 WDMCH_USB MBRFormat "$DEVICE"
    sleep 2
    disk_id="${DEVICE#/dev/}"
    part1="${disk_id}s1"
    MOUNT_DIR="$(diskutil info "$part1" | awk -F: '/Mount Point:/ { gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2; exit }')"
    if [ -z "$MOUNT_DIR" ] || [ ! -d "$MOUNT_DIR" ]; then
        diskutil mount "$part1" >/dev/null
        MOUNT_DIR="$(diskutil info "$part1" | awk -F: '/Mount Point:/ { gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2; exit }')"
    fi
fi

[ -n "$MOUNT_DIR" ] && [ -d "$MOUNT_DIR" ] || { printf 'ERROR: Specify --mount or --device\n' >&2; exit 1; }

if [ -d "${MOUNT_DIR}/boot" ]; then
    printf 'ERROR: Target %s already contains a forbidden boot/ directory — remove it or format the stick first!\n' "$MOUNT_DIR" >&2
    exit 1
fi

# Prevent macOS AppleDouble (._*) metadata files on the FAT32 boot partition
COPYFILE_DISABLE=1 cp -R "${TREE}/." "${MOUNT_DIR}/"
if [ -n "$CONFIG_PATH" ]; then
    [ -f "$CONFIG_PATH" ] || { printf 'ERROR: Config file not found: %s\n' "$CONFIG_PATH" >&2; exit 1; }
    cp -f "$CONFIG_PATH" "${MOUNT_DIR}/wdmch-install.conf"
fi
if [ -n "$SSH_KEYS_PATH" ]; then
    [ -s "$SSH_KEYS_PATH" ] || { printf 'ERROR: SSH public keys file missing or empty: %s\n' "$SSH_KEYS_PATH" >&2; exit 1; }
    tr -d '\r' < "$SSH_KEYS_PATH" > "${MOUNT_DIR}/authorized_keys"
fi
sync
verify_stick "$MOUNT_DIR"
