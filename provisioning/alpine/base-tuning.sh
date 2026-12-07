#!/bin/sh
# Base hardware, storage (SSD/HDD), RAM, and OpenRC tuning for Alpine 3.24 on WDMCH 6.18.
set -eu

detect_root_disk() {
    root_src="$(awk '$2 == "/" && $1 ~ /^\/dev\// { print $1; exit }' /proc/mounts 2>/dev/null || true)"
    [ -n "$root_src" ] || return 0
    base="$(basename "$root_src")"
    if [ -e "/sys/class/block/${base}/partition" ]; then
        parent="$(readlink -f "/sys/class/block/${base}/.." 2>/dev/null || true)"
        [ -n "$parent" ] || return 0
        disk="$(basename "$parent")"
    else
        disk="$base"
    fi
    if [ -d "/sys/block/${disk}" ]; then
        printf '%s' "$disk"
    fi
}

resolve_runtime_disk_type() {
    case "${DISK_TYPE:-auto}" in
        ssd|hdd)
            printf '%s' "$DISK_TYPE"
            return 0
            ;;
    esac
    rdisk="$(detect_root_disk || true)"
    if [ -n "$rdisk" ] && [ -r "/sys/block/${rdisk}/queue/rotational" ]; then
        rota="$(tr -d '[:space:]' < "/sys/block/${rdisk}/queue/rotational" 2>/dev/null || true)"
        case "$rota" in
            0) printf 'ssd'; return 0 ;;
            1) printf 'hdd'; return 0 ;;
        esac
    fi
    printf '%s' "${RESOLVED_DISK_TYPE:-ssd}"
}

minutes_to_hdparm_s() {
    mins="$1"
    if [ "$mins" -le 20 ]; then
        printf '%d' "$((mins * 12))"
    else
        steps=$(((mins + 15) / 30))
        [ "$steps" -lt 1 ] && steps=1
        [ "$steps" -gt 11 ] && steps=11
        printf '%d' "$((240 + steps))"
    fi
}

resolve_zram_algo() {
    _rz_req="${1:-lzo-rle}"
    _rz_comp_file="${2:-${WDMCH_ZRAM_COMP_FILE:-/sys/block/zram0/comp_algorithm}}"

    if [ ! -r "$_rz_comp_file" ] && [ "$_rz_comp_file" = "/sys/block/zram0/comp_algorithm" ]; then
        modprobe zram 2>/dev/null || true
    fi

    if [ ! -r "$_rz_comp_file" ]; then
        printf '%s' "$_rz_req"
        return 0
    fi

    _rz_raw="$(tr -d '[]' < "$_rz_comp_file" 2>/dev/null || true)"
    _rz_found=0
    _rz_has_lzo_rle=0
    _rz_first=""
    _rz_avail_list=""

    for _rz_tok in $_rz_raw; do
        [ -n "$_rz_tok" ] || continue
        [ -z "$_rz_first" ] && _rz_first="$_rz_tok"
        if [ -z "$_rz_avail_list" ]; then
            _rz_avail_list="$_rz_tok"
        else
            _rz_avail_list="${_rz_avail_list} ${_rz_tok}"
        fi
        if [ "$_rz_tok" = "$_rz_req" ]; then
            _rz_found=1
        fi
        if [ "$_rz_tok" = "lzo-rle" ]; then
            _rz_has_lzo_rle=1
        fi
    done

    if [ "$_rz_found" -eq 1 ]; then
        printf '%s' "$_rz_req"
        return 0
    fi

    if [ "$_rz_has_lzo_rle" -eq 1 ]; then
        _rz_fallback="lzo-rle"
    elif [ -n "$_rz_first" ]; then
        _rz_fallback="$_rz_first"
    else
        _rz_fallback="$_rz_req"
    fi

    printf '[base-tuning] WARN: ZRAM_ALGO=%s is not supported by active kernel (available: %s); falling back to %s\n' \
        "$_rz_req" "${_rz_avail_list:-none}" "$_rz_fallback" >&2
    printf '%s' "$_rz_fallback"
}

if [ "${WDMCH_BASE_TUNING_LIB_ONLY:-0}" = "1" ]; then
    return 0 2>/dev/null || exit 0
fi

# shellcheck disable=SC1091
. /etc/wdmch-firstboot.conf

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
EFFECTIVE_DISK_TYPE="$(resolve_runtime_disk_type)"
printf '[base-tuning] Runtime disk profile: %s (config DISK_TYPE=%s)\n' \
    "$EFFECTIVE_DISK_TYPE" "${DISK_TYPE:-auto}"

# 1. ZRAM compressed RAM swap (OpenRC zram-init, auto-validated against active kernel)
if [ "$ENABLE_ZRAM" = "yes" ]; then
    EFFECTIVE_ZRAM_ALGO="$(resolve_zram_algo "${ZRAM_ALGO:-lzo-rle}")"
    cat > /etc/conf.d/zram-init <<EOF
load_on_start=no
unload_on_stop=no
num_devices=1
type0=swap
flag0=100
size0=${ZRAM_SIZE_MB}
algo0=${EFFECTIVE_ZRAM_ALGO}
EOF
    rc-update add zram-init boot || true
    rc-service zram-init restart || rc-service zram-init start || true
else
    rc-update del zram-init boot 2>/dev/null || true
    rc-service zram-init stop 2>/dev/null || true
fi

# 2. Kernel sysctl optimizations
cat > /etc/sysctl.d/99-wdmch.conf <<'EOF'
vm.swappiness=100
vm.vfs_cache_pressure=50
vm.min_free_kbytes=32768
net.core.rmem_max=4194304
net.core.wmem_max=4194304
net.ipv4.tcp_congestion_control=cubic
EOF
sysctl -p /etc/sysctl.d/99-wdmch.conf || true

# 3. CPU DVFS governor hook once G2227 PMIC modules load
cat > /etc/local.d/10-wdmch-cpufreq.start <<EOF
#!/bin/sh
for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
    [ -w "\$g" ] && echo "${CPU_GOVERNOR}" > "\$g" || true
done
EOF
chmod +x /etc/local.d/10-wdmch-cpufreq.start
/etc/local.d/10-wdmch-cpufreq.start || true

# 4. Weekly SSD TRIM via periodic cron (auto: enabled on SSD, skipped on HDD)
do_fstrim="no"
case "${ENABLE_FSTRIM_TIMER:-auto}" in
    yes)  do_fstrim="yes" ;;
    no)   do_fstrim="no" ;;
    auto) [ "$EFFECTIVE_DISK_TYPE" = "ssd" ] && do_fstrim="yes" ;;
esac
if [ "$do_fstrim" = "yes" ]; then
    mkdir -p /etc/periodic/weekly
    cat > /etc/periodic/weekly/fstrim <<'EOF'
#!/bin/sh
/sbin/fstrim -av >/dev/null 2>&1 || true
EOF
    chmod +x /etc/periodic/weekly/fstrim
    rc-update add crond default || true
    rc-service crond start || true
else
    printf '[base-tuning] Skipping weekly fstrim (disk_type=%s, cfg=%s)\n' \
        "$EFFECTIVE_DISK_TYPE" "${ENABLE_FSTRIM_TIMER:-auto}"
fi

# 5. Optional mechanical HDD standby/spindown timeout (hdparm -S)
if [ "${HDD_SPINDOWN_MINUTES:-0}" -gt 0 ]; then
    if [ "$EFFECTIVE_DISK_TYPE" = "hdd" ]; then
        spindown_code="$(minutes_to_hdparm_s "$HDD_SPINDOWN_MINUTES")"
        apk add --no-cache hdparm
        {
            printf '#!/bin/sh\n'
            printf 'SPINDOWN_CODE=%s\n' "$spindown_code"
            cat <<'EOF'
root_src="$(awk '$2 == "/" && index($1, "/dev/") == 1 { print $1; exit }' /proc/mounts 2>/dev/null || true)"
[ -n "$root_src" ] || exit 0
base="$(basename "$root_src")"
if [ -e "/sys/class/block/${base}/partition" ]; then
    disk="$(basename "$(readlink -f "/sys/class/block/${base}/..")")"
else
    disk="$base"
fi
if [ -b "/dev/${disk}" ] && [ "$(tr -d '[:space:]' < "/sys/block/${disk}/queue/rotational" 2>/dev/null || echo 0)" = "1" ]; then
    hdparm -S "$SPINDOWN_CODE" "/dev/${disk}" || true
fi
EOF
        } > /etc/local.d/20-wdmch-hdd-spindown.start
        chmod +x /etc/local.d/20-wdmch-hdd-spindown.start
        /etc/local.d/20-wdmch-hdd-spindown.start || true
    else
        printf '[base-tuning] Ignoring HDD_SPINDOWN_MINUTES=%s on non-rotational SSD\n' \
            "$HDD_SPINDOWN_MINUTES"
    fi
fi

# 6. Automatic pstore / ramoops crash log archiving
if [ "${ENABLE_PSTORE_SAVE:-yes}" = "yes" ]; then
    # shellcheck source=provisioning/pstore-save-common.sh
    # shellcheck disable=SC1091
    . "${SCRIPT_DIR}/../pstore-save-common.sh"
    wdmch_install_pstore_save_helper
    cat > /etc/local.d/15-wdmch-pstore-save.start <<'EOF'
#!/bin/sh
/usr/local/sbin/wdmch-pstore-save.sh || true
EOF
    chmod 0755 /etc/local.d/15-wdmch-pstore-save.start
    /etc/local.d/15-wdmch-pstore-save.start || true
fi
