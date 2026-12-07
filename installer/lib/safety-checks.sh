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
# Works both with pure /sys/block (minimal BusyBox rescue without lsblk) and via lsblk.
wdmch_detect_sata_disk() {
    sata_list=""
    sys_block_root="${WDMCH_SYS_BLOCK_ROOT:-/sys/block}"

    if [ -d "$sys_block_root" ]; then
        for _blk in "${sys_block_root}"/sd*; do
            [ -e "$_blk" ] || continue
            _bname="$(basename "$_blk")"
            _rem="1"
            if [ -r "${_blk}/removable" ]; then
                _rem="$(tr -d '[:space:]' < "${_blk}/removable" 2>/dev/null || echo 1)"
            fi
            [ "$_rem" = "0" ] || continue
            _real=""
            if command -v readlink >/dev/null 2>&1; then
                _real="$(readlink -f "$_blk" 2>/dev/null || true)"
                if [ -e "${_blk}/device" ]; then
                    _dev_real="$(readlink -f "${_blk}/device" 2>/dev/null || true)"
                    [ -n "$_dev_real" ] && _real="${_real} ${_dev_real}"
                fi
            fi
            case "$_real" in
                *usb*) continue ;;
                *sata*|*/ata*|*ahci*)
                    if [ -z "$sata_list" ]; then
                        sata_list="/dev/${_bname}"
                    else
                        sata_list="${sata_list}
/dev/${_bname}"
                    fi
                    ;;
            esac
        done
    fi

    if [ -z "$sata_list" ] && command -v lsblk >/dev/null 2>&1; then
        sata_list="$(lsblk -dn -o NAME,TRAN 2>/dev/null | awk '$2 == "sata" { print "/dev/" $1 }')"
    fi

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

# Refuse if any partition on target is currently mounted at usb_mount or /
# (exact disk/partition match avoids prefix collisions like /dev/loop1 vs /dev/loop10).
wdmch_guard_not_mounted() {
    _gnm_target="$1"
    _gnm_usb_mount="${2:-/mnt}"
    _gnm_mounts_file="${WDMCH_PROC_MOUNTS:-/proc/mounts}"
    if [ -r "$_gnm_mounts_file" ]; then
        if awk -v d="$_gnm_target" -v m="$_gnm_usb_mount" '
            BEGIN { pre = (d ~ /[0-9]$/ ? "^" d "p[0-9]+$" : "^" d "[0-9]+$") }
            ($1 == d || $1 ~ pre) && ($2 == "/" || $2 == m) { found=1 }
            END { exit(found ? 0 : 1) }
        ' "$_gnm_mounts_file"; then
            printf 'ERROR: Refusing to write "%s": a partition is mounted on / or %s\n' "$_gnm_target" "$_gnm_usb_mount" >&2
            return 1
        fi
    fi
    return 0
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

    # Refuse USB transport explicitly via sysfs and lsblk (covers removable=0 USB enclosures)
    if command -v readlink >/dev/null 2>&1 && [ -e "/sys/block/${base_name}" ]; then
        _blk_real="$(readlink -f "/sys/block/${base_name}" 2>/dev/null || true)"
        case "$_blk_real" in
            *usb*)
                printf 'ERROR: Refusing to write USB device "%s" (sysfs path: %s)\n' "$target" "$_blk_real" >&2
                return 1
                ;;
        esac
    fi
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
    wdmch_guard_not_mounted "$target" "$usb_mount" || return 1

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
    key_path="${usb_root}/${SSH_KEYS_FILE:-authorized_keys}"
    if [ "${SSH_ALLOW_PASSWORD:-no}" = "no" ]; then
        if [ ! -s "$key_path" ]; then
            printf 'ERROR: SSH_ALLOW_PASSWORD="no" but "%s" is missing or empty!\n' "$key_path" >&2
            printf '       Add your SSH public key to "%s" on the USB stick to avoid lockout.\n' "$key_path" >&2
            return 1
        fi
    elif [ -z "${INITIAL_ROOT_PASSWORD:-}" ] && [ ! -s "$key_path" ]; then
        printf 'ERROR: SSH_ALLOW_PASSWORD="yes" with empty INITIAL_ROOT_PASSWORD and no "%s" would lock out root!\n' "$key_path" >&2
        printf '       Set INITIAL_ROOT_PASSWORD in wdmch-install.conf or add your SSH public key.\n' >&2
        return 1
    fi

    return 0
}
