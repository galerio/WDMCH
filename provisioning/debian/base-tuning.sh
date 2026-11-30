#!/bin/sh
# Base hardware, SSD, RAM, and security tuning for Debian 13 on WDMCH 6.18.
set -eu
# shellcheck disable=SC1091
. /etc/wdmch-firstboot.conf

# 1. Volatile journald in RAM (zero SSD write amplification)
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

# 4. CPU DVFS governor via udev/systemd once G2227 PMIC modules load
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

# 5. Weekly SSD TRIM timer
if [ "$ENABLE_FSTRIM_TIMER" = "yes" ]; then
    systemctl enable --now fstrim.timer || true
fi

# 6. Automatic unattended security upgrades
if [ "$UNATTENDED_UPGRADES" = "yes" ]; then
    apt-get install -y unattended-upgrades
    systemctl enable --now unattended-upgrades.service || true
fi
