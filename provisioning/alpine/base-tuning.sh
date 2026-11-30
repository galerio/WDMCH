#!/bin/sh
# Base hardware, storage (SSD/HDD), RAM, and OpenRC tuning for Alpine 3.24 on WDMCH 6.18.
set -eu
# shellcheck disable=SC1091
. /etc/wdmch-firstboot.conf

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

EFFECTIVE_DISK_TYPE="$(resolve_runtime_disk_type)"
printf '[base-tuning] Runtime disk profile: %s (config DISK_TYPE=%s)\n' \
    "$EFFECTIVE_DISK_TYPE" "${DISK_TYPE:-auto}"

# 1. ZRAM compressed RAM swap (OpenRC zram-init)
if [ "$ENABLE_ZRAM" = "yes" ]; then
    cat > /etc/conf.d/zram-init <<EOF
load_on_start=yes
unload_on_stop=yes
num_devices=1
type0=swap
flag0=
size0=${ZRAM_SIZE_MB}
algo0=${ZRAM_ALGO}
EOF
    rc-update add zram-init boot || true
    rc-service zram-init start || true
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
    [ -w "\$g" ] && echo "${CPU_GOVERNOR}" > "\$g"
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
