#!/usr/bin/env bash
# Automated regression test suite for the systematic pre-hardware audit fixes.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

PASS=0
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
ok()   { PASS=$((PASS + 1)); printf '  PASS: %s\n' "$1"; }

find_python() {
    local cand
    for cand in python3 python; do
        if "$cand" --version >/dev/null 2>&1; then
            printf '%s' "$cand"
            return 0
        fi
    done
    fail "Python 3 is required for audit regression tests"
}
PYTHON_BIN="$(find_python)"

printf '[test-audit-regressions] Running tests...\n'

# ---------------------------------------------------------------------------
# 1. PMIC module name: g2227-i2c (NOT g2227-mfd) across codebase & docs
# ---------------------------------------------------------------------------
grep -q '^g2227-i2c$' "${REPO_ROOT}/installer/install-wdmch.sh" || fail "install-wdmch.sh missing g2227-i2c"
grep -q 'g2227-i2c' "${REPO_ROOT}/builder/flash-disk-direct.sh" || fail "flash-disk-direct.sh missing g2227-i2c"
if grep -rn 'g2227-mfd' "${REPO_ROOT}/installer" "${REPO_ROOT}/builder" "${REPO_ROOT}/provisioning" "${REPO_ROOT}/docs" >/dev/null 2>&1; then
    fail "Found stale g2227-mfd module reference in installer/builder/provisioning/docs"
fi
ok "PMIC module name fixed to g2227-i2c with zero g2227-mfd leftovers"

# ---------------------------------------------------------------------------
# 2. Debian 13 DNS (systemd-resolved + DNSStubListener=no) & empty machine-id
# ---------------------------------------------------------------------------
DEB_BUILDER="${REPO_ROOT}/builder/build-rootfs-debian13.sh"
grep -q 'systemd-resolved' "$DEB_BUILDER" || fail "build-rootfs-debian13.sh missing systemd-resolved"
grep -q 'DNSStubListener=no' "$DEB_BUILDER" || fail "build-rootfs-debian13.sh missing DNSStubListener=no"
grep -q '/run/systemd/resolve/resolv.conf' "$DEB_BUILDER" || fail "build-rootfs-debian13.sh missing resolv.conf symlink"
grep -q '/etc/machine-id' "$DEB_BUILDER" || fail "build-rootfs-debian13.sh missing /etc/machine-id reset"
grep -q '/var/lib/dbus/machine-id' "$DEB_BUILDER" || fail "build-rootfs-debian13.sh missing dbus machine-id removal"
ok "Debian 13 rootfs builder configures systemd-resolved (DNSStubListener=no) and resets machine-id"

# ---------------------------------------------------------------------------
# 3. Alpine serial console ttyS0, zram-init load_on_start=no & flag0=100, crond
# ---------------------------------------------------------------------------
ALP_BUILDER="${REPO_ROOT}/builder/build-rootfs-alpine.sh"
ALP_TUNING="${REPO_ROOT}/provisioning/alpine/base-tuning.sh"
grep -q 'ttyS0::respawn:/sbin/getty -L 115200 ttyS0 vt100' "$ALP_BUILDER" || fail "build-rootfs-alpine.sh missing ttyS0 getty"
grep -q '^load_on_start=no$' "$ALP_TUNING" || fail "alpine/base-tuning.sh must set load_on_start=no"
grep -q '^flag0=100$' "$ALP_TUNING" || fail "alpine/base-tuning.sh must set flag0=100"
grep -q 'rc-service crond start' "$ALP_TUNING" || fail "alpine/base-tuning.sh must start crond for fstrim"
ok "Alpine rootfs ttyS0 getty, zram-init built-in/priority settings, and crond start verified"

# ---------------------------------------------------------------------------
# 4. nftables firewall validity, idempotent table flush, and automatic SMB 445
# ---------------------------------------------------------------------------
for fw in "${REPO_ROOT}/provisioning/debian/module-firewall.sh" "${REPO_ROOT}/provisioning/alpine/module-firewall.sh"; do
    sh -n "$fw"
    if grep -q 'iifname {.*"br-\*"' "$fw"; then
        fail "$(basename "$fw") still uses invalid wildcard inside nftables set"
    fi
    grep -q 'flush table inet wdmch_filter' "$fw" || fail "$(basename "$fw") missing idempotent flush table inet wdmch_filter"
    grep -q 'iifname "docker0" accept' "$fw" || fail "$(basename "$fw") missing docker0 rule"
    grep -q 'iifname "br-\*" accept' "$fw" || fail "$(basename "$fw") missing br-* rule"
    grep -q 'iifname "podman\*" accept' "$fw" || fail "$(basename "$fw") missing podman* rule"
    grep -q 'tcp dport 445 accept' "$fw" || fail "$(basename "$fw") missing automatic SMB port 445 rule"
done
ok "Debian & Alpine nftables modules use valid syntax, idempotent table flush, and auto SMB :445"

# ---------------------------------------------------------------------------
# 5. config-parser.sh hardening (BOM, trailing comment, leading zero, injection)
# ---------------------------------------------------------------------------
# shellcheck source=installer/lib/config-parser.sh
. "${REPO_ROOT}/installer/lib/config-parser.sh"

BOM_CONF="${TMP_DIR}/bom.conf"
"$PYTHON_BIN" - "$BOM_CONF" <<'PYEOF'
import sys
data = (
    '\ufeff'
    'DISTRO="debian13"   # trailing comment\r\n'
    'ROOT_SIZE_GB=20   # inline\r\n'
    'NET_MODE="static"  \r\n'
    'STATIC_IP="192.168.1.50/24"\r\n'
    'STATIC_GW="192.168.1.1"\r\n'
    'STATIC_DNS="1.1.1.1 9.9.9.9" # dns servers\r\n'
    'INITIAL_ROOT_PASSWORD="pass#word123" # keep hash inside quotes\r\n'
    'SSH_ALLOW_PASSWORD="yes"\r\n'
    'DATA_MOUNTPOINT="/mnt/data"\r\n'
    'TIMEZONE="Europe/Rome"\r\n'
)
with open(sys.argv[1], 'w', encoding='utf-8', newline='') as f:
    f.write(data)
PYEOF
wdmch_config_load "$BOM_CONF"
[ "$DISTRO" = "debian13" ] || fail "BOM + trailing comment broke DISTRO: '${DISTRO}'"
[ "$ROOT_SIZE_GB" = "20" ] || fail "Trailing comment broke ROOT_SIZE_GB: '${ROOT_SIZE_GB}'"
[ "$STATIC_DNS" = "1.1.1.1 9.9.9.9" ] || fail "Trailing comment broke STATIC_DNS: '${STATIC_DNS}'"
[ "$INITIAL_ROOT_PASSWORD" = "pass#word123" ] || fail "Hash inside quotes was corrupted: '${INITIAL_ROOT_PASSWORD}'"
wdmch_config_validate

# Reject leading-zero octal uint
OCTAL_CONF="${TMP_DIR}/octal.conf"
printf 'ROOT_SIZE_GB=020\n' > "$OCTAL_CONF"
if (wdmch_config_load "$OCTAL_CONF" && wdmch_config_validate) >/dev/null 2>&1; then
    fail "config-parser MUST reject leading-zero octal ROOT_SIZE_GB=020"
fi

# Reject forbidden system DATA_MOUNTPOINT
BAD_MP_CONF="${TMP_DIR}/badmp.conf"
printf 'DATA_MOUNTPOINT="/etc"\n' > "$BAD_MP_CONF"
if (wdmch_config_load "$BAD_MP_CONF" && wdmch_config_validate) >/dev/null 2>&1; then
    fail "config-parser MUST reject forbidden system mountpoint /etc"
fi

# Reject bad static IP / prefix
BAD_IP_CONF="${TMP_DIR}/badip.conf"
cat > "$BAD_IP_CONF" <<'EOF'
NET_MODE="static"
STATIC_IP="999.1.1.1/24"
STATIC_GW="192.168.1.1"
STATIC_DNS="1.1.1.1"
EOF
if (wdmch_config_load "$BAD_IP_CONF" && wdmch_config_validate) >/dev/null 2>&1; then
    fail "config-parser MUST reject invalid IPv4 999.1.1.1/24"
fi

# Verify wdmch_config_write_firstboot produces valid POSIX sh with proper quoting
FB_OUT="${TMP_DIR}/firstboot.conf"
wdmch_config_load "$BOM_CONF"
wdmch_config_write_firstboot "$FB_OUT" "ssd"
sh -n "$FB_OUT"
ok "config-parser.sh handles BOM, trailing comments, rejects octal/forbidden mountpoints/bad IPs"

# ---------------------------------------------------------------------------
# 6. safety-checks.sh: lsblk-free SATA detection, mount prefix safety, lockout
# ---------------------------------------------------------------------------
# shellcheck source=installer/lib/safety-checks.sh
. "${REPO_ROOT}/installer/lib/safety-checks.sh"

FAKE_SYS="${TMP_DIR}/sys-block"
mkdir -p "${TMP_DIR}/sys-devices/pci0/usb1/block/sda" "${TMP_DIR}/sys-devices/platform/9803f000.sata/ata1/block/sdb"
printf '0\n' > "${TMP_DIR}/sys-devices/pci0/usb1/block/sda/removable"
printf '0\n' > "${TMP_DIR}/sys-devices/platform/9803f000.sata/ata1/block/sdb/removable"
mkdir -p "$FAKE_SYS"
ln -s "${TMP_DIR}/sys-devices/pci0/usb1/block/sda" "${FAKE_SYS}/sda" 2>/dev/null || true
ln -s "${TMP_DIR}/sys-devices/platform/9803f000.sata/ata1/block/sdb" "${FAKE_SYS}/sdb" 2>/dev/null || true
if [ -L "${FAKE_SYS}/sdb" ] && [ -L "${FAKE_SYS}/sda" ]; then
    detected="$(WDMCH_SYS_BLOCK_ROOT="$FAKE_SYS" wdmch_detect_sata_disk)"
    [ "$detected" = "/dev/sdb" ] || fail "Expected lsblk-free SATA detection to return /dev/sdb, got '${detected}'"
else
    # Fallback on hosts without POSIX symlink support (e.g. Windows MSYS2): verify both SATA match and USB rejection
    FAKE_SYS_SATA="${TMP_DIR}/9803f000.sata/ata1/sys-block"
    mkdir -p "${FAKE_SYS_SATA}/sda" "${FAKE_SYS_SATA}/sdb"
    printf '1\n' > "${FAKE_SYS_SATA}/sda/removable"
    printf '0\n' > "${FAKE_SYS_SATA}/sdb/removable"
    detected="$(WDMCH_SYS_BLOCK_ROOT="$FAKE_SYS_SATA" wdmch_detect_sata_disk)"
    [ "$detected" = "/dev/sdb" ] || fail "Expected SATA detection to return /dev/sdb, got '${detected}'"
    FAKE_SYS_USB="${TMP_DIR}/dwc3.usb1/sys-block"
    mkdir -p "${FAKE_SYS_USB}/sdc"
    printf '0\n' > "${FAKE_SYS_USB}/sdc/removable"
    if WDMCH_SYS_BLOCK_ROOT="$FAKE_SYS_USB" wdmch_detect_sata_disk >/dev/null 2>&1; then
        fail "wdmch_detect_sata_disk MUST reject USB device even with removable=0"
    fi
fi

# Exact mount prefix regex (/dev/loop1 vs /dev/loop10, /dev/sda vs /dev/sdaa1)
FAKE_MOUNTS="${TMP_DIR}/proc-mounts"
cat > "$FAKE_MOUNTS" <<'EOF'
/dev/loop10 / ext4 rw 0 0
/dev/sdaa1 /mnt vfat ro 0 0
EOF
WDMCH_PROC_MOUNTS="$FAKE_MOUNTS" wdmch_guard_not_mounted "/dev/loop1" "/mnt"
WDMCH_PROC_MOUNTS="$FAKE_MOUNTS" wdmch_guard_not_mounted "/dev/sda" "/mnt"
printf '/dev/loop1p1 / ext4 rw 0 0\n' >> "$FAKE_MOUNTS"
if WDMCH_PROC_MOUNTS="$FAKE_MOUNTS" wdmch_guard_not_mounted "/dev/loop1" "/mnt" >/dev/null 2>&1; then
    fail "wdmch_guard_not_mounted MUST block /dev/loop1 when /dev/loop1p1 is mounted on /"
fi

# Anti-lockout guard: SSH_ALLOW_PASSWORD=yes + empty password + no keys MUST fail,
# while setting INITIAL_ROOT_PASSWORD allows it to pass
EMPTY_USB="${TMP_DIR}/empty-usb"
mkdir -p "${EMPTY_USB}/payload/rootfs" "${EMPTY_USB}/payload/clean-boot"
printf 'uimage' > "${EMPTY_USB}/sata.uImage"
printf 'dtb' > "${EMPTY_USB}/rescue.sata.dtb"
printf 'rescue' > "${EMPTY_USB}/rescue.root.sata.cpio.gz_pad.img"
printf 'sataboot' > "${EMPTY_USB}/payload/sataboot-rootfs.bin"
printf 'mods' > "${EMPTY_USB}/payload/modules.tar.xz"
printf 'verona' > "${EMPTY_USB}/payload/verona-tool"
printf 'rootfs' > "${EMPTY_USB}/payload/rootfs/debian13-arm64.tar.xz"
printf 'fwtable' > "${EMPTY_USB}/payload/clean-boot/fwtable-clean.bin"
printf 'cfg' > "${EMPTY_USB}/payload/clean-boot/config-part.img.xz"
wdmch_config_set_defaults
SSH_ALLOW_PASSWORD="yes"
INITIAL_ROOT_PASSWORD=""
if wdmch_guard_payload "$EMPTY_USB" "debian13" >/dev/null 2>&1; then
    fail "wdmch_guard_payload MUST reject SSH_ALLOW_PASSWORD=yes with empty password and no SSH key"
fi
INITIAL_ROOT_PASSWORD="StrongPassword123"
wdmch_guard_payload "$EMPTY_USB" "debian13"
ok "safety-checks.sh: lsblk-free SATA detection, exact mount prefix guard, and empty-password lockout guard verified"

# ---------------------------------------------------------------------------
# 7. sataboot, rescue initrd, install-wdmch.sh & backup-vendor-firmware.sh
# ---------------------------------------------------------------------------
grep -q 'enable_usb_power' "${REPO_ROOT}/builder/build-sataboot-initrd.sh" || fail "build-sataboot-initrd.sh missing enable_usb_power"
grep -q 'wdmch-shell' "${REPO_ROOT}/builder/build-rescue-initrd.sh" || fail "build-rescue-initrd.sh missing /bin/wdmch-shell"
grep -q 'wdmch_bootstrap_rescue_tools' "${REPO_ROOT}/installer/install-wdmch.sh" || fail "install-wdmch.sh missing rescue-tools bootstrap"
if grep -q 'rm -rf "\$UPG_ROOT_MNT"' "${REPO_ROOT}/installer/install-wdmch.sh"; then
    fail "install-wdmch.sh cleanup_upg MUST NOT rm -rf UPG_ROOT_MNT"
fi
grep -q 'remount,rw' "${REPO_ROOT}/installer/backup-vendor-firmware.sh" || fail "backup-vendor-firmware.sh missing auto remount,rw for /mnt"
ok "sataboot USB VBUS, rescue shell PATH, safe cleanup_upg, and backup /mnt remount verified"

# ---------------------------------------------------------------------------
# 8. build-rescue-tools.sh live packaging test (uses local dist tarball if available)
# ---------------------------------------------------------------------------
RT_BUILD="${TMP_DIR}/rt-build"
mkdir -p "$RT_BUILD"
LOCAL_ALPINE="${REPO_ROOT}/dist/usb-tree/payload/rootfs/alpine324-arm64.tar.xz"
if [ -s "$LOCAL_ALPINE" ]; then
    cp "$LOCAL_ALPINE" "${RT_BUILD}/alpine324-arm64.tar.xz"
    bash "${REPO_ROOT}/builder/build-rescue-tools.sh" "$RT_BUILD" >/dev/null
    [ -s "${RT_BUILD}/rescue-tools.tar.xz" ] || fail "build-rescue-tools.sh did not produce rescue-tools.tar.xz"
    rt_list="$(tar -tJf "${RT_BUILD}/rescue-tools.tar.xz")"
    for entry in bin/sfdisk bin/lsblk bin/mkfs.ext4 bin/mkfs.btrfs lib/ld-musl-aarch64.so.1; do
        printf '%s\n' "$rt_list" | grep -Eq "^(\./)?${entry}$" || fail "rescue-tools.tar.xz missing ${entry}"
    done
    ok "build-rescue-tools.sh live extraction from Alpine 3.24 ARM64 tarball verified"
else
    bash -n "${REPO_ROOT}/builder/build-rescue-tools.sh"
    ok "build-rescue-tools.sh syntax verified (no local dist/usb-tree alpine tarball)"
fi

# ---------------------------------------------------------------------------
# 9. assemble-usb-tree.sh --release-tag & SHA256SUMS coverage
# ---------------------------------------------------------------------------
ASM_BUILD="${TMP_DIR}/asm-build"
ASM_DIST="${TMP_DIR}/asm-dist"
mkdir -p "${ASM_BUILD}/upstream" "${ASM_BUILD}/clean-boot"
printf 'uimage' > "${ASM_BUILD}/upstream/sata.uImage"
printf 'dtb' > "${ASM_BUILD}/upstream/rescue.sata.dtb"
printf 'mods' > "${ASM_BUILD}/upstream/modules.tar.xz"
printf 'CONFIG_ZRAM=y\nCONFIG_ZRAM_BACKEND_LZO=y\n' > "${ASM_BUILD}/upstream/kernel-default.config"
printf 'fwtable' > "${ASM_BUILD}/clean-boot/fwtable-clean.bin"
printf 'cfg' > "${ASM_BUILD}/clean-boot/config-part.img.xz"
printf 'sataboot' > "${ASM_BUILD}/sataboot-rootfs.bin"
printf 'rescue-tools-stub' > "${ASM_BUILD}/rescue-tools.tar.xz"
printf 'deb-rootfs-stub' > "${ASM_BUILD}/debian13-arm64.tar.xz"
"$PYTHON_BIN" -c 'import sys; open(sys.argv[1], "wb").write(b"\x00" * 4194304)' "${ASM_BUILD}/rescue.root.sata.cpio.gz_pad.img"
"$PYTHON_BIN" - "${ASM_BUILD}/upstream/verona-tool" <<'PYEOF'
import struct, sys
ehdr = bytearray(64)
ehdr[0:4] = b"\x7fELF"
ehdr[4], ehdr[5], ehdr[6] = 2, 1, 1
struct.pack_into("<HHIQQQIHHHHHH", ehdr, 16, 2, 183, 1, 0x400000, 64, 0, 0, 64, 56, 1, 0, 0, 0)
ph_load = struct.pack("<IIQQQQQQ", 1, 5, 0, 0x400000, 0x400000, 0x200, 0x200, 0x1000)
with open(sys.argv[1], "wb") as f:
    f.write(ehdr + ph_load + b"\x00" * 64)
PYEOF
bash "${REPO_ROOT}/builder/assemble-usb-tree.sh" --release-tag "v0.1.0-alpha.6" "$ASM_BUILD" "$ASM_DIST" "${TMP_DIR}/no-vendor" >/dev/null
grep -q '"release_tag": "v0.1.0-alpha.6"' "${ASM_DIST}/usb-tree/manifest.json" || fail "manifest.json missing release_tag"
grep -q 'manifest.json' "${ASM_DIST}/usb-tree/SHA256SUMS" || fail "SHA256SUMS missing manifest.json"
grep -q 'payload/rescue-tools.tar.xz' "${ASM_DIST}/usb-tree/SHA256SUMS" || fail "SHA256SUMS missing payload/rescue-tools.tar.xz"
grep -q 'payload/rootfs/debian13-arm64.tar.xz' "${ASM_DIST}/usb-tree/SHA256SUMS" || fail "SHA256SUMS missing rootfs tarball"
(cd "${ASM_DIST}/usb-tree" && sha256sum -c SHA256SUMS >/dev/null)
ok "assemble-usb-tree.sh records release_tag and covers manifest, rescue-tools & rootfs in SHA256SUMS"

# ---------------------------------------------------------------------------
# 10. debootstrap cannot resolve systemd-resolved's virtual D-Bus dependency
# ---------------------------------------------------------------------------
grep -Eq '^INCLUDE_PKGS="([^"]*,)?dbus(,|")' "$DEB_BUILDER" || fail "build-rootfs-debian13.sh must include dbus for systemd-resolved"
ok "Debian 13 rootfs builder includes dbus explicitly"

# ---------------------------------------------------------------------------
# 11. First boot waits for NTP before any HTTPS package download, but never
#     blocks provisioning when the unit is offline
# ---------------------------------------------------------------------------
FB_DIR="${TMP_DIR}/fb"
mkdir -p "${FB_DIR}/bin" "${FB_DIR}/prov/debian"
sed -e "s#^CONF=.*#CONF=\"${FB_DIR}/fb.conf\"#" \
    -e "s#^MARKER=.*#MARKER=\"${FB_DIR}/done\"#" \
    -e "s#^LOG=.*#LOG=\"${FB_DIR}/fb.log\"#" \
    "${REPO_ROOT}/provisioning/firstboot-runner.sh" > "${FB_DIR}/prov/firstboot-runner.sh"
cat > "${FB_DIR}/fb.conf" <<'EOC'
DISTRO=debian13
CONTAINER_RUNTIME=none
FILESHARING=none
INSTALL_KOPIA=no
ENABLE_FIREWALL=no
EOC
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "chronyc $*" >> "$FB_CALLS"\nexit "$FB_SYNC_RC"\n' > "${FB_DIR}/bin/chronyc"
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "apt-get $*" >> "$FB_CALLS"\n' > "${FB_DIR}/bin/apt-get"
chmod +x "${FB_DIR}/bin/chronyc" "${FB_DIR}/bin/apt-get"
for sync_rc in 0 1; do
    rm -f "${FB_DIR}/calls" "${FB_DIR}/done" "${FB_DIR}/fb.log"
    FB_CALLS="${FB_DIR}/calls" FB_SYNC_RC="$sync_rc" PATH="${FB_DIR}/bin:${PATH}" sh "${FB_DIR}/prov/firstboot-runner.sh" ||
        fail "firstboot-runner.sh failed with chronyc exit ${sync_rc}"
    head -n 1 "${FB_DIR}/calls" | grep -q '^chronyc waitsync' || fail "firstboot-runner.sh must wait for the clock before apt-get"
    grep -q '^apt-get update' "${FB_DIR}/calls" || fail "firstboot-runner.sh must continue after the clock wait"
    [ -f "${FB_DIR}/done" ] || fail "firstboot-runner.sh did not complete with chronyc exit ${sync_rc}"
done
grep -q 'WARN: clock not synchronized' "${FB_DIR}/fb.log" || fail "firstboot-runner.sh must warn when the clock is not synchronized"
ok "First boot waits for NTP before package downloads and continues when offline"

printf '[test-audit-regressions] %d tests passed.\n' "$PASS"
