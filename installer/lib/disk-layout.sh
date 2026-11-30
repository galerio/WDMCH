#!/bin/sh
# GPT Partition Layout & SSD Over-Provisioning Calculator for WDMCH (Monarch).
# POSIX /bin/sh compatible (512-byte sectors, 64-bit integer arithmetic).
# shellcheck disable=SC2034  # Library exports LAYOUT_* variables for callers.
#
# Preserves the exact vendor firmware partition offsets for p1..p18 (ending at
# LBA 499712 = 244 MiB, which is cleanly 1 MiB / 2048-sector aligned), then
# allocates 1 MiB-aligned user partitions (WDMCH_ROOT, optional WDMCH_SWAP,
# optional WDMCH_DATA) while reserving an unpartitioned SSD Over-Provisioning
# tail at the end of the drive.

SECTORS_PER_MIB=2048
SECTORS_PER_GIB=2097152
GPT_TAIL_SECTORS=34
USER_START_SECTOR=499712   # Exact end of p18 (CONFIG): 434176 + 65536 = 499712 (244 MiB)

GUID_MSFT_BASIC="EBD0A0A2-B9E5-4433-87C0-68B6B72699C7"
GUID_LINUX_FS="0FC63DAF-8483-4772-8E79-3D69D8477DE4"
GUID_LINUX_SWAP="0657FD6D-A4AB-43C4-84E5-0933C84B4F4F"

# Compute exact layout given total 512-byte sectors of the target disk.
# Reads globals: ROOT_SIZE_GB, SWAP_SIZE_GB, DATA_SIZE_GB, DATA_FS,
#                OVERPROVISION_PCT, OVERPROVISION_GB
# Sets globals:
#   LAYOUT_TOTAL_SECTORS, LAYOUT_USABLE_END, LAYOUT_ALLOCATED_END,
#   LAYOUT_OP_REQUESTED_SECTORS, LAYOUT_OP_ACTUAL_SECTORS,
#   LAYOUT_OP_ACTUAL_PCT_X10,
#   LAYOUT_ROOT_PART, LAYOUT_ROOT_START, LAYOUT_ROOT_SIZE,
#   LAYOUT_SWAP_PART, LAYOUT_SWAP_START, LAYOUT_SWAP_SIZE,
#   LAYOUT_DATA_PART, LAYOUT_DATA_START, LAYOUT_DATA_SIZE,
#   LAYOUT_LAST_PART
wdmch_layout_compute() {
    total_sectors="$1"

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

    usable_last_lba=$((total_sectors - GPT_TAIL_SECTORS))
    # Exclusive upper bound aligned down to 1 MiB
    max_aligned_end=$(((usable_last_lba + 1) / SECTORS_PER_MIB * SECTORS_PER_MIB))

    if [ "$OVERPROVISION_GB" -gt 0 ]; then
        op_req_sectors=$((OVERPROVISION_GB * SECTORS_PER_GIB))
    else
        op_req_sectors=$(((total_sectors * OVERPROVISION_PCT) / 100))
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
    root_mib=$((LAYOUT_ROOT_SIZE / SECTORS_PER_MIB))
    op_mib=$((LAYOUT_OP_ACTUAL_SECTORS / SECTORS_PER_MIB))
    op_whole=$((LAYOUT_OP_ACTUAL_PCT_X10 / 10))
    op_frac=$((LAYOUT_OP_ACTUAL_PCT_X10 % 10))

    printf '============================================================\n'
    printf '  WDMCH Planned Disk Layout (%d MiB total / %s sectors)\n' "$total_mib" "$LAYOUT_TOTAL_SECTORS"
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
        printf '  p%-2d     : WDMCH_DATA  %-4s            (%6d MiB, start %s, mount %s)\n' \
            "$LAYOUT_DATA_PART" "$DATA_FS" "$data_mib" "$LAYOUT_DATA_START" "$DATA_MOUNTPOINT"
    else
        printf '  (data)  : none (DATA_FS=none)\n'
    fi
    printf '  (unall) : SSD Over-Provisioning tail  (%6d MiB, %d.%d%% of disk)\n' \
        "$op_mib" "$op_whole" "$op_frac"
    printf '  TRIM    : pre-partition blkdiscard=%s\n' "$SSD_BLKDISCARD"
    printf '============================================================\n'
}
