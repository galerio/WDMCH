#!/usr/bin/env bash
# Automated test suite for installer/lib/config-parser.sh
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=installer/lib/config-parser.sh
. "${REPO_ROOT}/installer/lib/config-parser.sh"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

PASS=0
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
ok()   { PASS=$((PASS + 1)); printf '  PASS: %s\n' "$1"; }

printf '[test-config-parser] Running tests...\n'

# 1. Default example file loads cleanly with adaptive SSD/HDD defaults
wdmch_config_load "${REPO_ROOT}/config/wdmch-install.conf.example"
[ "$DISTRO" = "debian13" ]          || fail "Expected default DISTRO=debian13"
[ "$DISK_TYPE" = "auto" ]           || fail "Expected default DISK_TYPE=auto"
[ "$ROOT_SIZE_GB" = "20" ]          || fail "Expected default ROOT_SIZE_GB=20"
[ "$OVERPROVISION_PCT" = "auto" ]   || fail "Expected default OVERPROVISION_PCT=auto"
[ "$SSD_BLKDISCARD" = "auto" ]      || fail "Expected default SSD_BLKDISCARD=auto"
[ "$ENABLE_FSTRIM_TIMER" = "auto" ] || fail "Expected default ENABLE_FSTRIM_TIMER=auto"
[ "$HDD_SPINDOWN_MINUTES" = "0" ]   || fail "Expected default HDD_SPINDOWN_MINUTES=0"
[ "$ZRAM_ALGO" = "lzo-rle" ]        || fail "Expected default ZRAM_ALGO=lzo-rle"
[ "$SSH_ALLOW_PASSWORD" = "no" ]    || fail "Expected default SSH_ALLOW_PASSWORD=no"
[ "$ENABLE_USB_AUTOMOUNT" = "no" ]  || fail "Expected default ENABLE_USB_AUTOMOUNT=no"
ok "Default wdmch-install.conf.example loads and validates (adaptive SSD/HDD defaults)"

# 2. Windows CRLF (\r\n) file parses cleanly (including HDD/NAS options & custom ZRAM_ALGO)
printf 'DISTRO="alpine324"\r\nDISK_TYPE="hdd"\r\nROOT_SIZE_GB=12\r\nOVERPROVISION_PCT="auto"\r\nSSD_BLKDISCARD="auto"\r\nENABLE_FSTRIM_TIMER="auto"\r\nHDD_SPINDOWN_MINUTES=30\r\nZRAM_ALGO="zstd"\r\nHOSTNAME="wdmch-nas"\r\nNET_MODE="static"\r\nSTATIC_IP="192.168.1.210/24"\r\nSTATIC_GW="192.168.1.1"\r\nCONTAINER_RUNTIME="podman"\r\nFILESHARING="ksmbd"\r\nENABLE_USB_AUTOMOUNT="yes"\r\n' > "${TMP_DIR}/crlf.conf"
wdmch_config_load "${TMP_DIR}/crlf.conf"
[ "$DISTRO" = "alpine324" ]         || fail "CRLF DISTRO failed: got '$DISTRO'"
[ "$DISK_TYPE" = "hdd" ]            || fail "CRLF DISK_TYPE failed: got '$DISK_TYPE'"
[ "$ROOT_SIZE_GB" = "12" ]          || fail "CRLF ROOT_SIZE_GB failed"
[ "$OVERPROVISION_PCT" = "auto" ]   || fail "CRLF OVERPROVISION_PCT failed"
[ "$HDD_SPINDOWN_MINUTES" = "30" ]  || fail "CRLF HDD_SPINDOWN_MINUTES failed"
[ "$ZRAM_ALGO" = "zstd" ]           || fail "CRLF ZRAM_ALGO=zstd failed: got '$ZRAM_ALGO'"
[ "$HOSTNAME" = "wdmch-nas" ]       || fail "CRLF HOSTNAME failed: got '$HOSTNAME'"
[ "$CONTAINER_RUNTIME" = "podman" ] || fail "CRLF CONTAINER_RUNTIME failed"
[ "$FILESHARING" = "ksmbd" ]        || fail "CRLF FILESHARING failed"
[ "$ENABLE_USB_AUTOMOUNT" = "yes" ] || fail "CRLF ENABLE_USB_AUTOMOUNT failed"
printf 'ZRAM_ALGO="lz4"\n' > "${TMP_DIR}/lz4.conf"
wdmch_config_load "${TMP_DIR}/lz4.conf"
[ "$ZRAM_ALGO" = "lz4" ]            || fail "ZRAM_ALGO=lz4 failed: got '$ZRAM_ALGO'"
ok "Windows CRLF config (with HDD/NAS fields & zstd/lz4 ZRAM_ALGO) parses identically to LF"

# 3. Command injection attempt in config is rejected AND never executed
MARKER="${TMP_DIR}/should-not-exist"
printf 'HOSTNAME="$(touch %s)"\n' "$MARKER" > "${TMP_DIR}/inject.conf"
if wdmch_config_load "${TMP_DIR}/inject.conf" 2>/dev/null; then
    fail "Injection HOSTNAME should have been rejected"
fi
[ ! -e "$MARKER" ] || fail "CRITICAL: Config parser executed shell command!"
ok "Shell injection rejected safely without execution"

# 4. Unknown keys rejected
printf 'UNKNOWN_FOO="bar"\n' > "${TMP_DIR}/unknown.conf"
if wdmch_config_load "${TMP_DIR}/unknown.conf" 2>/dev/null; then
    fail "Unknown key should fail validation"
fi
ok "Unknown config keys are rejected"

# 5. Out-of-range values rejected
for bad in \
    'DISK_TYPE="nvme"' \
    'OVERPROVISION_PCT=85' \
    'OVERPROVISION_PCT="high"' \
    'HDD_SPINDOWN_MINUTES=360' \
    'ROOT_SIZE_GB=2' \
    'DISTRO="ubuntu"' \
    'NET_MODE="static"' \
    'DATA_FS="ntfs"' \
    'SSD_BLKDISCARD="maybe"' \
    'ENABLE_FSTRIM_TIMER="weekly"' \
    'ZRAM_ALGO="gzip"' \
    'ENABLE_USB_AUTOMOUNT="maybe"'
do
    printf '%s\n' "$bad" > "${TMP_DIR}/bad.conf"
    if wdmch_config_load "${TMP_DIR}/bad.conf" 2>/dev/null; then
        fail "Invalid setting '$bad' should have failed validation"
    fi
done
ok "Invalid values and ranges rejected"

# 6. Firstboot config writer emits parseable file with disk profile keys
wdmch_config_load "${REPO_ROOT}/config/wdmch-install.conf.example"
wdmch_config_write_firstboot "${TMP_DIR}/firstboot.conf"
sh -n "${TMP_DIR}/firstboot.conf" || fail "Generated firstboot.conf failed syntax check"
grep -q "^DISK_TYPE='auto'" "${TMP_DIR}/firstboot.conf"         || fail "Missing DISK_TYPE in firstboot.conf"
grep -q "^ZRAM_ALGO='lzo-rle'" "${TMP_DIR}/firstboot.conf"      || fail "Missing ZRAM_ALGO='lzo-rle' in firstboot.conf"
grep -q "^HDD_SPINDOWN_MINUTES='0'" "${TMP_DIR}/firstboot.conf" || fail "Missing HDD_SPINDOWN_MINUTES in firstboot.conf"
grep -q "^ENABLE_USB_AUTOMOUNT='no'" "${TMP_DIR}/firstboot.conf" || fail "Missing ENABLE_USB_AUTOMOUNT in firstboot.conf"
ok "Generated firstboot.conf passes POSIX sh syntax check and exports disk profile"

printf '[test-config-parser] %d tests passed.\n' "$PASS"
