#!/bin/sh
# WDMCH Declarative Multi-Distro Installer (runs in USB rescue shell on Monarch).
# POSIX /bin/sh compatible.
set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=installer/lib/config-parser.sh
. "${SCRIPT_DIR}/lib/config-parser.sh"
# shellcheck source=installer/lib/disk-layout.sh
. "${SCRIPT_DIR}/lib/disk-layout.sh"
# shellcheck source=installer/lib/safety-checks.sh
. "${SCRIPT_DIR}/lib/safety-checks.sh"

USB_ROOT="/mnt"
CONFIG_PATH=""
TARGET_DEV=""
DISK_TYPE_OVERRIDE=""
BOOT_META_MODE="clean-room"
UPGRADE_BOOT_ONLY=0
INCLUDE_GOLD=0
DRY_RUN=0
ASSUME_YES=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Options:
  --config FILE       Path to wdmch-install.conf (default: <usb-root>/wdmch-install.conf)
  --device DEV        Internal SATA disk (default: auto-detect single SATA disk)
  --disk-type TYPE    Override target disk profile: auto | ssd | hdd
  --usb-root DIR      Mounted FAT32 USB rescue root (default: /mnt)
  --use-vendor-blobs  Optional fallback: write user-supplied payload/vendor-blobs/
                      instead of default 100% blob-free clean-room boot metadata
  --upgrade-boot-only Non-destructive recovery/upgrade: update ONLY SATA boot slots
                      (kernel/DTB/sataboot initrd) and /lib/modules on existing WDMCH_ROOT
  --include-gold      With --upgrade-boot-only, also update GOLD rescue slots (0, 1, 2)
  --dry-run           Validate config, compute partition/OP plan, write NOTHING
  --yes               Skip interactive confirmation prompt
  -h, --help          Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --config)            CONFIG_PATH="$2"; shift 2 ;;
        --device)            TARGET_DEV="$2"; shift 2 ;;
        --disk-type)         DISK_TYPE_OVERRIDE="$2"; shift 2 ;;
        --usb-root)          USB_ROOT="$2"; shift 2 ;;
        --use-vendor-blobs)  BOOT_META_MODE="vendor-blobs"; shift ;;
        --upgrade-boot-only) UPGRADE_BOOT_ONLY=1; shift ;;
        --include-gold)      INCLUDE_GOLD=1; shift ;;
        --dry-run)           DRY_RUN=1; shift ;;
        --yes)               ASSUME_YES=1; shift ;;
        -h|--help)           usage; exit 0 ;;
        *)
            printf 'ERROR: Unknown option: %s\n' "$1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

[ -n "$CONFIG_PATH" ] || CONFIG_PATH="${USB_ROOT}/wdmch-install.conf"
if [ -d "${USB_ROOT}/payload/bin" ]; then
    PATH="${USB_ROOT}/payload/bin:${PATH}"
    export PATH
fi

TOOLS_TMP_DIR=""
VERONA_TMP_BIN=""
VERONA_EXEC=""

wdmch_bootstrap_rescue_tools() {
    need_tools=0
    command -v sfdisk >/dev/null 2>&1    || need_tools=1
    command -v mkfs.ext4 >/dev/null 2>&1 || need_tools=1
    if [ "${DATA_FS:-ext4}" = "btrfs" ] && ! command -v mkfs.btrfs >/dev/null 2>&1; then
        need_tools=1
    fi
    if [ "$need_tools" -eq 1 ] && [ -s "${USB_ROOT}/payload/rescue-tools.tar.xz" ]; then
        TOOLS_TMP_DIR="$(mktemp -d /tmp/wdmch-tools.XXXXXX)"
        tar -xJf "${USB_ROOT}/payload/rescue-tools.tar.xz" -C "$TOOLS_TMP_DIR"
        PATH="${TOOLS_TMP_DIR}/bin:${PATH}"
        export PATH
    fi
}

wdmch_resolve_usb_verona() {
    _vb="${USB_ROOT}/payload/verona-tool"
    if [ -x "$_vb" ]; then
        VERONA_EXEC="$_vb"
        return 0
    fi
    # Fallback when USB FAT32 stick is mounted with noexec
    VERONA_TMP_BIN="/tmp/wdmch-verona-tool.$$"
    cp "$_vb" "$VERONA_TMP_BIN"
    chmod 0755 "$VERONA_TMP_BIN"
    VERONA_EXEC="$VERONA_TMP_BIN"
}

if [ "$UPGRADE_BOOT_ONLY" -eq 1 ]; then
    if [ -z "$TARGET_DEV" ]; then
        TARGET_DEV="$(wdmch_detect_sata_disk)"
    fi
    printf '[upgrade-boot] Running safety guards on target: %s\n' "$TARGET_DEV"
    wdmch_guard_target_device "$TARGET_DEV" "$USB_ROOT"

    for req_f in \
        "${USB_ROOT}/sata.uImage" \
        "${USB_ROOT}/rescue.sata.dtb" \
        "${USB_ROOT}/payload/sataboot-rootfs.bin" \
        "${USB_ROOT}/payload/modules.tar.xz" \
        "${USB_ROOT}/payload/verona-tool"
    do
        if [ ! -s "$req_f" ]; then
            printf 'ERROR: Missing required boot upgrade file: %s\n' "$req_f" >&2
            exit 1
        fi
    done

    UPDATER_BIN=""
    for cand in \
        "${SCRIPT_DIR}/wdmch-update" \
        "${SCRIPT_DIR}/wdmch-update.sh" \
        "${USB_ROOT}/payload/wdmch-update" \
        "/usr/local/sbin/wdmch-update"
    do
        if [ -x "$cand" ]; then
            UPDATER_BIN="$cand"
            break
        fi
    done
    if [ -z "$UPDATER_BIN" ]; then
        printf 'ERROR: wdmch-update script not found in rescue environment or USB payload.\n' >&2
        exit 1
    fi

    UPG_MNT=""
    UPG_IS_REAL_MOUNT=0
    cleanup_upg() {
        sync || true
        if [ -n "$UPG_MNT" ]; then
            if [ "$UPG_IS_REAL_MOUNT" -eq 1 ]; then
                # NEVER run rm -rf on a real filesystem mountpoint — only umount + rmdir!
                if grep -Fqs " ${UPG_MNT} " /proc/mounts 2>/dev/null; then
                    umount "$UPG_MNT" >/dev/null 2>&1 || true
                fi
                if ! grep -Fqs " ${UPG_MNT} " /proc/mounts 2>/dev/null; then
                    rmdir "$UPG_MNT" >/dev/null 2>&1 || true
                fi
            else
                rm -rf "$UPG_MNT" >/dev/null 2>&1 || true
            fi
        fi
        [ -n "$VERONA_TMP_BIN" ] && rm -f "$VERONA_TMP_BIN" >/dev/null 2>&1 || true
    }
    trap cleanup_upg EXIT

    if [ "${ALLOW_FILE_TARGET:-0}" = "1" ] && [ -f "$TARGET_DEV" ]; then
        UPG_MNT="$(mktemp -d /tmp/wdmch-upg-root.XXXXXX)"
        mkdir -p "${UPG_MNT}/lib/modules" "${UPG_MNT}/etc"
    else
        UPG_ROOT_PART=""
        if command -v blkid >/dev/null 2>&1; then
            UPG_ROOT_PART="$(blkid 2>/dev/null | awk -v d="$TARGET_DEV" '
                BEGIN { pre = (d ~ /[0-9]$/ ? "^" d "p[0-9]+$" : "^" d "[0-9]+$") }
                /LABEL="WDMCH_ROOT"/ {
                    p = $1; sub(/:$/, "", p)
                    if (p == d || p ~ pre) { print p; exit 0 }
                }
            ' || true)"
        fi
        [ -n "$UPG_ROOT_PART" ] || UPG_ROOT_PART="$(wdmch_part_path "$TARGET_DEV" 19)"
        if [ ! -b "$UPG_ROOT_PART" ]; then
            printf 'ERROR: Existing WDMCH_ROOT partition not found on %s (%s)\n' "$TARGET_DEV" "$UPG_ROOT_PART" >&2
            exit 1
        fi
        UPG_MNT="/tmp/wdmch-upgrade-root"
        mkdir -p "$UPG_MNT"
        UPG_IS_REAL_MOUNT=1
        if [ "$DRY_RUN" -eq 1 ]; then
            mount -t ext4 -o ro "$UPG_ROOT_PART" "$UPG_MNT"
        else
            mount -t ext4 "$UPG_ROOT_PART" "$UPG_MNT"
        fi
    fi

    wdmch_resolve_usb_verona
    set -- --from-usb "$USB_ROOT" --device "$TARGET_DEV" --root-dir "$UPG_MNT" --verona-bin "$VERONA_EXEC"
    [ "$INCLUDE_GOLD" -eq 1 ] && set -- "$@" --include-gold
    [ "$DRY_RUN" -eq 1 ] && set -- "$@" --dry-run
    [ "$ASSUME_YES" -eq 1 ] && set -- "$@" --yes

    "$UPDATER_BIN" "$@"
    exit 0
fi

printf '[1/8] Loading and validating configuration: %s\n' "$CONFIG_PATH"
wdmch_config_load "$CONFIG_PATH"
if [ -n "$DISK_TYPE_OVERRIDE" ]; then
    DISK_TYPE="$DISK_TYPE_OVERRIDE"
    wdmch_config_validate
fi

if [ -z "$TARGET_DEV" ]; then
    TARGET_DEV="$(wdmch_detect_sata_disk)"
fi

printf '[2/8] Running safety guards on target: %s (boot metadata: %s)\n' "$TARGET_DEV" "$BOOT_META_MODE"
wdmch_guard_target_device "$TARGET_DEV" "$USB_ROOT"
wdmch_guard_payload "$USB_ROOT" "$DISTRO" "$BOOT_META_MODE"

# Determine total 512-byte sectors of target disk
if [ -f "$TARGET_DEV" ]; then
    if command -v stat >/dev/null 2>&1; then
        disk_bytes="$(stat -c '%s' "$TARGET_DEV")"
    else
        disk_bytes="$(wc -c < "$TARGET_DEV")"
    fi
    TOTAL_SECTORS=$((disk_bytes / 512))
elif command -v blockdev >/dev/null 2>&1; then
    TOTAL_SECTORS="$(blockdev --getsz "$TARGET_DEV")"
else
    base="$(basename "$TARGET_DEV")"
    TOTAL_SECTORS="$(cat "/sys/block/${base}/size")"
fi

printf '[3/8] Detecting drive type & computing GPT layout / Over-Provisioning...\n'
wdmch_probe_disk_type "$TARGET_DEV"
wdmch_layout_compute "$TOTAL_SECTORS" "$DETECTED_DISK_TYPE" "$DETECTED_DISK_SOURCE"
wdmch_layout_print_summary

printf '  Distro            : %s\n' "$DISTRO"
printf '  Hostname / TZ     : %s / %s\n' "$HOSTNAME" "$TIMEZONE"
printf '  Network           : %s %s\n' "$NET_MODE" "${STATIC_IP}"
printf '  SSH auth          : keys=%s, allow_password=%s\n' "$SSH_KEYS_FILE" "$SSH_ALLOW_PASSWORD"
printf '  Container runtime : %s\n' "$CONTAINER_RUNTIME"
printf '  File sharing      : %s\n' "$FILESHARING"
printf '  Extras            : kopia=%s smart=%s wireguard=%s nut=%s firewall=%s\n' \
    "$INSTALL_KOPIA" "$INSTALL_SMARTMONTOOLS" "$INSTALL_WIREGUARD" "$INSTALL_NUT_CLIENT" "$ENABLE_FIREWALL"
printf '\n'

if [ "$DRY_RUN" -eq 1 ]; then
    printf '[DRY-RUN] Generated sfdisk GPT script:\n'
    printf -- '------------------------------------------------------------\n'
    wdmch_layout_emit_sfdisk
    printf -- '------------------------------------------------------------\n'
    printf '[DRY-RUN] Validation complete. Nothing was written to %s.\n' "$TARGET_DEV"
    exit 0
fi

TARGET_MNT=""
cleanup_install() {
    sync || true
    if [ -n "$TARGET_MNT" ]; then
        if grep -Fqs " ${TARGET_MNT} " /proc/mounts 2>/dev/null; then
            umount "$TARGET_MNT" >/dev/null 2>&1 || true
        fi
        if ! grep -Fqs " ${TARGET_MNT} " /proc/mounts 2>/dev/null; then
            rmdir "$TARGET_MNT" >/dev/null 2>&1 || true
        fi
    fi
    [ -n "$TOOLS_TMP_DIR" ] && rm -rf "$TOOLS_TMP_DIR" >/dev/null 2>&1 || true
    [ -n "$VERONA_TMP_BIN" ] && rm -f "$VERONA_TMP_BIN" >/dev/null 2>&1 || true
}
trap cleanup_install EXIT

wdmch_bootstrap_rescue_tools
for req_cmd in sfdisk mkfs.ext4; do
    if ! command -v "$req_cmd" >/dev/null 2>&1; then
        printf 'ERROR: Required tool "%s" not found in rescue PATH or payload/rescue-tools.tar.xz.\n' "$req_cmd" >&2
        exit 1
    fi
done
if [ "$LAYOUT_DATA_PART" -gt 0 ] && [ "$DATA_FS" = "btrfs" ] && ! command -v mkfs.btrfs >/dev/null 2>&1; then
    printf 'ERROR: DATA_FS="btrfs" selected, but mkfs.btrfs not found in rescue PATH or payload/rescue-tools.tar.xz.\n' >&2
    exit 1
fi

if [ "$ASSUME_YES" -ne 1 ]; then
    printf 'WARNING: ALL DATA ON %s WILL BE PERMANENTLY DESTROYED!\n' "$TARGET_DEV"
    printf 'Type YES to proceed: '
    IFS= read -r reply
    if [ "$reply" != "YES" ]; then
        printf 'Aborted by user.\n'
        exit 1
    fi
fi

# Stop any auto-assembled md arrays referencing target disk
if command -v mdadm >/dev/null 2>&1; then
    for md in /dev/md0 /dev/md1 /dev/md2 /dev/md*; do
        [ -b "$md" ] && mdadm --stop "$md" >/dev/null 2>&1 || true
    done
fi

if [ "$LAYOUT_BLKDISCARD_EFFECTIVE" = "yes" ] && command -v blkdiscard >/dev/null 2>&1 && [ -b "$TARGET_DEV" ]; then
    printf '[4/8] Issuing blkdiscard (TRIM) across %s for clean SSD Over-Provisioning...\n' "$TARGET_DEV"
    blkdiscard -f "$TARGET_DEV" || printf 'WARN: blkdiscard not supported by this drive/controller; continuing.\n'
else
    printf '[4/8] Skipping blkdiscard (disk_type=%s, effective=%s, cfg=%s).\n' \
        "$LAYOUT_DISK_TYPE" "$LAYOUT_BLKDISCARD_EFFECTIVE" "$SSD_BLKDISCARD"
fi

printf '[5/8] Writing GPT partition table to %s...\n' "$TARGET_DEV"
wdmch_layout_emit_sfdisk | sfdisk --wipe always --wipe-partitions always "$TARGET_DEV"

command -v partprobe >/dev/null 2>&1 && partprobe "$TARGET_DEV" || true
command -v mdev >/dev/null 2>&1 && mdev -s || true
sleep 2

ROOT_PART_DEV="$(wdmch_part_path "$TARGET_DEV" "$LAYOUT_ROOT_PART")"
tries=0
while [ ! -b "$ROOT_PART_DEV" ] && [ "$tries" -lt 15 ]; do
    command -v mdev >/dev/null 2>&1 && mdev -s || true
    sleep 1
    tries=$((tries + 1))
done
if [ ! -b "$ROOT_PART_DEV" ]; then
    printf 'ERROR: Partition device %s did not appear after partitioning\n' "$ROOT_PART_DEV" >&2
    exit 1
fi

if [ "$BOOT_META_MODE" = "vendor-blobs" ]; then
    printf '[6/8] Writing user-supplied vendor firmware partitions (p1 base table, p7, p9..p18)...\n'
    BLOBS_DIR="${USB_ROOT}/payload/vendor-blobs"
    dd if="${BLOBS_DIR}/fwtable1.bin" of="$(wdmch_part_path "$TARGET_DEV" 1)" bs=1M conv=fsync status=none
    for p in 7 9 10 11 12 13 14 15 16 17 18; do
        dd if="${BLOBS_DIR}/${p}.img" of="$(wdmch_part_path "$TARGET_DEV" "$p")" bs=1M conv=fsync status=none
    done
else
    printf '[6/8] Initializing 100%% clean-room boot partitions (p1 FW_TABLE, p18 CONFIG FAT32; zero vendor blobs)...\n'
    CLEAN_DIR="${USB_ROOT}/payload/clean-boot"
    dd if="${CLEAN_DIR}/fwtable-clean.bin" of="$(wdmch_part_path "$TARGET_DEV" 1)" bs=1024 conv=fsync status=none
    # Clear unused legacy placeholders (AFW_A/B/GOLD disabled in FW_TABLE; BOOTCODE/BL31/BL32 live in SPI-NOR)
    for p in 7 11 12 13 14 15 17; do
        dd if=/dev/zero of="$(wdmch_part_path "$TARGET_DEV" "$p")" bs=4096 count=1 conv=fsync status=none
    done
    xz -dc "${CLEAN_DIR}/config-part.img.xz" | dd of="$(wdmch_part_path "$TARGET_DEV" 18)" bs=1M conv=fsync status=none
fi

printf '[7/8] Formatting filesystems and deploying %s rootfs + kernel modules...\n' "$DISTRO"
mkfs.ext4 -F -L WDMCH_ROOT "$ROOT_PART_DEV"

if [ "$LAYOUT_SWAP_PART" -gt 0 ]; then
    SWAP_PART_DEV="$(wdmch_part_path "$TARGET_DEV" "$LAYOUT_SWAP_PART")"
    mkswap -L WDMCH_SWAP "$SWAP_PART_DEV"
fi

if [ "$LAYOUT_DATA_PART" -gt 0 ]; then
    DATA_PART_DEV="$(wdmch_part_path "$TARGET_DEV" "$LAYOUT_DATA_PART")"
    case "$DATA_FS" in
        ext4)  mkfs.ext4 -F -m 0 -L WDMCH_DATA "$DATA_PART_DEV" ;;
        btrfs) mkfs.btrfs -f -L WDMCH_DATA "$DATA_PART_DEV" ;;
    esac
fi

TARGET_MNT="/tmp/wdmch-target"
mkdir -p "$TARGET_MNT"
mount -t ext4 "$ROOT_PART_DEV" "$TARGET_MNT"

tar -xJf "${USB_ROOT}/payload/rootfs/${DISTRO}-arm64.tar.xz" -C "$TARGET_MNT"
mkdir -p "${TARGET_MNT}/lib/modules"
tar -xJf "${USB_ROOT}/payload/modules.tar.xz" -C "${TARGET_MNT}/lib/modules"

# Configure /etc/fstab (by LABEL — immune to sda/sdb renumbering!)
{
    printf '# Generated by WDMCH Installer\n'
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

# Hostname and hosts
printf '%s\n' "$HOSTNAME" > "${TARGET_MNT}/etc/hostname"
cat > "${TARGET_MNT}/etc/hosts" <<EOF
127.0.0.1   localhost
127.0.1.1   ${HOSTNAME}
::1         localhost ip6-localhost ip6-loopback
EOF

# Timezone
if [ -f "${TARGET_MNT}/usr/share/zoneinfo/${TIMEZONE}" ]; then
    ln -sf "/usr/share/zoneinfo/${TIMEZONE}" "${TARGET_MNT}/etc/localtime"
    printf '%s\n' "$TIMEZONE" > "${TARGET_MNT}/etc/timezone"
fi

# SSH authorized keys & hardening
mkdir -p "${TARGET_MNT}/root/.ssh"
chmod 700 "${TARGET_MNT}/root/.ssh"
if [ -s "${USB_ROOT}/${SSH_KEYS_FILE}" ]; then
    tr -d '\r' < "${USB_ROOT}/${SSH_KEYS_FILE}" > "${TARGET_MNT}/root/.ssh/authorized_keys"
    chmod 600 "${TARGET_MNT}/root/.ssh/authorized_keys"
fi

mkdir -p "${TARGET_MNT}/etc/ssh/sshd_config.d"
if [ "$SSH_ALLOW_PASSWORD" = "yes" ]; then
    cat > "${TARGET_MNT}/etc/ssh/sshd_config.d/99-wdmch.conf" <<EOF
PermitRootLogin yes
PasswordAuthentication yes
PubkeyAuthentication yes
EOF
    if [ -n "$INITIAL_ROOT_PASSWORD" ]; then
        printf 'root:%s\n' "$INITIAL_ROOT_PASSWORD" | chroot "$TARGET_MNT" chpasswd
    fi
else
    cat > "${TARGET_MNT}/etc/ssh/sshd_config.d/99-wdmch.conf" <<EOF
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
EOF
fi

# Network configuration (distro-specific)
if [ "$DISTRO" = "debian13" ]; then
    mkdir -p "${TARGET_MNT}/etc/systemd/network"
    if [ "$NET_MODE" = "dhcp" ]; then
        cat > "${TARGET_MNT}/etc/systemd/network/10-eth0.network" <<EOF
[Match]
Name=eth0

[Network]
DHCP=yes
EOF
    else
        {
            printf '[Match]\nName=eth0\n\n[Network]\nAddress=%s\nGateway=%s\n' "$STATIC_IP" "$STATIC_GW"
            for dns in $STATIC_DNS; do
                printf 'DNS=%s\n' "$dns"
            done
        } > "${TARGET_MNT}/etc/systemd/network/10-eth0.network"
        # Fallback for older rootfs tarballs without systemd-resolved symlink
        if [ ! -L "${TARGET_MNT}/etc/resolv.conf" ]; then
            : > "${TARGET_MNT}/etc/resolv.conf"
            for dns in $STATIC_DNS; do
                printf 'nameserver %s\n' "$dns" >> "${TARGET_MNT}/etc/resolv.conf"
            done
        fi
    fi
    # Ensure G2227 PMIC modules load at boot for DVFS (600..1400 MHz) & real 0W power-off
    mkdir -p "${TARGET_MNT}/etc/modules-load.d"
    cat > "${TARGET_MNT}/etc/modules-load.d/wdmch-pmic.conf" <<EOF
pinctrl-single
i2c-rtk
g2227-i2c
g2227-regulator
EOF
elif [ "$DISTRO" = "alpine324" ]; then
    mkdir -p "${TARGET_MNT}/etc/network"
    if [ "$NET_MODE" = "dhcp" ]; then
        cat > "${TARGET_MNT}/etc/network/interfaces" <<EOF
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet dhcp
    hostname ${HOSTNAME}
EOF
    else
        ip_addr="${STATIC_IP%%/*}"
        cidr="${STATIC_IP#*/}"
        cat > "${TARGET_MNT}/etc/network/interfaces" <<EOF
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet static
    address ${ip_addr}/${cidr}
    gateway ${STATIC_GW}
EOF
        : > "${TARGET_MNT}/etc/resolv.conf"
        for dns in $STATIC_DNS; do
            printf 'nameserver %s\n' "$dns" >> "${TARGET_MNT}/etc/resolv.conf"
        done
    fi
    # Ensure G2227 PMIC modules load at boot under OpenRC
    cat >> "${TARGET_MNT}/etc/modules" <<EOF
pinctrl-single
i2c-rtk
g2227-i2c
g2227-regulator
EOF
fi

# Install static verona-tool and wdmch-update onto the installed OS for future updates
install -m 0755 "${USB_ROOT}/payload/verona-tool" "${TARGET_MNT}/usr/local/sbin/verona-tool"
if [ -s "${USB_ROOT}/payload/wdmch-update" ]; then
    install -m 0755 "${USB_ROOT}/payload/wdmch-update" "${TARGET_MNT}/usr/local/sbin/wdmch-update"
elif [ -s "${SCRIPT_DIR}/wdmch-update.sh" ]; then
    install -m 0755 "${SCRIPT_DIR}/wdmch-update.sh" "${TARGET_MNT}/usr/local/sbin/wdmch-update"
elif [ -s "${SCRIPT_DIR}/wdmch-update" ]; then
    install -m 0755 "${SCRIPT_DIR}/wdmch-update" "${TARGET_MNT}/usr/local/sbin/wdmch-update"
fi

# Record installed kernel/kit metadata for wdmch-update --check / --prune-modules
rel_kver="$(ls -1 "${TARGET_MNT}/lib/modules" 2>/dev/null | head -n 1 || printf '6.18.59')"
rel_ktag="v${rel_kver}"
rel_kittag="$rel_ktag"
rel_vtag="v1.0"
if [ -r "${USB_ROOT}/manifest.json" ]; then
    mj_ktag="$(awk '/"kernel_tag"/ { gsub(/^[^:]*:[ \t]*"|"[ \t]*,?[ \t]*$/, ""); print; exit }' "${USB_ROOT}/manifest.json" || true)"
    mj_rtag="$(awk '/"release_tag"/ { gsub(/^[^:]*:[ \t]*"|"[ \t]*,?[ \t]*$/, ""); print; exit }' "${USB_ROOT}/manifest.json" || true)"
    mj_vtag="$(awk '/"verona_tag"/ { gsub(/^[^:]*:[ \t]*"|"[ \t]*,?[ \t]*$/, ""); print; exit }' "${USB_ROOT}/manifest.json" || true)"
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

# Stage first-boot provisioning scripts and config
mkdir -p "${TARGET_MNT}/opt/wdmch-provisioning"
cp -a "${USB_ROOT}/payload/provisioning/." "${TARGET_MNT}/opt/wdmch-provisioning/"
find "${TARGET_MNT}/opt/wdmch-provisioning" -type f -name '*.sh' -exec chmod 0755 {} +
wdmch_config_write_firstboot "${TARGET_MNT}/etc/wdmch-firstboot.conf"

if [ "$DISTRO" = "debian13" ]; then
    cat > "${TARGET_MNT}/etc/systemd/system/wdmch-firstboot.service" <<EOF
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
    cat > "${TARGET_MNT}/etc/local.d/99-wdmch-firstboot.start" <<EOF
#!/bin/sh
if [ ! -f /etc/wdmch-provisioned ]; then
    /opt/wdmch-provisioning/firstboot-runner.sh
fi
EOF
    chmod +x "${TARGET_MNT}/etc/local.d/99-wdmch-firstboot.start"
fi

# Flush and unmount root before flashing SATA boot slots
sync
umount "$TARGET_MNT"
rmdir "$TARGET_MNT" 2>/dev/null || true
TARGET_MNT=""

wdmch_resolve_usb_verona
printf '[8/8] Flashing kernel 6.18, sataboot initrd, and DTB to SATA boot slots via verona-tool...\n'
if [ "$BOOT_META_MODE" = "clean-room" ]; then
    # Populate BOTH active/backup slots (5,12,9,8,7,6) AND replace GOLD slots (0,1,2)
    # with our safe open-source 6.18 rescue environment (disarming WD's factory reset).
    "$VERONA_EXEC" \
        --platform monarch \
        --device "$TARGET_DEV" \
        --write --kernel="${USB_ROOT}/sata.uImage" \
        --write --rootfs="${USB_ROOT}/payload/sataboot-rootfs.bin" \
        --write --dtb="${USB_ROOT}/rescue.sata.dtb" \
        --write "0:${USB_ROOT}/sata.uImage" \
        --write "1:${USB_ROOT}/rescue.sata.dtb" \
        --write "2:${USB_ROOT}/rescue.root.sata.cpio.gz_pad.img"
else
    "$VERONA_EXEC" \
        --platform monarch \
        --device "$TARGET_DEV" \
        --write --kernel="${USB_ROOT}/sata.uImage" \
        --write --rootfs="${USB_ROOT}/payload/sataboot-rootfs.bin" \
        --write --dtb="${USB_ROOT}/rescue.sata.dtb"
fi

"$VERONA_EXEC" --platform monarch --device "$TARGET_DEV" --list
sync

printf '\n============================================================\n'
printf '  INSTALLATION COMPLETED SUCCESSFULLY!\n'
printf '============================================================\n'
printf '  Next steps:\n'
printf '  1. Run: reboot -f\n'
printf '  2. Unplug the USB stick so the WDMCH boots directly from SATA.\n'
printf '  3. Connect via SSH: ssh root@<ip-address>\n'
printf '  4. Check first-boot log: cat /var/log/wdmch-firstboot.log\n'
printf '============================================================\n'
