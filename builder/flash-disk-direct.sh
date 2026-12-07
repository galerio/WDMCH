#!/usr/bin/env bash
# Direct-to-Disk WDMCH Provisioning Tool (Linux host, or Windows via WSL2).
#
# Prepares a blank/used SATA SSD or mechanical NAS HDD attached directly to a PC
# (via USB-to-SATA adapter/dock or internal SATA port) using wdmch-install.conf —
# NO WDMCH USB rescue stick required! Just insert the prepared drive into the
# WDMCH and boot.
#
# Also supports --image FILE --image-size 64G|4T to create a loopback raw disk
# image for offline testing or bulk imaging.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=installer/lib/config-parser.sh
. "${REPO_ROOT}/installer/lib/config-parser.sh"
# shellcheck source=installer/lib/disk-layout.sh
. "${REPO_ROOT}/installer/lib/disk-layout.sh"
# shellcheck source=installer/lib/safety-checks.sh
. "${REPO_ROOT}/installer/lib/safety-checks.sh"

CONFIG_PATH="${REPO_ROOT}/config/wdmch-install.conf"
CONFIG_EXPLICIT=0
TREE_DIR="${REPO_ROOT}/dist/usb-tree"
TREE_EXPLICIT=0
KIT_TAG=""
NO_AUTO_FETCH=0
VENDOR_DIR=""
SSH_KEYS_OVERRIDE=""
TARGET_DEV=""
DISK_TYPE_OVERRIDE=""
DISK_TYPE_HINT=""
IMAGE_PATH=""
IMAGE_SIZE=""
DRY_RUN=0
ASSUME_YES=0

usage() {
    cat <<EOF
Usage: sudo $(basename "$0") [options]

Directly partitions, formats, deploys Linux 6.18 + rootfs, and flashes SATA
boot slots onto a SATA SSD or mechanical NAS HDD attached to this PC (no USB
rescue boot needed!).

Default mode is 100% BLOB-FREE (clean-room FW_TABLE + FAT32 CONFIG p18; zero
proprietary WD binaries required). If dist/usb-tree is missing, the prebuilt
open-source kit is downloaded and SHA-256 verified automatically from GitHub
Releases (pass --no-auto-fetch to stay strictly offline).

Target (choose ONE):
  --device /dev/sdX        Physical disk attached to this PC (USB-SATA or SATA)
  --image FILE             Create & provision a raw disk image file instead
  --image-size SIZE        Size for --image (e.g. 32G, 64G, 4T; default: 32G)

Inputs:
  --config FILE            Path to wdmch-install.conf (default: config/wdmch-install.conf)
  --tree DIR               Assembled kit directory (default: dist/usb-tree; auto-fetched if missing)
  --kit-tag TAG            Download a specific GitHub release tag (e.g. v0.1.0-alpha.1)
  --no-auto-fetch          Do not auto-download the kit if missing
  --disk-type TYPE         Override drive profile: auto | ssd | hdd
  --vendor-blobs DIR       OPTIONAL fallback: legacy WD blobs dir (fwtable1.bin, 7,9..18.img)
  --ssh-keys FILE          Override SSH authorized_keys file path

Safety:
  --dry-run                Validate everything & print GPT/Over-Provisioning plan; write NOTHING
  --yes                    Skip interactive confirmation prompt
  -h, --help               Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --device)         TARGET_DEV="$2"; shift 2 ;;
        --image)          IMAGE_PATH="$2"; shift 2 ;;
        --image-size)     IMAGE_SIZE="$2"; shift 2 ;;
        --config)         CONFIG_PATH="$2"; CONFIG_EXPLICIT=1; shift 2 ;;
        --tree)           TREE_DIR="$2"; TREE_EXPLICIT=1; shift 2 ;;
        --kit-tag)        KIT_TAG="$2"; shift 2 ;;
        --no-auto-fetch)  NO_AUTO_FETCH=1; shift ;;
        --disk-type)      DISK_TYPE_OVERRIDE="$2"; shift 2 ;;
        --disk-type-hint) DISK_TYPE_HINT="$2"; shift 2 ;;
        --vendor-blobs)   VENDOR_DIR="$2"; shift 2 ;;
        --ssh-keys)       SSH_KEYS_OVERRIDE="$2"; shift 2 ;;
        --dry-run)        DRY_RUN=1; shift ;;
        --yes)            ASSUME_YES=1; shift ;;
        -h|--help)        usage; exit 0 ;;
        *) printf 'ERROR: Unknown option: %s\n' "$1" >&2; usage >&2; exit 1 ;;
    esac
done

if [ -n "$TARGET_DEV" ] && [ -n "$IMAGE_PATH" ]; then
    printf 'ERROR: Specify either --device OR --image, not both.\n' >&2
    exit 1
fi
if [ -z "$TARGET_DEV" ] && [ -z "$IMAGE_PATH" ]; then
    printf 'ERROR: You must specify --device /dev/sdX or --image FILE.\n' >&2
    usage >&2
    exit 1
fi

if [ "$DRY_RUN" -eq 0 ] && [ "$(id -u)" -ne 0 ]; then
    printf 'ERROR: Direct disk flashing must run as root (use sudo).\n' >&2
    exit 1
fi

# Host-safety check: NEVER allow targeting the disk hosting /, /boot, or /home!
guard_host_disk() {
    local dev="$1"
    if [ ! -b "$dev" ]; then
        printf 'ERROR: %s is not a block device.\n' "$dev" >&2
        exit 1
    fi
    local real_dev
    real_dev="$(readlink -f "$dev")"
    local base
    base="$(basename "$real_dev")"
    if [ -f "/sys/class/block/${base}/partition" ]; then
        printf 'ERROR: %s is a partition; specify the whole disk (e.g. /dev/sdb).\n' "$dev" >&2
        exit 1
    fi

    # Check every critical host mountpoint's full underlying disk stack (LVM/LUKS/mdadm safe)
    if command -v lsblk >/dev/null 2>&1; then
        for mp in / /boot /boot/efi /home /var /usr; do
            local src ancestors anc
            src="$(findmnt -n -o SOURCE "$mp" 2>/dev/null | sed 's/\[.*\]$//' || true)"
            [ -n "$src" ] || continue
            ancestors="$(lsblk -s -no NAME,TYPE "$src" 2>/dev/null | awk '$2 == "disk" { print $1 }' || true)"
            if [ -z "$ancestors" ]; then
                ancestors="$(lsblk -no PKNAME "$src" 2>/dev/null || true)"
            fi
            for anc in $ancestors; do
                if [ "/dev/${anc}" = "$real_dev" ]; then
                    printf 'SAFETY GUARD: Refusing to wipe %s — it hosts your PC mount %s!\n' "$real_dev" "$mp" >&2
                    exit 1
                fi
            done
        done
    fi

    # Refuse native 4Kn drives (Monarch U-Boot FW_TABLE requires 512-byte logical sectors)
    local log_ss=""
    if [ -r "/sys/block/${base}/queue/logical_block_size" ]; then
        log_ss="$(tr -d '[:space:]' < "/sys/block/${base}/queue/logical_block_size" 2>/dev/null || true)"
    elif command -v blockdev >/dev/null 2>&1; then
        log_ss="$(blockdev --getss "$real_dev" 2>/dev/null | tr -d '[:space:]' || true)"
    fi
    if [ -n "$log_ss" ] && [ "$log_ss" != "512" ]; then
        printf 'SAFETY GUARD: %s reports logical sector size %s bytes (native 4Kn is unsupported by Monarch U-Boot; use a 512n or 512e drive).\n' \
            "$real_dev" "$log_ss" >&2
        exit 1
    fi

    # Refuse if any partition on target is currently mounted (exact disk/partition match;
    # avoids prefix collisions like /dev/loop1 vs /dev/loop10 or /dev/sda vs /dev/sdaa1)
    if [ -r /proc/mounts ]; then
        if awk -v d="$real_dev" 'BEGIN { pre = (d ~ /[0-9]$/ ? "^" d "p[0-9]+$" : "^" d "[0-9]+$") } ($1 == d || $1 ~ pre) { found=1 } END { exit(found ? 0 : 1) }' /proc/mounts; then
            printf 'SAFETY GUARD: %s has mounted partition(s). Unmount them first.\n' "$real_dev" >&2
            exit 1
        fi
    fi
}

# Resolve host-native verona-tool binary (build pure-Go host binary on demand)
resolve_host_verona() {
    local build_base="${WDMCH_BUILD_DIR:-}"
    if [ -z "$build_base" ]; then
        if [ -w "${REPO_ROOT}/build" ] || { [ ! -e "${REPO_ROOT}/build" ] && [ -w "$REPO_ROOT" ]; }; then
            build_base="${REPO_ROOT}/build"
        else
            build_base="${XDG_CACHE_HOME:-/tmp}/wdmch-build"
        fi
    fi
    local out_bin="${build_base}/verona-tool-host"
    if [ -x "$out_bin" ]; then
        printf '%s' "$out_bin"
        return 0
    fi
    if [ -x "${REPO_ROOT}/build/verona-tool-host" ]; then
        printf '%s' "${REPO_ROOT}/build/verona-tool-host"
        return 0
    fi
    if command -v verona-tool >/dev/null 2>&1; then
        command -v verona-tool
        return 0
    fi
    # If running on arm64 host, payload verona-tool works directly
    if [ "$(uname -m)" = "aarch64" ] && [ -x "${TREE_DIR}/payload/verona-tool" ]; then
        printf '%s' "${TREE_DIR}/payload/verona-tool"
        return 0
    fi
    # Build host-native pure-Go verona-tool from pinned commit
    if command -v go >/dev/null 2>&1; then
        # shellcheck source=config/sources.lock.env
        . "${REPO_ROOT}/config/sources.lock.env"
        local src="${build_base}/verona-tool-src"
        mkdir -p "$build_base"
        if [ ! -d "${src}/.git" ]; then
            git clone --filter=blob:none "$VERONA_REPO" "$src" >/dev/null
        fi
        git -C "$src" fetch --depth 1 origin "$VERONA_COMMIT" >/dev/null 2>&1 || true
        git -C "$src" checkout --force "$VERONA_COMMIT" >/dev/null
        (cd "$src" && CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o "$out_bin" ./cmd/verona-tool)
        chmod 0755 "$out_bin"
        printf '%s' "$out_bin"
        return 0
    fi
    printf 'ERROR: Host verona-tool not found and Go toolchain unavailable to build it.\n' >&2
    exit 1
}

# Hash password without needing ARM64 chroot/QEMU
set_root_password_offline() {
    local target_mnt="$1"
    local plain="$2"
    local hash=""
    if command -v openssl >/dev/null 2>&1; then
        hash="$(printf '%s' "$plain" | openssl passwd -6 -stdin)"
    elif command -v mkpasswd >/dev/null 2>&1; then
        hash="$(printf '%s' "$plain" | mkpasswd -m sha-512 --stdin)"
    else
        printf 'ERROR: Neither openssl nor mkpasswd is available to hash INITIAL_ROOT_PASSWORD.\n' >&2
        return 1
    fi
    awk -F: -v OFS=: -v h="$hash" '$1 == "root" { $2 = h } { print }' \
        "${target_mnt}/etc/shadow" > "${target_mnt}/etc/shadow.tmp"
    mv "${target_mnt}/etc/shadow.tmp" "${target_mnt}/etc/shadow"
    chmod 0640 "${target_mnt}/etc/shadow"
}

if [ ! -f "$CONFIG_PATH" ] && [ "$CONFIG_EXPLICIT" -eq 0 ]; then
    printf 'ERROR: Configuration file not found: %s\n' "$CONFIG_PATH" >&2
    printf '       First copy the template and customize it:\n' >&2
    printf '         cp config/wdmch-install.conf.example config/wdmch-install.conf\n' >&2
    printf '       (or pass --config config/wdmch-install.conf.example to use the defaults)\n' >&2
    exit 1
fi

printf '[1/8] Loading configuration: %s\n' "$CONFIG_PATH"
wdmch_config_load "$CONFIG_PATH"
if [ -n "$DISK_TYPE_OVERRIDE" ]; then
    DISK_TYPE="$DISK_TYPE_OVERRIDE"
    wdmch_config_validate
fi

# Auto-download prebuilt WDMCH kit from GitHub Releases when using default dist/usb-tree
if [ ! -s "${TREE_DIR}/sata.uImage" ]; then
    if [ "$NO_AUTO_FETCH" -eq 0 ] && { [ "$TREE_EXPLICIT" -eq 0 ] || [ "$TREE_DIR" = "dist/usb-tree" ] || [ "$TREE_DIR" = "${REPO_ROOT}/dist/usb-tree" ]; }; then
        printf '[1/8] Prebuilt kit not found in %s — auto-downloading from GitHub Releases...\n' "$TREE_DIR"
        fetch_args=(--dest "$TREE_DIR")
        [ -n "$KIT_TAG" ] && fetch_args+=(--tag "$KIT_TAG")
        bash "${SCRIPT_DIR}/fetch-kit.sh" "${fetch_args[@]}"
    fi
fi

BOOT_META_MODE="clean-room"
BLOBS_DIR=""
if [ -n "$VENDOR_DIR" ]; then
    BOOT_META_MODE="vendor-blobs"
    BLOBS_DIR="$VENDOR_DIR"
fi

# Locate SSH keys file
SSH_KEYS_PATH="$SSH_KEYS_OVERRIDE"
if [ -z "$SSH_KEYS_PATH" ]; then
    if [ -f "${TREE_DIR}/${SSH_KEYS_FILE}" ]; then
        SSH_KEYS_PATH="${TREE_DIR}/${SSH_KEYS_FILE}"
    elif [ -f "${REPO_ROOT}/config/${SSH_KEYS_FILE}" ]; then
        SSH_KEYS_PATH="${REPO_ROOT}/config/${SSH_KEYS_FILE}"
    fi
fi

# Validate required artifacts exist
missing=0
for f in \
    "${TREE_DIR}/sata.uImage" \
    "${TREE_DIR}/rescue.sata.dtb" \
    "${TREE_DIR}/rescue.root.sata.cpio.gz_pad.img" \
    "${TREE_DIR}/payload/sataboot-rootfs.bin" \
    "${TREE_DIR}/payload/modules.tar.xz" \
    "${TREE_DIR}/payload/verona-tool" \
    "${TREE_DIR}/payload/rootfs/${DISTRO}-arm64.tar.xz"
do
    if [ ! -s "$f" ]; then
        printf 'ERROR: Missing required file: %s\n' "$f" >&2
        missing=$((missing + 1))
    fi
done

if [ "$BOOT_META_MODE" = "vendor-blobs" ]; then
    for f in \
        "${BLOBS_DIR}/fwtable1.bin" \
        "${BLOBS_DIR}/7.img" "${BLOBS_DIR}/9.img" "${BLOBS_DIR}/10.img" \
        "${BLOBS_DIR}/11.img" "${BLOBS_DIR}/12.img" "${BLOBS_DIR}/13.img" \
        "${BLOBS_DIR}/14.img" "${BLOBS_DIR}/15.img" "${BLOBS_DIR}/16.img" \
        "${BLOBS_DIR}/17.img" "${BLOBS_DIR}/18.img"
    do
        if [ ! -s "$f" ]; then
            printf 'ERROR: Missing required vendor blob: %s\n' "$f" >&2
            missing=$((missing + 1))
        fi
    done
fi
if [ "$missing" -ne 0 ]; then
    printf '\nHint: Populate %s by running either:\n' "$TREE_DIR" >&2
    printf '  1. bash builder/fetch-kit.sh     (auto-download verified prebuilt kit from GitHub Releases)\n' >&2
    printf '  2. make build-usb                (build kit locally from pinned upstream sources)\n' >&2
    exit 1
fi

if [ "$SSH_ALLOW_PASSWORD" = "no" ] && { [ -z "$SSH_KEYS_PATH" ] || [ ! -s "$SSH_KEYS_PATH" ]; }; then
    printf 'ERROR: SSH_ALLOW_PASSWORD="no" but no SSH public keys file found (pass --ssh-keys FILE).\n' >&2
    exit 1
fi
if [ "$SSH_ALLOW_PASSWORD" = "yes" ] && [ -z "$INITIAL_ROOT_PASSWORD" ] && { [ -z "$SSH_KEYS_PATH" ] || [ ! -s "$SSH_KEYS_PATH" ]; }; then
    printf 'ERROR: SSH_ALLOW_PASSWORD="yes" with empty INITIAL_ROOT_PASSWORD and no SSH keys would lock out root login.\n' >&2
    printf '       Set INITIAL_ROOT_PASSWORD or provide --ssh-keys FILE.\n' >&2
    exit 1
fi

printf '[2/8] Validating target & computing disk geometry...\n'
if [ -n "$TARGET_DEV" ]; then
    guard_host_disk "$TARGET_DEV"
    TOTAL_SECTORS="$(blockdev --getsz "$TARGET_DEV")"
    TARGET_LABEL="$TARGET_DEV"
    wdmch_probe_disk_type "$TARGET_DEV" "$DISK_TYPE_HINT"
else
    IMAGE_SIZE="${IMAGE_SIZE:-32G}"
    # Parse human size like 32G / 64G / 4T into 512-byte sectors for dry-run & creation
    case "$IMAGE_SIZE" in
        *T|*t)
            tb="${IMAGE_SIZE%[Tt]}"
            _wdmch_is_uint "$tb" || { printf 'ERROR: Invalid --image-size "%s"\n' "$IMAGE_SIZE" >&2; exit 1; }
            TOTAL_SECTORS=$((tb * 2147483648))
            ;;
        *G|*g)
            gb="${IMAGE_SIZE%[Gg]}"
            _wdmch_is_uint "$gb" || { printf 'ERROR: Invalid --image-size "%s"\n' "$IMAGE_SIZE" >&2; exit 1; }
            TOTAL_SECTORS=$((gb * 2097152))
            ;;
        *M|*m)
            mb="${IMAGE_SIZE%[Mm]}"
            _wdmch_is_uint "$mb" || { printf 'ERROR: Invalid --image-size "%s"\n' "$IMAGE_SIZE" >&2; exit 1; }
            TOTAL_SECTORS=$((mb * 2048))
            ;;
        *)
            printf 'ERROR: --image-size must end with T, G, or M (e.g. 64G, 4T)\n' >&2
            exit 1
            ;;
    esac
    TARGET_LABEL="${IMAGE_PATH} (${IMAGE_SIZE} raw image)"
    wdmch_probe_disk_type "" "$DISK_TYPE_HINT"
fi

printf '[3/8] Computing GPT layout and Over-Provisioning for %s...\n' "$TARGET_LABEL"
wdmch_layout_compute "$TOTAL_SECTORS" "$DETECTED_DISK_TYPE" "$DETECTED_DISK_SOURCE"
wdmch_layout_print_summary

if [ "$DISK_TYPE" = "auto" ]; then
    if [ -n "$TARGET_DEV" ] && [ -z "$DISK_TYPE_HINT" ] && command -v lsblk >/dev/null 2>&1; then
        target_tran="$(lsblk -dn -o TRAN "$TARGET_DEV" 2>/dev/null | tr -d '[:space:]' || true)"
        if [ "$target_tran" = "usb" ]; then
            printf '  NOTE              : USB-SATA bridge detected — verify Disk type (%s) above; if misreported, pass --disk-type ssd|hdd.\n' \
                "$LAYOUT_DISK_TYPE"
        fi
    elif [ -n "$IMAGE_PATH" ]; then
        printf '  NOTE              : Raw --image defaults to SSD profile unless --disk-type hdd (or DISK_TYPE="hdd") is set.\n'
    fi
fi

printf '  Mode              : DIRECT PC-TO-DISK FLASH (boot metadata: %s)\n' "$BOOT_META_MODE"
printf '  Distro            : %s\n' "$DISTRO"
printf '  Hostname / TZ     : %s / %s\n' "$HOSTNAME" "$TIMEZONE"
printf '  Network           : %s %s\n' "$NET_MODE" "${STATIC_IP}"
printf '  SSH keys          : %s (allow_password=%s)\n' "${SSH_KEYS_PATH:-none}" "$SSH_ALLOW_PASSWORD"
printf '  Container runtime : %s | Filesharing: %s\n' "$CONTAINER_RUNTIME" "$FILESHARING"
printf '\n'

if [ "$DRY_RUN" -eq 1 ]; then
    printf '[DRY-RUN] Generated sfdisk GPT script:\n'
    printf -- '------------------------------------------------------------\n'
    wdmch_layout_emit_sfdisk
    printf -- '------------------------------------------------------------\n'
    printf '[DRY-RUN] Validation complete. Nothing was written to %s.\n' "$TARGET_LABEL"
    exit 0
fi

if [ "$ASSUME_YES" -ne 1 ]; then
    printf 'WARNING: ALL DATA ON %s WILL BE PERMANENTLY DESTROYED!\n' "$TARGET_LABEL"
    if [ -n "$TARGET_DEV" ] && command -v lsblk >/dev/null 2>&1; then
        lsblk -o NAME,SIZE,MODEL,TRAN,SERIAL "$TARGET_DEV" || true
    fi
    printf 'Type YES to proceed: '
    IFS= read -r reply
    [ "$reply" = "YES" ] || { printf 'Aborted by user.\n'; exit 1; }
fi

VERONA_HOST="$(resolve_host_verona)"

LOOP_DEV=""
TARGET_MNT=""
cleanup() {
    sync || true
    [ -n "$TARGET_MNT" ] && umount "$TARGET_MNT" >/dev/null 2>&1 || true
    [ -n "$TARGET_MNT" ] && rmdir "$TARGET_MNT" >/dev/null 2>&1 || true
    [ -n "$LOOP_DEV" ]   && losetup -d "$LOOP_DEV" >/dev/null 2>&1 || true
}
trap cleanup EXIT

if [ -n "$IMAGE_PATH" ]; then
    printf '[4/8] Creating sparse raw image %s (%s) and attaching loopback device...\n' "$IMAGE_PATH" "$IMAGE_SIZE"
    rm -f "$IMAGE_PATH"
    truncate -s "$IMAGE_SIZE" "$IMAGE_PATH"
    LOOP_DEV="$(losetup --find --show --partscan "$IMAGE_PATH")"
    WORK_DEV="$LOOP_DEV"
else
    WORK_DEV="$TARGET_DEV"
    if [ "$LAYOUT_BLKDISCARD_EFFECTIVE" = "yes" ] && command -v blkdiscard >/dev/null 2>&1; then
        printf '[4/8] Issuing blkdiscard (TRIM) across %s for clean SSD Over-Provisioning...\n' "$WORK_DEV"
        blkdiscard -f "$WORK_DEV" || printf 'WARN: blkdiscard not supported over this USB-SATA bridge; continuing.\n'
    else
        printf '[4/8] Skipping blkdiscard (disk_type=%s, effective=%s, cfg=%s).\n' \
            "$LAYOUT_DISK_TYPE" "$LAYOUT_BLKDISCARD_EFFECTIVE" "$SSD_BLKDISCARD"
    fi
fi

printf '[5/8] Writing GPT partition table to %s...\n' "$WORK_DEV"
wdmch_layout_emit_sfdisk | sfdisk --wipe always --wipe-partitions always "$WORK_DEV"
partprobe "$WORK_DEV" >/dev/null 2>&1 || true
udevadm settle >/dev/null 2>&1 || sleep 2

ROOT_PART_DEV="$(wdmch_part_path "$WORK_DEV" "$LAYOUT_ROOT_PART")"
tries=0
while [ ! -b "$ROOT_PART_DEV" ] && [ "$tries" -lt 15 ]; do
    partprobe "$WORK_DEV" >/dev/null 2>&1 || true
    sleep 1
    tries=$((tries + 1))
done
[ -b "$ROOT_PART_DEV" ] || { printf 'ERROR: %s did not appear\n' "$ROOT_PART_DEV" >&2; exit 1; }

if [ "$BOOT_META_MODE" = "vendor-blobs" ]; then
    printf '[6/8] Writing user-supplied vendor firmware partitions (p1 base table, p7, p9..p18)...\n'
    dd if="${BLOBS_DIR}/fwtable1.bin" of="$(wdmch_part_path "$WORK_DEV" 1)" bs=1M conv=fsync status=none
    for p in 7 9 10 11 12 13 14 15 16 17 18; do
        dd if="${BLOBS_DIR}/${p}.img" of="$(wdmch_part_path "$WORK_DEV" "$p")" bs=1M conv=fsync status=none
    done
else
    printf '[6/8] Initializing 100%% clean-room boot partitions (p1 FW_TABLE, p18 CONFIG FAT32; zero vendor blobs)...\n'
    CLEAN_FW="${TREE_DIR}/payload/clean-boot/fwtable-clean.bin"
    CLEAN_CFG_XZ="${TREE_DIR}/payload/clean-boot/config-part.img.xz"
    if [ ! -s "$CLEAN_FW" ]; then
        clean_base="${WDMCH_BUILD_DIR:-}"
        if [ -z "$clean_base" ]; then
            if [ -w "${REPO_ROOT}/build" ] || { [ ! -e "${REPO_ROOT}/build" ] && [ -w "$REPO_ROOT" ]; }; then
                clean_base="${REPO_ROOT}/build"
            else
                clean_base="${TMPDIR:-/tmp}/wdmch-build"
            fi
        fi
        CLEAN_FW="${clean_base}/clean-boot/fwtable-clean.bin"
        python3 "${SCRIPT_DIR}/gen-clean-fwtable.py" -o "$CLEAN_FW"
    fi
    dd if="$CLEAN_FW" of="$(wdmch_part_path "$WORK_DEV" 1)" bs=1024 conv=fsync status=none
    for p in 7 11 12 13 14 15 17; do
        dd if=/dev/zero of="$(wdmch_part_path "$WORK_DEV" "$p")" bs=4096 count=1 conv=fsync status=none
    done
    if [ -s "$CLEAN_CFG_XZ" ]; then
        xz -dc "$CLEAN_CFG_XZ" | dd of="$(wdmch_part_path "$WORK_DEV" 18)" bs=1M conv=fsync status=none
    else
        # Format p18 live and write 16-byte bootConfig
        CFG_PART_DEV="$(wdmch_part_path "$WORK_DEV" 18)"
        mkfs.vfat -F 32 -n CONFIG "$CFG_PART_DEV" >/dev/null
        cfg_mnt="$(mktemp -d)"
        mount "$CFG_PART_DEV" "$cfg_mnt"
        printf '0:F:0:;\000\000\000\000\000\000\000\000\000' > "${cfg_mnt}/bootConfig"
        sync
        umount "$cfg_mnt"
        rmdir "$cfg_mnt"
    fi
fi

printf '[7/8] Formatting filesystems and deploying %s rootfs + kernel 6.18 modules...\n' "$DISTRO"
mkfs.ext4 -F -L WDMCH_ROOT "$ROOT_PART_DEV" >/dev/null

if [ "$LAYOUT_SWAP_PART" -gt 0 ]; then
    mkswap -L WDMCH_SWAP "$(wdmch_part_path "$WORK_DEV" "$LAYOUT_SWAP_PART")" >/dev/null
fi
if [ "$LAYOUT_DATA_PART" -gt 0 ]; then
    DATA_PART_DEV="$(wdmch_part_path "$WORK_DEV" "$LAYOUT_DATA_PART")"
    case "$DATA_FS" in
        ext4)  mkfs.ext4 -F -m 0 -L WDMCH_DATA "$DATA_PART_DEV" >/dev/null ;;
        btrfs) mkfs.btrfs -f -L WDMCH_DATA "$DATA_PART_DEV" >/dev/null ;;
    esac
fi

TARGET_MNT="$(mktemp -d)"
mount -t ext4 "$ROOT_PART_DEV" "$TARGET_MNT"

tar --numeric-owner -xJf "${TREE_DIR}/payload/rootfs/${DISTRO}-arm64.tar.xz" -C "$TARGET_MNT"
mkdir -p "${TARGET_MNT}/lib/modules"
tar --numeric-owner -xJf "${TREE_DIR}/payload/modules.tar.xz" -C "${TARGET_MNT}/lib/modules"

{
    printf '# Generated by WDMCH Direct Disk Flasher\n'
    printf 'LABEL=WDMCH_ROOT  /  ext4  defaults,noatime,commit=60  0  1\n'
    printf 'tmpfs  /tmp  tmpfs  defaults,nosuid,nodev,size=256M  0  0\n'
    if [ "$LAYOUT_SWAP_PART" -gt 0 ]; then
        printf 'LABEL=WDMCH_SWAP  none  swap  sw,pri=10  0  0\n'
    fi
    if [ "$LAYOUT_DATA_PART" -gt 0 ]; then
        mkdir -p "${TARGET_MNT}${DATA_MOUNTPOINT}"
        printf 'LABEL=WDMCH_DATA  %s  %s  defaults,noatime  0  2\n' "$DATA_MOUNTPOINT" "$DATA_FS"
    fi
} > "${TARGET_MNT}/etc/fstab"

printf '%s\n' "$HOSTNAME" > "${TARGET_MNT}/etc/hostname"
cat > "${TARGET_MNT}/etc/hosts" <<EOF
127.0.0.1   localhost
127.0.1.1   ${HOSTNAME}
::1         localhost ip6-localhost ip6-loopback
EOF

if [ -f "${TARGET_MNT}/usr/share/zoneinfo/${TIMEZONE}" ]; then
    ln -sf "/usr/share/zoneinfo/${TIMEZONE}" "${TARGET_MNT}/etc/localtime"
    printf '%s\n' "$TIMEZONE" > "${TARGET_MNT}/etc/timezone"
fi

mkdir -p "${TARGET_MNT}/root/.ssh" "${TARGET_MNT}/etc/ssh/sshd_config.d"
chmod 700 "${TARGET_MNT}/root/.ssh"
if [ -n "$SSH_KEYS_PATH" ] && [ -s "$SSH_KEYS_PATH" ]; then
    tr -d '\r' < "$SSH_KEYS_PATH" > "${TARGET_MNT}/root/.ssh/authorized_keys"
    chmod 600 "${TARGET_MNT}/root/.ssh/authorized_keys"
fi

if [ "$SSH_ALLOW_PASSWORD" = "yes" ]; then
    cat > "${TARGET_MNT}/etc/ssh/sshd_config.d/99-wdmch.conf" <<'EOF'
PermitRootLogin yes
PasswordAuthentication yes
PubkeyAuthentication yes
EOF
    if [ -n "$INITIAL_ROOT_PASSWORD" ]; then
        set_root_password_offline "$TARGET_MNT" "$INITIAL_ROOT_PASSWORD"
    fi
else
    cat > "${TARGET_MNT}/etc/ssh/sshd_config.d/99-wdmch.conf" <<'EOF'
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
EOF
fi

if [ "$DISTRO" = "debian13" ]; then
    mkdir -p "${TARGET_MNT}/etc/systemd/network" "${TARGET_MNT}/etc/modules-load.d"
    if [ "$NET_MODE" = "dhcp" ]; then
        printf '[Match]\nName=eth0\n\n[Network]\nDHCP=yes\n' > "${TARGET_MNT}/etc/systemd/network/10-eth0.network"
    else
        {
            printf '[Match]\nName=eth0\n\n[Network]\nAddress=%s\nGateway=%s\n' "$STATIC_IP" "$STATIC_GW"
            for dns in $STATIC_DNS; do printf 'DNS=%s\n' "$dns"; done
        } > "${TARGET_MNT}/etc/systemd/network/10-eth0.network"
        # Fallback for older rootfs tarballs without systemd-resolved symlink
        if [ ! -L "${TARGET_MNT}/etc/resolv.conf" ]; then
            : > "${TARGET_MNT}/etc/resolv.conf"
            for dns in $STATIC_DNS; do printf 'nameserver %s\n' "$dns" >> "${TARGET_MNT}/etc/resolv.conf"; done
        fi
    fi
    printf 'pinctrl-single\ni2c-rtk\ng2227-i2c\ng2227-regulator\n' \
        > "${TARGET_MNT}/etc/modules-load.d/wdmch-pmic.conf"
elif [ "$DISTRO" = "alpine324" ]; then
    mkdir -p "${TARGET_MNT}/etc/network"
    if [ "$NET_MODE" = "dhcp" ]; then
        printf 'auto lo\niface lo inet loopback\n\nauto eth0\niface eth0 inet dhcp\n    hostname %s\n' "$HOSTNAME" \
            > "${TARGET_MNT}/etc/network/interfaces"
    else
        ip_addr="${STATIC_IP%%/*}"
        cidr="${STATIC_IP#*/}"
        printf 'auto lo\niface lo inet loopback\n\nauto eth0\niface eth0 inet static\n    address %s/%s\n    gateway %s\n' \
            "$ip_addr" "$cidr" "$STATIC_GW" > "${TARGET_MNT}/etc/network/interfaces"
        : > "${TARGET_MNT}/etc/resolv.conf"
        for dns in $STATIC_DNS; do printf 'nameserver %s\n' "$dns" >> "${TARGET_MNT}/etc/resolv.conf"; done
    fi
    printf 'pinctrl-single\ni2c-rtk\ng2227-i2c\ng2227-regulator\n' >> "${TARGET_MNT}/etc/modules"
fi

install -m 0755 "${TREE_DIR}/payload/verona-tool" "${TARGET_MNT}/usr/local/sbin/verona-tool"
if [ -s "${TREE_DIR}/payload/wdmch-update" ]; then
    install -m 0755 "${TREE_DIR}/payload/wdmch-update" "${TARGET_MNT}/usr/local/sbin/wdmch-update"
elif [ -s "${REPO_ROOT}/installer/wdmch-update.sh" ]; then
    install -m 0755 "${REPO_ROOT}/installer/wdmch-update.sh" "${TARGET_MNT}/usr/local/sbin/wdmch-update"
fi

# Record installed kernel/kit metadata for wdmch-update --check / --prune-modules
rel_kver="$(ls -1 "${TARGET_MNT}/lib/modules" 2>/dev/null | head -n 1 || printf '6.18.59')"
rel_ktag="v${rel_kver}"
rel_kittag="$rel_ktag"
rel_vtag="v1.0"
if [ -r "${TREE_DIR}/manifest.json" ]; then
    mj_ktag="$(awk '/"kernel_tag"/ { gsub(/^[^:]*:[ \t]*"|"[ \t]*,?[ \t]*$/, ""); print; exit }' "${TREE_DIR}/manifest.json" || true)"
    mj_rtag="$(awk '/"release_tag"/ { gsub(/^[^:]*:[ \t]*"|"[ \t]*,?[ \t]*$/, ""); print; exit }' "${TREE_DIR}/manifest.json" || true)"
    mj_vtag="$(awk '/"verona_tag"/ { gsub(/^[^:]*:[ \t]*"|"[ \t]*,?[ \t]*$/, ""); print; exit }' "${TREE_DIR}/manifest.json" || true)"
    [ -n "$mj_ktag" ] && rel_ktag="$mj_ktag"
    [ -n "$mj_vtag" ] && rel_vtag="$mj_vtag"
    if [ -n "$mj_rtag" ]; then
        rel_kittag="$mj_rtag"
    else
        rel_kittag="$rel_ktag"
    fi
fi
cat > "${TARGET_MNT}/etc/wdmch-release" <<EOF
WDMCH_KERNEL_RELEASE="${rel_kver}"
WDMCH_KERNEL_TAG="${rel_ktag}"
WDMCH_KIT_TAG="${rel_kittag}"
WDMCH_VERONA_TAG="${rel_vtag}"
WDMCH_DISTRO="${DISTRO}"
WDMCH_BOOT_META_MODE="${BOOT_META_MODE}"
WDMCH_UPDATED_AT="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
EOF

mkdir -p "${TARGET_MNT}/opt/wdmch-provisioning"
cp -a "${TREE_DIR}/payload/provisioning/." "${TARGET_MNT}/opt/wdmch-provisioning/"
find "${TARGET_MNT}/opt/wdmch-provisioning" -type f -name '*.sh' -exec chmod 0755 {} +
wdmch_config_write_firstboot "${TARGET_MNT}/etc/wdmch-firstboot.conf"

if [ "$DISTRO" = "debian13" ]; then
    cat > "${TARGET_MNT}/etc/systemd/system/wdmch-firstboot.service" <<'EOF'
[Unit]
Description=WDMCH First-Boot Modular Provisioning
After=network-online.target
Wants=network-online.target
ConditionPathExists=!/etc/wdmch-provisioned

[Service]
Type=oneshot
ExecStart=/opt/wdmch-provisioning/firstboot-runner.sh
StandardOutput=journal+console
StandardError=journal+console
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    mkdir -p "${TARGET_MNT}/etc/systemd/system/multi-user.target.wants"
    ln -sf /etc/systemd/system/wdmch-firstboot.service \
        "${TARGET_MNT}/etc/systemd/system/multi-user.target.wants/wdmch-firstboot.service"
elif [ "$DISTRO" = "alpine324" ]; then
    mkdir -p "${TARGET_MNT}/etc/local.d"
    cat > "${TARGET_MNT}/etc/local.d/99-wdmch-firstboot.start" <<'EOF'
#!/bin/sh
if [ ! -f /etc/wdmch-provisioned ]; then
    /opt/wdmch-provisioning/firstboot-runner.sh
fi
EOF
    chmod 0755 "${TARGET_MNT}/etc/local.d/99-wdmch-firstboot.start"
fi

sync
umount "$TARGET_MNT"
rmdir "$TARGET_MNT"
TARGET_MNT=""

printf '[8/8] Flashing kernel 6.18, sataboot initrd, and DTB to SATA boot slots via verona-tool...\n'
if [ "$BOOT_META_MODE" = "clean-room" ]; then
    "$VERONA_HOST" \
        --platform monarch \
        --device "$WORK_DEV" \
        --write --kernel="${TREE_DIR}/sata.uImage" \
        --write --rootfs="${TREE_DIR}/payload/sataboot-rootfs.bin" \
        --write --dtb="${TREE_DIR}/rescue.sata.dtb" \
        --write "0:${TREE_DIR}/sata.uImage" \
        --write "1:${TREE_DIR}/rescue.sata.dtb" \
        --write "2:${TREE_DIR}/rescue.root.sata.cpio.gz_pad.img"
else
    "$VERONA_HOST" \
        --platform monarch \
        --device "$WORK_DEV" \
        --write --kernel="${TREE_DIR}/sata.uImage" \
        --write --rootfs="${TREE_DIR}/payload/sataboot-rootfs.bin" \
        --write --dtb="${TREE_DIR}/rescue.sata.dtb"
fi

"$VERONA_HOST" --platform monarch --device "$WORK_DEV" --list
sync

printf '\n============================================================\n'
printf '  DIRECT SATA DISK PROVISIONING COMPLETED!\n'
printf '============================================================\n'
if [ -n "$TARGET_DEV" ]; then
    printf '  Safely disconnect %s, install it into your WDMCH,\n' "$TARGET_DEV"
    printf '  and power on — it will boot directly from SATA (no USB stick needed).\n'
else
    printf '  Raw disk image ready: %s\n' "$IMAGE_PATH"
fi
printf '============================================================\n'
