#!/usr/bin/env bash
# Copy and verify the WDMCH FAT32 USB installer tree onto a mounted USB stick
# (or format a removable USB stick as MBR + single FAT32 partition).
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

usage() {
    cat <<EOF
Usage:
  $(basename "$0") --mount /mnt/usb [--tree dist/usb-tree]    (copy & verify onto existing FAT32 stick)
  $(basename "$0") --device /dev/sdX [--tree dist/usb-tree]   (DESTRUCTIVE: MBR+FAT32 format, copy & verify)
  $(basename "$0") --verify /mnt/usb                          (read-only verification of prepared stick)

Options:
  --tree DIR         Assembled USB kit directory (default: dist/usb-tree; auto-downloaded
                     from GitHub Releases if missing)
  --kit-tag TAG      Download a specific GitHub release tag (e.g. v0.1.0-alpha.1)
  --no-auto-fetch    Do not auto-download the kit if missing
  --config FILE      Copy custom wdmch-install.conf onto the USB stick root
  --ssh-keys FILE    Copy SSH public key(s) to authorized_keys on the USB stick root
  --yes              Skip interactive confirmation prompt when formatting --device
  -h, --help         Show this help
EOF
}

VERIFY_DIR=""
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

if [ ! -s "${TREE}/sata.uImage" ]; then
    if [ "$NO_AUTO_FETCH" -eq 0 ] && { [ "$TREE_EXPLICIT" -eq 0 ] || [ "$TREE" = "dist/usb-tree" ] || [ "$TREE" = "${REPO_ROOT}/dist/usb-tree" ]; }; then
        printf '[prepare-usb] Local kit not found in %s — auto-downloading from GitHub Releases...\n' "$TREE"
        fetch_args=(--dest "$TREE")
        [ -n "$KIT_TAG" ] && fetch_args+=(--tag "$KIT_TAG")
        bash "${SCRIPT_DIR}/fetch-kit.sh" "${fetch_args[@]}"
    else
        printf 'ERROR: Missing WDMCH USB kit directory: %s\n' "$TREE" >&2
        printf '       Fix by running one of:\n' >&2
        printf '         1. bash builder/fetch-kit.sh              (download prebuilt kit from GitHub Releases)\n' >&2
        printf '         2. make build-usb                         (build kit locally from pinned upstream sources)\n' >&2
        exit 1
    fi
fi

if [ -n "$DEVICE" ]; then
    if [ ! -b "$DEVICE" ]; then
        printf 'ERROR: %s is not a block device\n' "$DEVICE" >&2
        exit 1
    fi
    real_dev="$(readlink -f "$DEVICE")"
    base="$(basename "$real_dev")"
    if [ -f "/sys/class/block/${base}/partition" ]; then
        printf 'ERROR: %s is a partition; specify the whole USB disk (e.g. /dev/sdb)\n' "$DEVICE" >&2
        exit 1
    fi
    if command -v lsblk >/dev/null 2>&1 && command -v findmnt >/dev/null 2>&1; then
        for mp in / /boot /boot/efi /home /var /usr; do
            src="$(findmnt -n -o SOURCE "$mp" 2>/dev/null | sed 's/\[.*\]$//' || true)"
            [ -n "$src" ] || continue
            # Walk full device stack (handles LVM, LUKS/dm-crypt, mdadm) back to physical disk(s)
            ancestors="$(lsblk -s -no NAME,TYPE "$src" 2>/dev/null | awk '$2 == "disk" { print $1 }' || true)"
            if [ -z "$ancestors" ]; then
                ancestors="$(lsblk -no PKNAME "$src" 2>/dev/null || true)"
            fi
            for anc in $ancestors; do
                if [ "/dev/${anc}" = "$real_dev" ]; then
                    printf 'SAFETY GUARD: Refusing to format %s — it hosts system mount %s\n' "$real_dev" "$mp" >&2
                    exit 1
                fi
            done
        done
    fi
    rem="$(cat "/sys/block/${base}/removable" 2>/dev/null || echo 0)"
    tran=""
    if command -v lsblk >/dev/null 2>&1; then
        tran="$(lsblk -dn -o TRAN "$real_dev" 2>/dev/null | tr -d '[:space:]' || true)"
    fi
    if [ "$rem" != "1" ] && [ "$tran" != "usb" ]; then
        printf 'ERROR: Refusing to format non-removable, non-USB device %s (removable=%s, tran=%s)\n' \
            "$DEVICE" "$rem" "${tran:-unknown}" >&2
        exit 1
    fi
    if [ "$ASSUME_YES" -ne 1 ]; then
        printf 'WARNING: Formatting removable USB drive %s as MBR + FAT32 (WDMCH_USB).\n' "$DEVICE"
        printf 'Type YES to continue: '
        IFS= read -r ans
        [ "$ans" = "YES" ] || exit 1
    fi

    umount "${real_dev}"?* 2>/dev/null || true
    printf 'label: dos\n,,c,*\n' | sfdisk --wipe always "$real_dev"
    partprobe "$real_dev" || true
    sleep 2
    part1="$real_dev"
    case "$real_dev" in
        *[0-9]) part1="${real_dev}p1" ;;
        *)      part1="${real_dev}1" ;;
    esac
    mkfs.vfat -F 32 -n WDMCH_USB "$part1"
    MOUNT_DIR="$(mktemp -d)"
    trap 'sync; umount "$MOUNT_DIR" 2>/dev/null || true; rmdir "$MOUNT_DIR" 2>/dev/null || true' EXIT
    mount "$part1" "$MOUNT_DIR"
fi

[ -n "$MOUNT_DIR" ] && [ -d "$MOUNT_DIR" ] || { printf 'ERROR: Specify --mount or --device\n' >&2; exit 1; }

if [ -d "${MOUNT_DIR}/boot" ]; then
    printf 'ERROR: Target %s already contains a forbidden boot/ directory — remove it or format the stick first!\n' "$MOUNT_DIR" >&2
    exit 1
fi

cp -r "${TREE}/." "${MOUNT_DIR}/"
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
