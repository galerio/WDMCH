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

# 1. Default example file loads cleanly
wdmch_config_load "${REPO_ROOT}/config/wdmch-install.conf.example"
[ "$DISTRO" = "debian13" ]          || fail "Expected default DISTRO=debian13"
[ "$ROOT_SIZE_GB" = "20" ]          || fail "Expected default ROOT_SIZE_GB=20"
[ "$OVERPROVISION_PCT" = "15" ]     || fail "Expected default OVERPROVISION_PCT=15"
[ "$SSD_BLKDISCARD" = "yes" ]       || fail "Expected default SSD_BLKDISCARD=yes"
[ "$SSH_ALLOW_PASSWORD" = "no" ]    || fail "Expected default SSH_ALLOW_PASSWORD=no"
ok "Default wdmch-install.conf.example loads and validates"

# 2. Windows CRLF (\r\n) file parses cleanly
printf 'DISTRO="alpine324"\r\nROOT_SIZE_GB=12\r\nOVERPROVISION_PCT=20\r\nHOSTNAME="wdmch-lab"\r\nNET_MODE="static"\r\nSTATIC_IP="192.168.1.210/24"\r\nSTATIC_GW="192.168.1.1"\r\nCONTAINER_RUNTIME="podman"\r\nFILESHARING="ksmbd"\r\n' > "${TMP_DIR}/crlf.conf"
wdmch_config_load "${TMP_DIR}/crlf.conf"
[ "$DISTRO" = "alpine324" ]         || fail "CRLF DISTRO failed: got '$DISTRO'"
[ "$ROOT_SIZE_GB" = "12" ]          || fail "CRLF ROOT_SIZE_GB failed"
[ "$OVERPROVISION_PCT" = "20" ]     || fail "CRLF OVERPROVISION_PCT failed"
[ "$HOSTNAME" = "wdmch-lab" ]       || fail "CRLF HOSTNAME failed: got '$HOSTNAME'"
[ "$CONTAINER_RUNTIME" = "podman" ] || fail "CRLF CONTAINER_RUNTIME failed"
[ "$FILESHARING" = "ksmbd" ]        || fail "CRLF FILESHARING failed"
ok "Windows CRLF config parses identically to LF"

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
    'OVERPROVISION_PCT=85' \
    'ROOT_SIZE_GB=2' \
    'DISTRO="ubuntu"' \
    'NET_MODE="static"' \
    'DATA_FS="ntfs"' \
    'SSD_BLKDISCARD="maybe"'
do
    printf '%s\n' "$bad" > "${TMP_DIR}/bad.conf"
    if wdmch_config_load "${TMP_DIR}/bad.conf" 2>/dev/null; then
        fail "Invalid setting '$bad' should have failed validation"
    fi
done
ok "Invalid values and ranges rejected"

# 6. Firstboot config writer emits parseable file
wdmch_config_load "${REPO_ROOT}/config/wdmch-install.conf.example"
wdmch_config_write_firstboot "${TMP_DIR}/firstboot.conf"
sh -n "${TMP_DIR}/firstboot.conf" || fail "Generated firstboot.conf failed syntax check"
ok "Generated firstboot.conf passes POSIX sh syntax check"

printf '[test-config-parser] %d tests passed.\n' "$PASS"
