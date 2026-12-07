#!/bin/sh
# Shared installer for lightweight USB storage automount helpers
# (/usr/local/sbin/wdmch-usb-mount.sh and /usr/local/sbin/wdmch-usb-eject).
# Sourced or executed by Debian and Alpine module-usb-automount.sh.
set -eu

wdmch_install_usb_automount_helpers() {
    mkdir -p /mnt/usb /run/wdmch-usb /usr/local/sbin

    cat > /usr/local/sbin/wdmch-usb-mount.sh <<'EOF'
#!/bin/sh
# Safe lightweight USB storage automounter for WDMCH (zero daemon overhead).
# Usage: wdmch-usb-mount.sh add|remove /dev/sdXN
set -eu

ACTION="${1:-}"
DEV_NODE="${2:-}"
USB_MNT_BASE="/mnt/usb"
STATE_DIR="/run/wdmch-usb"
FSTAB_FILE="${WDMCH_USB_FSTAB_FILE:-/etc/fstab}"

log_msg() {
    if command -v logger >/dev/null 2>&1; then
        logger -t wdmch-usb-mount "$*" || true
    fi
    printf '[wdmch-usb-mount] %s\n' "$*" >&2
}

wdmch_usb_sanitize_label() {
    sl_in="$1"
    sl_clean="$(printf '%s' "$sl_in" | tr -cs 'A-Za-z0-9._-' '_' | sed 's/^[._-]*//; s/[._-]*$//')"
    if [ -n "$sl_clean" ]; then
        printf '%.48s' "$sl_clean"
    fi
}

wdmch_usb_is_reserved_label() {
    case "$1" in
        WDMCH_ROOT|WDMCH_DATA|WDMCH_SWAP) return 0 ;;
        *) return 1 ;;
    esac
}

wdmch_usb_map_fstype() {
    case "$1" in
        ext4|ext3|ext2|btrfs|vfat|exfat) printf '%s' "$1" ;;
        ntfs) printf 'ntfs3' ;;
        *) printf '' ;;
    esac
}

wdmch_usb_is_in_fstab() {
    fb_kname="$1"
    fb_uuid="$2"
    fb_label="$3"
    [ -r "$FSTAB_FILE" ] || return 1
    awk -v dev="/dev/${fb_kname}" -v uuid="$fb_uuid" -v lbl="$fb_label" '
        /^[ \t]*($|#)/ { next }
        {
            s = $1
            if (s == dev) { found = 1; exit 0 }
            if (uuid != "" && (s == "UUID=" uuid || s == "UUID=\"" uuid "\"")) { found = 1; exit 0 }
            if (lbl != "" && (s == "LABEL=" lbl || s == "LABEL=\"" lbl "\"")) { found = 1; exit 0 }
        }
        END { exit(found ? 0 : 1) }
    ' "$FSTAB_FILE"
}

wdmch_usb_is_usb_block() {
    ub_kname="$1"
    ub_sys="/sys/class/block/${ub_kname}"
    [ -e "$ub_sys" ] || return 1
    if command -v readlink >/dev/null 2>&1; then
        ub_real="$(readlink -f "$ub_sys" 2>/dev/null || true)"
        case "$ub_real" in
            */usb*) return 0 ;;
        esac
    fi
    return 1
}

read_blkid_tag() {
    rb_dev="$1"
    rb_tag="$2"
    blkid -o value -s "$rb_tag" "$rb_dev" 2>/dev/null || true
}

do_add() {
    [ -b "$DEV_NODE" ] || exit 0
    kname="${DEV_NODE##*/}"

    if ! wdmch_usb_is_usb_block "$kname"; then
        exit 0
    fi

    fs_raw="$(read_blkid_tag "$DEV_NODE" TYPE)"
    fs_type="$(wdmch_usb_map_fstype "$fs_raw")"
    if [ -z "$fs_type" ]; then
        exit 0
    fi

    lbl_raw="$(read_blkid_tag "$DEV_NODE" LABEL)"
    uuid_raw="$(read_blkid_tag "$DEV_NODE" UUID)"

    if [ -n "$lbl_raw" ] && wdmch_usb_is_reserved_label "$lbl_raw"; then
        log_msg "WARN: Refusing to auto-mount ${DEV_NODE} with reserved label ${lbl_raw}"
        exit 0
    fi

    if wdmch_usb_is_in_fstab "$kname" "$uuid_raw" "$lbl_raw"; then
        exit 0
    fi

    if [ -r /proc/mounts ] && awk -v d="$DEV_NODE" '$1 == d { found = 1; exit 0 } END { exit(found ? 0 : 1) }' /proc/mounts 2>/dev/null; then
        exit 0
    fi

    mnt_name="$(wdmch_usb_sanitize_label "$lbl_raw")"
    if [ -z "$mnt_name" ] && [ -n "$uuid_raw" ]; then
        uuid_short="$(printf '%.8s' "$uuid_raw" | tr -cd 'A-Za-z0-9_-')"
        [ -n "$uuid_short" ] && mnt_name="usb-${uuid_short}"
    fi
    [ -n "$mnt_name" ] || mnt_name="usb-${kname}"

    target_dir="${USB_MNT_BASE}/${mnt_name}"
    if [ -e "$target_dir" ] && grep -Fqs " ${target_dir} " /proc/mounts 2>/dev/null; then
        target_dir="${USB_MNT_BASE}/${mnt_name}-${kname}"
    fi

    mkdir -p "$target_dir" "$STATE_DIR"

    mounted=0
    case "$fs_type" in
        vfat|exfat|ntfs3)
            if mount -t "$fs_type" -o noatime,nosuid,nodev,noexec,umask=0002,iocharset=utf8 "$DEV_NODE" "$target_dir" 2>/dev/null; then
                mounted=1
            elif mount -t "$fs_type" -o noatime,nosuid,nodev,noexec,umask=0002 "$DEV_NODE" "$target_dir" 2>/dev/null; then
                mounted=1
            fi
            ;;
        ext4|ext3|ext2|btrfs)
            if mount -t "$fs_type" -o noatime,nosuid,nodev "$DEV_NODE" "$target_dir" 2>/dev/null; then
                mounted=1
            fi
            ;;
    esac

    if [ "$mounted" -eq 1 ]; then
        printf '%s\n' "$target_dir" > "${STATE_DIR}/${kname}"
        log_msg "Mounted ${DEV_NODE} (${fs_type}) at ${target_dir}"
    else
        rmdir "$target_dir" 2>/dev/null || true
        log_msg "WARN: Failed to mount ${DEV_NODE} (${fs_type})"
    fi
}

do_remove() {
    kname="${DEV_NODE##*/}"
    state_file="${STATE_DIR}/${kname}"
    target_dir=""
    if [ -r "$state_file" ]; then
        target_dir="$(head -n 1 "$state_file" 2>/dev/null || true)"
    fi
    if [ -z "$target_dir" ] && [ -r /proc/mounts ]; then
        target_dir="$(awk -v d="/dev/${kname}" -v base="$USB_MNT_BASE" '$1 == d && index($2, base "/") == 1 { print $2; exit }' /proc/mounts || true)"
    fi
    if [ -n "$target_dir" ]; then
        if grep -Fqs " ${target_dir} " /proc/mounts 2>/dev/null; then
            umount "$target_dir" 2>/dev/null || umount -l "$target_dir" 2>/dev/null || true
        fi
        case "$target_dir" in
            "${USB_MNT_BASE}/"*) rmdir "$target_dir" 2>/dev/null || true ;;
        esac
    fi
    rm -f "$state_file" 2>/dev/null || true
}

if [ "${WDMCH_USB_MOUNT_LIB_ONLY:-0}" = "1" ]; then
    return 0 2>/dev/null || exit 0
fi

case "$ACTION" in
    add)    do_add ;;
    remove) do_remove ;;
    *)
        printf 'Usage: %s add|remove /dev/sdXN\n' "$0" >&2
        exit 1
        ;;
esac
EOF
    chmod 0755 /usr/local/sbin/wdmch-usb-mount.sh

    cat > /usr/local/sbin/wdmch-usb-eject <<'EOF'
#!/bin/sh
# Safely flush and unmount auto-mounted USB storage under /mnt/usb/.
set -eu

USB_MNT_BASE="/mnt/usb"
STATE_DIR="/run/wdmch-usb"

eject_one() {
    eo_target="$1"
    eo_mp=""
    eo_dev=""
    if [ -b "$eo_target" ]; then
        eo_dev="$eo_target"
        eo_mp="$(awk -v d="$eo_dev" '$1 == d { print $2; exit }' /proc/mounts || true)"
    else
        eo_mp="${eo_target%/}"
        eo_dev="$(awk -v m="$eo_mp" '$2 == m { print $1; exit }' /proc/mounts || true)"
    fi

    if [ -z "$eo_mp" ]; then
        printf 'ERROR: %s is not currently mounted.\n' "$eo_target" >&2
        return 1
    fi

    sync
    umount "$eo_mp"
    if [ -n "$eo_dev" ]; then
        eo_kname="${eo_dev##*/}"
        if command -v systemctl >/dev/null 2>&1; then
            systemctl stop "wdmch-usb-mount@${eo_kname}.service" >/dev/null 2>&1 || true
        fi
        rm -f "${STATE_DIR}/${eo_kname}" 2>/dev/null || true
    fi
    case "$eo_mp" in
        "${USB_MNT_BASE}/"*) rmdir "$eo_mp" 2>/dev/null || true ;;
    esac
    printf 'Safely unmounted %s (%s). You may now unplug the USB drive.\n' "$eo_mp" "${eo_dev:-unknown}"
}

if [ $# -eq 0 ]; then
    found=0
    if [ -r /proc/mounts ]; then
        while IFS=' ' read -r dev mp fstype _rest; do
            case "$mp" in
                "${USB_MNT_BASE}/"*)
                    printf '%s  ->  %s (%s)\n' "$dev" "$mp" "$fstype"
                    found=1
                    ;;
            esac
        done < /proc/mounts
    fi
    if [ "$found" -eq 0 ]; then
        printf 'No USB drives currently mounted under %s.\n' "$USB_MNT_BASE"
    else
        printf 'Run "wdmch-usb-eject /mnt/usb/<name>" or "wdmch-usb-eject --all" before unplugging.\n'
    fi
    exit 0
fi

if [ "$1" = "--all" ]; then
    mps="$(awk -v base="$USB_MNT_BASE" 'index($2, base "/") == 1 { print $2 }' /proc/mounts || true)"
    if [ -z "$mps" ]; then
        printf 'No USB drives currently mounted under %s.\n' "$USB_MNT_BASE"
        exit 0
    fi
    printf '%s\n' "$mps" | while IFS= read -r mp; do
        [ -n "$mp" ] || continue
        eject_one "$mp"
    done
    exit 0
fi

for arg in "$@"; do
    eject_one "$arg"
done
EOF
    chmod 0755 /usr/local/sbin/wdmch-usb-eject
}
