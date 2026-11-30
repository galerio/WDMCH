#!/bin/sh
# Base hardware, SSD, RAM, and OpenRC tuning for Alpine 3.24 on WDMCH 6.18.
set -eu
# shellcheck disable=SC1091
. /etc/wdmch-firstboot.conf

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

# 4. Weekly SSD TRIM via periodic cron
if [ "$ENABLE_FSTRIM_TIMER" = "yes" ]; then
    mkdir -p /etc/periodic/weekly
    cat > /etc/periodic/weekly/fstrim <<'EOF'
#!/bin/sh
/sbin/fstrim -av >/dev/null 2>&1 || true
EOF
    chmod +x /etc/periodic/weekly/fstrim
    rc-update add crond default || true
fi
