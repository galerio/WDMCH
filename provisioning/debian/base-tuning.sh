#!/bin/sh
# Base hardware, storage (SSD/HDD), RAM, and security tuning for Debian 13 on WDMCH 6.18.
set -eu
# shellcheck disable=SC1091
. /etc/wdmch-firstboot.conf

detect_root_disk() {
    root_src="$(findmnt -n -o SOURCE / 2>/dev/null || true)"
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

# 1. Volatile journald in RAM (zero SSD wear & prevents constant HDD wakeups)
if [ "$JOURNALD_VOLATILE" = "yes" ]; then
    mkdir -p /etc/systemd/journald.conf.d
    cat > /etc/systemd/journald.conf.d/99-wdmch-volatile.conf <<'EOF'
[Journal]
Storage=volatile
RuntimeMaxUse=16M
RuntimeKeepFree=64M
Compress=yes
EOF
    systemctl restart systemd-journald || true
fi

# 2. ZRAM compressed RAM swap (zstd)
if [ "$ENABLE_ZRAM" = "yes" ]; then
    cat > /etc/default/zramswap <<EOF
ALGO=${ZRAM_ALGO}
SIZE=${ZRAM_SIZE_MB}
PRIORITY=100
EOF
    systemctl enable --now zramswap.service || true
fi

# 3. Kernel sysctl optimizations (low-RAM + Gigabit + ZRAM friendly)
cat > /etc/sysctl.d/99-wdmch.conf <<'EOF'
vm.swappiness=100
vm.vfs_cache_pressure=50
vm.min_free_kbytes=32768
net.core.rmem_max=4194304
net.core.wmem_max=4194304
net.ipv4.tcp_congestion_control=cubic
EOF
sysctl --system || true

# 4. CPU DVFS governor via systemd once G2227 PMIC modules load
cat > /etc/systemd/system/wdmch-cpufreq.service <<EOF
[Unit]
Description=Set WDMCH CPU frequency governor (${CPU_GOVERNOR})
After=systemd-modules-load.service

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do [ -w "\$g" ] && echo "${CPU_GOVERNOR}" > "\$g"; done'

[Install]
WantedBy=multi-user.target
EOF
systemctl enable --now wdmch-cpufreq.service || true

# 5. Weekly SSD TRIM timer (auto: enabled on SSD, skipped on mechanical HDD)
do_fstrim="no"
case "${ENABLE_FSTRIM_TIMER:-auto}" in
    yes)  do_fstrim="yes" ;;
    no)   do_fstrim="no" ;;
    auto) [ "$EFFECTIVE_DISK_TYPE" = "ssd" ] && do_fstrim="yes" ;;
esac
if [ "$do_fstrim" = "yes" ]; then
    systemctl enable --now fstrim.timer || true
else
    printf '[base-tuning] Skipping fstrim.timer (disk_type=%s, cfg=%s)\n' \
        "$EFFECTIVE_DISK_TYPE" "${ENABLE_FSTRIM_TIMER:-auto}"
fi

# 6. Optional mechanical HDD standby/spindown timeout (hdparm -S)
if [ "${HDD_SPINDOWN_MINUTES:-0}" -gt 0 ]; then
    if [ "$EFFECTIVE_DISK_TYPE" = "hdd" ]; then
        spindown_code="$(minutes_to_hdparm_s "$HDD_SPINDOWN_MINUTES")"
        apt-get install -y hdparm
        {
            printf '#!/bin/sh\n'
            printf 'set -eu\n'
            printf 'SPINDOWN_CODE=%s\n' "$spindown_code"
            cat <<'EOF'
root_src="$(findmnt -n -o SOURCE / 2>/dev/null || true)"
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
        } > /usr/local/sbin/wdmch-hdd-spindown.sh
        chmod 0755 /usr/local/sbin/wdmch-hdd-spindown.sh
        cat > /etc/systemd/system/wdmch-hdd-spindown.service <<EOF
[Unit]
Description=Set WDMCH mechanical HDD standby timeout (${HDD_SPINDOWN_MINUTES} min)
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/wdmch-hdd-spindown.sh

[Install]
WantedBy=multi-user.target
EOF
        systemctl enable --now wdmch-hdd-spindown.service || true
    else
        printf '[base-tuning] Ignoring HDD_SPINDOWN_MINUTES=%s on non-rotational SSD\n' \
            "$HDD_SPINDOWN_MINUTES"
    fi
fi

# 7. Automatic unattended security upgrades
if [ "$UNATTENDED_UPGRADES" = "yes" ]; then
    apt-get install -y unattended-upgrades
    systemctl enable --now unattended-upgrades.service || true
fi
