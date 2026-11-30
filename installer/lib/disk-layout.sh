#!/bin/sh
# GPT Partition Layout & Adaptive Storage Over-Provisioning Calculator for WDMCH (Monarch).
# POSIX /bin/sh compatible (512-byte sectors, 64-bit integer arithmetic).
# shellcheck disable=SC2034  # Library exports LAYOUT_* and DETECTED_* variables for callers.
#
# Preserves the exact vendor firmware partition offsets for p1..p18 (ending at
# LBA 499712 = 244 MiB, which is cleanly 1 MiB / 2048-sector aligned), then
# allocates 1 MiB-aligned user partitions (WDMCH_ROOT, optional WDMCH_SWAP,
# optional WDMCH_DATA — optimal for both SSD erase-blocks and 4K/512e NAS HDDs):
#   - SSD profile: defaults to 15% unpartitioned Over-Provisioning tail + blkdiscard + fstrim
#   - HDD profile: defaults to  0% OP (100% capacity for NAS data) + skip blkdiscard/fstrim

SECTORS_PER_MIB=2048
SECTORS_PER_GIB=2097152
GPT_TAIL_SECTORS=34
USER_START_SECTOR=499712   # Exact end of p18 (CONFIG): 434176 + 65536 = 499712 (244 MiB)
DEFAULT_SSD_OP_PCT=15

GUID_MSFT_BASIC="EBD0A0A2-B9E5-4433-87C0-68B6B72699C7"
GUID_LINUX_FS="0FC63DAF-8483-4772-8E79-3D69D8477DE4"
GUID_LINUX_SWAP="0657FD6D-A4AB-43C4-84E5-0933C84B4F4F"

# Probe physical disk technology (SSD vs mechanical HDD) without spawning subshells.
# Args: <device_path> [host_hint: ssd|hdd]
# Sets: DETECTED_DISK_TYPE (ssd|hdd|unknown), DETECTED_DISK_SOURCE
wdmch_probe_disk_type() {
    dev="${1:-}"
    hint="${2:-}"

    DETECTED_DISK_TYPE="unknown"
    DETECTED_DISK_SOURCE="virtual/unavailable"

    # Prefer an explicit host media hint (e.g. from Windows Get-PhysicalDisk
    # before WSL2 Hyper-V SCSI virtualization masks the rotational bit).
    case "$hint" in
        ssd|hdd)
            DETECTED_DISK_TYPE="$hint"
            DETECTED_DISK_SOURCE="host media hint"
            return 0
            ;;
    esac

    if [ -n "$dev" ] && [ -b "$dev" ]; then
        real_dev="$dev"
        if command -v readlink >/dev/null 2>&1; then
            real_dev="$(readlink -f "$dev" 2>/dev/null || printf '%s' "$dev")"
        fi
        base="$(basename "$real_dev")"
        # Loopback devices represent virtual images, not physical drives
        case "$base" in
            loop*) ;;
            *)
                if [ -r "/sys/block/${base}/queue/rotational" ]; then
                    rota="$(tr -d '[:space:]' < "/sys/block/${base}/queue/rotational" 2>/dev/null || true)"
                    case "$rota" in
                        0)
                            DETECTED_DISK_TYPE="ssd"
                            DETECTED_DISK_SOURCE="rotational=0"
                            return 0
                            ;;
                        1)
                            DETECTED_DISK_TYPE="hdd"
                            DETECTED_DISK_SOURCE="rotational=1"
                            return 0
                            ;;
                    esac
                fi
                if command -v lsblk >/dev/null 2>&1; then
                    rota="$(lsblk -dn -o ROTA "$real_dev" 2>/dev/null | tr -d '[:space:]' || true)"
                    case "$rota" in
                        0)
                            DETECTED_DISK_TYPE="ssd"
                            DETECTED_DISK_SOURCE="lsblk ROTA=0"
                            return 0
                            ;;
                        1)
                            DETECTED_DISK_TYPE="hdd"
                            DETECTED_DISK_SOURCE="lsblk ROTA=1"
                            return 0
                            ;;
                    esac
                fi
                ;;
        esac
    fi

    return 0
}

# Resolve effective storage profile (SSD vs HDD, OP %, blkdiscard, fstrim).
# Args: [detected_type: ssd|hdd|unknown] [detected_source]
wdmch_resolve_storage_policy() {
    det_type="${1:-unknown}"
    det_src="${2:-}"

    cfg_disk_type="${DISK_TYPE:-auto}"
    cfg_op_pct="${OVERPROVISION_PCT:-auto}"
    cfg_op_gb="${OVERPROVISION_GB:-0}"
    cfg_blkdiscard="${SSD_BLKDISCARD:-auto}"
    cfg_fstrim="${ENABLE_FSTRIM_TIMER:-auto}"

    case "$cfg_disk_type" in
        ssd)
            LAYOUT_DISK_TYPE="ssd"
            LAYOUT_DISK_TYPE_SOURCE="forced (DISK_TYPE=ssd)"
            ;;
        hdd)
            LAYOUT_DISK_TYPE="hdd"
            LAYOUT_DISK_TYPE_SOURCE="forced (DISK_TYPE=hdd)"
            ;;
        *)
            case "$det_type" in
                ssd|hdd)
                    LAYOUT_DISK_TYPE="$det_type"
                    if [ -n "$det_src" ]; then
                        LAYOUT_DISK_TYPE_SOURCE="auto-detected: ${det_src}"
                    else
                        LAYOUT_DISK_TYPE_SOURCE="auto-detected"
                    fi
                    ;;
                *)
                    LAYOUT_DISK_TYPE="ssd"
                    LAYOUT_DISK_TYPE_SOURCE="auto fallback: virtual/unknown -> ssd"
                    ;;
            esac
            ;;
    esac

    if [ "$cfg_op_gb" -gt 0 ]; then
        LAYOUT_OP_MODE="explicit-gb"
        LAYOUT_OP_EFFECTIVE_PCT=0
    elif [ "$cfg_op_pct" = "auto" ]; then
        if [ "$LAYOUT_DISK_TYPE" = "hdd" ]; then
            LAYOUT_OP_MODE="auto-hdd"
            LAYOUT_OP_EFFECTIVE_PCT=0
        else
            LAYOUT_OP_MODE="auto-ssd"
            LAYOUT_OP_EFFECTIVE_PCT="$DEFAULT_SSD_OP_PCT"
        fi
    else
        LAYOUT_OP_MODE="explicit-pct"
        LAYOUT_OP_EFFECTIVE_PCT="$cfg_op_pct"
    fi

    case "$cfg_blkdiscard" in
        yes|no) LAYOUT_BLKDISCARD_EFFECTIVE="$cfg_blkdiscard" ;;
        *)
            if [ "$LAYOUT_DISK_TYPE" = "ssd" ]; then
                LAYOUT_BLKDISCARD_EFFECTIVE="yes"
            else
                LAYOUT_BLKDISCARD_EFFECTIVE="no"
            fi
            ;;
    esac

    case "$cfg_fstrim" in
        yes|no) LAYOUT_FSTRIM_EFFECTIVE="$cfg_fstrim" ;;
        *)
            if [ "$LAYOUT_DISK_TYPE" = "ssd" ]; then
                LAYOUT_FSTRIM_EFFECTIVE="yes"
            else
                LAYOUT_FSTRIM_EFFECTIVE="no"
            fi
            ;;
    esac

    LAYOUT_OP_WARNING=""
    LAYOUT_OP_NOTE=""
    if [ "$LAYOUT_DISK_TYPE" = "ssd" ] && [ "$LAYOUT_OP_MODE" = "explicit-pct" ] && [ "$LAYOUT_OP_EFFECTIVE_PCT" -eq 0 ]; then
        LAYOUT_OP_NOTE="SSD selected with explicit OVERPROVISION_PCT=0; consider OVERPROVISION_PCT=\"auto\" (15%) or 10..20 for used SSD longevity."
    fi
}

# Compute exact layout given total 512-byte sectors of the target disk.
# Args: <total_sectors> [detected_disk_type: ssd|hdd|unknown] [detected_source]
# Reads globals: DISK_TYPE, ROOT_SIZE_GB, SWAP_SIZE_GB, DATA_SIZE_GB, DATA_FS,
#                OVERPROVISION_PCT, OVERPROVISION_GB, SSD_BLKDISCARD,
#                ENABLE_FSTRIM_TIMER, HDD_SPINDOWN_MINUTES
# Sets globals:
#   LAYOUT_DISK_TYPE, LAYOUT_DISK_TYPE_SOURCE, LAYOUT_OP_MODE,
#   LAYOUT_OP_EFFECTIVE_PCT, LAYOUT_BLKDISCARD_EFFECTIVE, LAYOUT_FSTRIM_EFFECTIVE,
#   LAYOUT_OP_WARNING, LAYOUT_OP_NOTE,
#   LAYOUT_TOTAL_SECTORS, LAYOUT_USABLE_END, LAYOUT_ALLOCATED_END,
#   LAYOUT_OP_REQUESTED_SECTORS, LAYOUT_OP_ACTUAL_SECTORS,
#   LAYOUT_OP_ACTUAL_PCT_X10,
#   LAYOUT_ROOT_PART, LAYOUT_ROOT_START, LAYOUT_ROOT_SIZE,
#   LAYOUT_SWAP_PART, LAYOUT_SWAP_START, LAYOUT_SWAP_SIZE,
#   LAYOUT_DATA_PART, LAYOUT_DATA_START, LAYOUT_DATA_SIZE,
#   LAYOUT_LAST_PART
wdmch_layout_compute() {
    total_sectors="$1"
    det_type="${2:-unknown}"
    det_src="${3:-}"

    case "$total_sectors" in
        ""|*[!0-9]*)
            printf 'ERROR: Invalid total_sectors="%s"\n' "$total_sectors" >&2
            return 1
            ;;
    esac

    # Require at least 8 GiB total disk (16777216 sectors)
    if [ "$total_sectors" -lt 16777216 ]; then
        printf 'ERROR: Disk too small (%s sectors; minimum 8 GiB required)\n' "$total_sectors" >&2
        return 1
    fi

    wdmch_resolve_storage_policy "$det_type" "$det_src"

    usable_last_lba=$((total_sectors - GPT_TAIL_SECTORS))
    # Exclusive upper bound aligned down to 1 MiB
    max_aligned_end=$(((usable_last_lba + 1) / SECTORS_PER_MIB * SECTORS_PER_MIB))

    if [ "${OVERPROVISION_GB:-0}" -gt 0 ]; then
        op_req_sectors=$((OVERPROVISION_GB * SECTORS_PER_GIB))
    else
        op_req_sectors=$(((total_sectors * LAYOUT_OP_EFFECTIVE_PCT) / 100))
    fi

    if [ "$LAYOUT_DISK_TYPE" = "hdd" ] && [ "$op_req_sectors" -gt 0 ]; then
        op_req_gib=$((op_req_sectors / SECTORS_PER_GIB))
        if [ "$LAYOUT_OP_MODE" = "explicit-gb" ]; then
            LAYOUT_OP_WARNING="Mechanical HDD target, but explicit OVERPROVISION_GB=${OVERPROVISION_GB} leaves ~${op_req_gib} GiB unpartitioned. Mechanical HDDs do not need NAND flash OP; set OVERPROVISION_GB=0 to use full NAS capacity."
        else
            LAYOUT_OP_WARNING="Mechanical HDD target, but explicit OVERPROVISION_PCT=${LAYOUT_OP_EFFECTIVE_PCT} leaves ~${op_req_gib} GiB unpartitioned. Mechanical HDDs do not need NAND flash OP; set OVERPROVISION_PCT=\"auto\" or 0 to use full NAS capacity."
        fi
    fi

    # Align usable_end down to 1 MiB so the reserved OP is at least op_req_sectors
    raw_end=$((usable_last_lba + 1 - op_req_sectors))
    if [ "$raw_end" -le "$USER_START_SECTOR" ]; then
        printf 'ERROR: Over-provisioning reserve (%d MiB) leaves no space for OS partitions\n' \
            "$((op_req_sectors / SECTORS_PER_MIB))" >&2
        return 1
    fi
    usable_end=$(((raw_end / SECTORS_PER_MIB) * SECTORS_PER_MIB))
    if [ "$usable_end" -gt "$max_aligned_end" ]; then
        usable_end="$max_aligned_end"
    fi

    cursor="$USER_START_SECTOR"
    next_part=19

    # --- Root partition (always p19) ---
    root_sectors=$((ROOT_SIZE_GB * SECTORS_PER_GIB))
    if [ $((cursor + root_sectors)) -gt "$usable_end" ]; then
        printf 'ERROR: ROOT_SIZE_GB (%s GiB) exceeds available space after Over-Provisioning (%d MiB available)\n' \
            "$ROOT_SIZE_GB" "$(((usable_end - cursor) / SECTORS_PER_MIB))" >&2
        return 1
    fi
    LAYOUT_ROOT_PART="$next_part"
    LAYOUT_ROOT_START="$cursor"
    LAYOUT_ROOT_SIZE="$root_sectors"
    cursor=$((cursor + root_sectors))
    next_part=$((next_part + 1))

    # --- Optional Swap partition ---
    LAYOUT_SWAP_PART=0
    LAYOUT_SWAP_START=0
    LAYOUT_SWAP_SIZE=0
    if [ "$SWAP_SIZE_GB" -gt 0 ]; then
        swap_sectors=$((SWAP_SIZE_GB * SECTORS_PER_GIB))
        if [ $((cursor + swap_sectors)) -gt "$usable_end" ]; then
            printf 'ERROR: ROOT (%s GiB) + SWAP (%s GiB) exceed available space after Over-Provisioning\n' \
                "$ROOT_SIZE_GB" "$SWAP_SIZE_GB" >&2
            return 1
        fi
        LAYOUT_SWAP_PART="$next_part"
        LAYOUT_SWAP_START="$cursor"
        LAYOUT_SWAP_SIZE="$swap_sectors"
        cursor=$((cursor + swap_sectors))
        next_part=$((next_part + 1))
    fi

    # --- Optional Data partition ---
    LAYOUT_DATA_PART=0
    LAYOUT_DATA_START=0
    LAYOUT_DATA_SIZE=0
    if [ "$DATA_FS" != "none" ]; then
        avail_for_data=$((usable_end - cursor))
        if [ "$DATA_SIZE_GB" = "auto" ]; then
            # Require at least 1 GiB for an auto data partition
            if [ "$avail_for_data" -lt "$SECTORS_PER_GIB" ]; then
                printf 'ERROR: Remaining space for auto DATA partition is < 1 GiB (%d MiB). Reduce ROOT_SIZE_GB, SWAP_SIZE_GB, or OVERPROVISION_PCT, or set DATA_FS="none".\n' \
                    "$((avail_for_data / SECTORS_PER_MIB))" >&2
                return 1
            fi
            data_sectors=$(((avail_for_data / SECTORS_PER_MIB) * SECTORS_PER_MIB))
        else
            data_sectors=$((DATA_SIZE_GB * SECTORS_PER_GIB))
            if [ "$data_sectors" -gt "$avail_for_data" ]; then
                printf 'ERROR: Fixed DATA_SIZE_GB (%s GiB) exceeds available space after Over-Provisioning (%d MiB available)\n' \
                    "$DATA_SIZE_GB" "$((avail_for_data / SECTORS_PER_MIB))" >&2
                return 1
            fi
        fi
        LAYOUT_DATA_PART="$next_part"
        LAYOUT_DATA_START="$cursor"
        LAYOUT_DATA_SIZE="$data_sectors"
        cursor=$((cursor + data_sectors))
        next_part=$((next_part + 1))
    fi

    LAYOUT_TOTAL_SECTORS="$total_sectors"
    LAYOUT_USABLE_END="$usable_end"
    LAYOUT_ALLOCATED_END="$cursor"
    LAYOUT_OP_REQUESTED_SECTORS="$op_req_sectors"
    LAYOUT_OP_ACTUAL_SECTORS=$((usable_last_lba + 1 - cursor))
    LAYOUT_OP_ACTUAL_PCT_X10=$(((LAYOUT_OP_ACTUAL_SECTORS * 1000) / total_sectors))
    LAYOUT_LAST_PART=$((next_part - 1))

    return 0
}

# Emit an sfdisk-compatible GPT script with exact sector boundaries, types,
# names, and the required GUID:63 attribute on p18 (CONFIG).
wdmch_layout_emit_sfdisk() {
    cat <<EOF
label: gpt
unit: sectors
first-lba: 34

1  : start=34,     size=2014,  type=${GUID_MSFT_BASIC}, name="FW_TABLE"
2  : start=2048,   size=65536, type=${GUID_MSFT_BASIC}, name="KERNEL_A"
3  : start=67584,  size=65536, type=${GUID_MSFT_BASIC}, name="ROOTFS_A"
4  : start=133120, size=65536, type=${GUID_MSFT_BASIC}, name="ROOTFS_B"
5  : start=198656, size=2048,  type=${GUID_MSFT_BASIC}, name="FDT_A"
6  : start=200704, size=2048,  type=${GUID_MSFT_BASIC}, name="FDT_B"
7  : start=202752, size=8192,  type=${GUID_MSFT_BASIC}, name="AFW_A"
8  : start=210944, size=65536, type=${GUID_MSFT_BASIC}, name="KERNEL_B"
9  : start=276480, size=65536, type=${GUID_MSFT_BASIC}, name="ROOTFS_GOLD"
10 : start=342016, size=2048,  type=${GUID_MSFT_BASIC}, name="FDT_GOLD"
11 : start=344064, size=8192,  type=${GUID_MSFT_BASIC}, name="AFW_B"
12 : start=352256, size=2048,  type=${GUID_MSFT_BASIC}, name="BOOTCODE32"
13 : start=354304, size=2048,  type=${GUID_MSFT_BASIC}, name="BOOTCODE64"
14 : start=356352, size=2048,  type=${GUID_MSFT_BASIC}, name="BL31"
15 : start=358400, size=2048,  type=${GUID_MSFT_BASIC}, name="BL32"
16 : start=360448, size=65536, type=${GUID_MSFT_BASIC}, name="KERNEL_GOLD"
17 : start=425984, size=8192,  type=${GUID_MSFT_BASIC}, name="AFW_GOLD"
18 : start=434176, size=65536, type=${GUID_MSFT_BASIC}, name="CONFIG", attrs="GUID:63"
${LAYOUT_ROOT_PART} : start=${LAYOUT_ROOT_START}, size=${LAYOUT_ROOT_SIZE}, type=${GUID_LINUX_FS}, name="WDMCH_ROOT"
EOF
    if [ "$LAYOUT_SWAP_PART" -gt 0 ]; then
        printf '%d : start=%s, size=%s, type=%s, name="WDMCH_SWAP"\n' \
            "$LAYOUT_SWAP_PART" "$LAYOUT_SWAP_START" "$LAYOUT_SWAP_SIZE" "$GUID_LINUX_SWAP"
    fi
    if [ "$LAYOUT_DATA_PART" -gt 0 ]; then
        printf '%d : start=%s, size=%s, type=%s, name="WDMCH_DATA"\n' \
            "$LAYOUT_DATA_PART" "$LAYOUT_DATA_START" "$LAYOUT_DATA_SIZE" "$GUID_LINUX_FS"
    fi
}

wdmch_layout_print_summary() {
    total_mib=$((LAYOUT_TOTAL_SECTORS / SECTORS_PER_MIB))
    total_gib=$((LAYOUT_TOTAL_SECTORS / SECTORS_PER_GIB))
    root_mib=$((LAYOUT_ROOT_SIZE / SECTORS_PER_MIB))
    op_mib=$((LAYOUT_OP_ACTUAL_SECTORS / SECTORS_PER_MIB))
    op_gib=$((LAYOUT_OP_ACTUAL_SECTORS / SECTORS_PER_GIB))
    op_whole=$((LAYOUT_OP_ACTUAL_PCT_X10 / 10))
    op_frac=$((LAYOUT_OP_ACTUAL_PCT_X10 % 10))

    printf '============================================================\n'
    printf '  WDMCH Planned Disk Layout (%d GiB / %d MiB / %s sectors)\n' \
        "$total_gib" "$total_mib" "$LAYOUT_TOTAL_SECTORS"
    printf '  Disk type : %s (%s)\n' "$LAYOUT_DISK_TYPE" "$LAYOUT_DISK_TYPE_SOURCE"
    printf '============================================================\n'
    printf '  p1..p18 : WDMCH firmware/boot slots   (244 MiB, LBA 34..499711)\n'
    printf '  p%-2d     : WDMCH_ROOT  ext4            (%6d MiB, start %s)\n' \
        "$LAYOUT_ROOT_PART" "$root_mib" "$LAYOUT_ROOT_START"
    if [ "$LAYOUT_SWAP_PART" -gt 0 ]; then
        swap_mib=$((LAYOUT_SWAP_SIZE / SECTORS_PER_MIB))
        printf '  p%-2d     : WDMCH_SWAP  swap            (%6d MiB, start %s)\n' \
            "$LAYOUT_SWAP_PART" "$swap_mib" "$LAYOUT_SWAP_START"
    else
        printf '  (swap)  : none on disk (ZRAM enabled=%s, %s MiB %s)\n' \
            "$ENABLE_ZRAM" "$ZRAM_SIZE_MB" "$ZRAM_ALGO"
    fi
    if [ "$LAYOUT_DATA_PART" -gt 0 ]; then
        data_mib=$((LAYOUT_DATA_SIZE / SECTORS_PER_MIB))
        data_gib=$((LAYOUT_DATA_SIZE / SECTORS_PER_GIB))
        printf '  p%-2d     : WDMCH_DATA  %-4s            (%6d MiB / ~%d GiB, start %s, mount %s)\n' \
            "$LAYOUT_DATA_PART" "$DATA_FS" "$data_mib" "$data_gib" "$LAYOUT_DATA_START" "$DATA_MOUNTPOINT"
    else
        printf '  (data)  : none (DATA_FS=none)\n'
    fi
    if [ "$LAYOUT_DISK_TYPE" = "hdd" ]; then
        if [ "$op_mib" -le 1 ]; then
            printf '  (unall) : Unallocated tail (HDD/NAS)  (%6d MiB, %d.%d%% — full capacity allocated)\n' \
                "$op_mib" "$op_whole" "$op_frac"
        else
            printf '  (unall) : Unallocated tail (HDD/NAS)  (%6d MiB / ~%d GiB, %d.%d%% of disk, policy: %s)\n' \
                "$op_mib" "$op_gib" "$op_whole" "$op_frac" "$LAYOUT_OP_MODE"
        fi
    else
        printf '  (unall) : SSD Over-Provisioning tail  (%6d MiB / ~%d GiB, %d.%d%% of disk, policy: %s)\n' \
            "$op_mib" "$op_gib" "$op_whole" "$op_frac" "$LAYOUT_OP_MODE"
    fi
    printf '  TRIM/OP : pre-partition blkdiscard=%s (cfg=%s) | weekly fstrim=%s (cfg=%s)\n' \
        "$LAYOUT_BLKDISCARD_EFFECTIVE" "${SSD_BLKDISCARD:-auto}" \
        "$LAYOUT_FSTRIM_EFFECTIVE" "${ENABLE_FSTRIM_TIMER:-auto}"
    if [ "$LAYOUT_DISK_TYPE" = "hdd" ]; then
        if [ "${HDD_SPINDOWN_MINUTES:-0}" -gt 0 ]; then
            printf '  HDD PM  : standby spindown after %s min (hdparm -S)\n' "$HDD_SPINDOWN_MINUTES"
        else
            printf '  HDD PM  : standby spindown disabled (drive firmware default)\n'
        fi
    fi
    if [ -n "$LAYOUT_OP_WARNING" ]; then
        printf '  WARN    : %s\n' "$LAYOUT_OP_WARNING"
    fi
    if [ -n "$LAYOUT_OP_NOTE" ]; then
        printf '  NOTE    : %s\n' "$LAYOUT_OP_NOTE"
    fi
    printf '============================================================\n'
}
