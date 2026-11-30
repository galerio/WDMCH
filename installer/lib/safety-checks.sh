#!/bin/sh
# Safety guards for WDMCH installer — fail closed before touching any disk.
# POSIX /bin/sh compatible.

# Return partition device path given disk path and partition number.
# Handles /dev/sda -> /dev/sda19 AND /dev/loop0 -> /dev/loop0p19.
wdmch_part_path() {
    disk="$1"
    part_num="$2"
    case "$disk" in
        *[0-9]) printf '%sp%s' "$disk" "$part_num" ;;
        *)      printf '%s%s' "$disk" "$part_num" ;;
    esac
}

# Detect the single internal SATA disk (never USB).
wdmch_detect_sata_disk() {
    if ! command -v lsblk >/dev/null 2>&1; then
        printf 'ERROR: lsblk not available for automatic SATA detection\n' >&2
        return 1
    fi

    sata_list="$(lsblk -dn -o NAME,TRAN 2>/dev/null | awk '$2 == "sata" { print "/dev/" $1 }')"
    count="$(printf '%s\n' "$sata_list" | awk 'NF { c++ } END { print c+0 }')"

    if [ "$count" -eq 0 ]; then
        printf 'ERROR: No internal SATA disk detected\n' >&2
        return 1
    fi
    if [ "$count" -gt 1 ]; then
        printf 'ERROR: Multiple SATA disks detected (%s). Specify --device explicitly.\n' "$sata_list" >&2
        return 1
    fi

    printf '%s\n' "$sata_list"
}

# Verify that the target disk is safe to partition (NOT a USB stick, NOT rootfs).
# Set ALLOW_FILE_TARGET=1 only for automated tests against sparse image files.
wdmch_guard_target_device() {
    target="$1"
    usb_mount="${2:-/mnt}"

    if [ -z "$target" ]; then
        printf 'ERROR: Empty target device\n' >&2
        return 1
    fi

    if [ "${ALLOW_FILE_TARGET:-0}" = "1" ] && [ -f "$target" ]; then
        return 0
    fi

    if [ ! -b "$target" ]; then
        printf 'ERROR: Target "%s" is not a block device\n' "$target" >&2
        return 1
    fi

    base_name="$(basename "$target")"

    # Refuse partitions (must target whole disk)
    if [ -f "/sys/class/block/${base_name}/partition" ]; then
        printf 'ERROR: Target "%s" is a partition, not a whole disk\n' "$target" >&2
        return 1
    fi

    # Refuse removable devices (e.g. USB rescue stick!)
    if [ -f "/sys/block/${base_name}/removable" ]; then
        rem="$(cat "/sys/block/${base_name}/removable" 2>/dev/null || echo 1)"
        if [ "$rem" != "0" ]; then
            printf 'ERROR: Refusing to write removable device "%s" (likely the USB rescue stick!)\n' "$target" >&2
            return 1
        fi
    fi

    # Refuse USB transport explicitly via lsblk if available
    if command -v lsblk >/dev/null 2>&1; then
        tran="$(lsblk -dn -o TRAN "$target" 2>/dev/null | tr -d '[:space:]')"
        if [ "$tran" = "usb" ]; then
            printf 'ERROR: Refusing to write USB device "%s"\n' "$target" >&2
            return 1
        fi
    fi

    # Refuse native 4Kn drives (Monarch U-Boot FW_TABLE requires 512-byte logical sectors;
    # standard 512n and Advanced Format 512e HDDs/SSDs all report 512 here).
    log_ss=""
    if [ -r "/sys/block/${base_name}/queue/logical_block_size" ]; then
        log_ss="$(tr -d '[:space:]' < "/sys/block/${base_name}/queue/logical_block_size" 2>/dev/null || true)"
    elif command -v blockdev >/dev/null 2>&1; then
        log_ss="$(blockdev --getss "$target" 2>/dev/null | tr -d '[:space:]' || true)"
    fi
    if [ -n "$log_ss" ] && [ "$log_ss" != "512" ]; then
        printf 'ERROR: Target "%s" reports logical sector size %s bytes (native 4Kn is unsupported by Monarch U-Boot; use a 512n or 512e SATA SSD/HDD).\n' \
            "$target" "$log_ss" >&2
        return 1
    fi

    # Refuse if any partition on target is currently mounted at usb_mount or /
    if [ -r /proc/mounts ]; then
        if awk -v d="$target" -v m="$usb_mount" '
            index($1, d) == 1 && ($2 == "/" || $2 == m) { found=1 }
            END { exit(found ? 0 : 1) }
        ' /proc/mounts; then
            printf 'ERROR: Refusing to write "%s": a partition is mounted on / or %s\n' "$target" "$usb_mount" >&2
            return 1
        fi
    fi

    return 0
}

# Verify all required installation files exist on the USB payload directory.
# Supports two boot-metadata modes:
#   - clean-room (DEFAULT, 100% blob-free): payload/clean-boot/fwtable-clean.bin
#     + payload/clean-boot/config-part.img.xz (zero proprietary WD binaries!)
#   - vendor-blobs (optional fallback): payload/vendor-blobs/{fwtable1.bin,7,9..18.img}
wdmch_guard_payload() {
    usb_root="$1"
    distro="$2"
    boot_mode="${3:-clean-room}"

    missing=0
    for f in \
        "${usb_root}/sata.uImage" \
        "${usb_root}/rescue.sata.dtb" \
        "${usb_root}/rescue.root.sata.cpio.gz_pad.img" \
        "${usb_root}/payload/sataboot-rootfs.bin" \
        "${usb_root}/payload/modules.tar.xz" \
        "${usb_root}/payload/verona-tool" \
        "${usb_root}/payload/rootfs/${distro}-arm64.tar.xz"
    do
        if [ ! -s "$f" ]; then
            printf 'ERROR: Missing or empty payload file: %s\n' "$f" >&2
            missing=$((missing + 1))
        fi
    done

    if [ "$boot_mode" = "vendor-blobs" ]; then
        for f in \
            "${usb_root}/payload/vendor-blobs/fwtable1.bin" \
            "${usb_root}/payload/vendor-blobs/7.img" \
            "${usb_root}/payload/vendor-blobs/9.img" \
            "${usb_root}/payload/vendor-blobs/10.img" \
            "${usb_root}/payload/vendor-blobs/11.img" \
            "${usb_root}/payload/vendor-blobs/12.img" \
            "${usb_root}/payload/vendor-blobs/13.img" \
            "${usb_root}/payload/vendor-blobs/14.img" \
            "${usb_root}/payload/vendor-blobs/15.img" \
            "${usb_root}/payload/vendor-blobs/16.img" \
            "${usb_root}/payload/vendor-blobs/17.img" \
            "${usb_root}/payload/vendor-blobs/18.img"
        do
            if [ ! -s "$f" ]; then
                printf 'ERROR: Missing or empty vendor blob: %s\n' "$f" >&2
                missing=$((missing + 1))
            fi
        done
    else
        for f in \
            "${usb_root}/payload/clean-boot/fwtable-clean.bin" \
            "${usb_root}/payload/clean-boot/config-part.img.xz"
        do
            if [ ! -s "$f" ]; then
                printf 'ERROR: Missing or empty clean-room boot metadata: %s\n' "$f" >&2
                missing=$((missing + 1))
            fi
        done
    fi

    if [ "$missing" -gt 0 ]; then
        printf 'ERROR: %d required payload file(s) missing.\n' "$missing" >&2
        return 1
    fi

    # Verify SSH access won't lock the user out!
    if [ "${SSH_ALLOW_PASSWORD:-no}" = "no" ]; then
        key_path="${usb_root}/${SSH_KEYS_FILE:-authorized_keys}"
        if [ ! -s "$key_path" ]; then
            printf 'ERROR: SSH_ALLOW_PASSWORD="no" but "%s" is missing or empty!\n' "$key_path" >&2
            printf '       Add your SSH public key to "%s" on the USB stick to avoid lockout.\n' "$key_path" >&2
            return 1
        fi
    fi

    return 0
}
