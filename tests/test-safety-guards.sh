#!/usr/bin/env bash
# Automated test suite for installer/lib/safety-checks.sh and installer --dry-run.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=installer/lib/config-parser.sh
. "${REPO_ROOT}/installer/lib/config-parser.sh"
# shellcheck source=installer/lib/safety-checks.sh
. "${REPO_ROOT}/installer/lib/safety-checks.sh"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

PASS=0
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
ok()   { PASS=$((PASS + 1)); printf '  PASS: %s\n' "$1"; }

printf '[test-safety-guards] Running tests...\n'

# 1. Partition naming helper handles both /dev/sdX and /dev/loopN
[ "$(wdmch_part_path /dev/sda 19)" = "/dev/sda19" ]       || fail "sdX partition path wrong"
[ "$(wdmch_part_path /dev/loop0 19)" = "/dev/loop0p19" ]  || fail "loopN partition path wrong"
[ "$(wdmch_part_path /dev/nvme0n1 1)" = "/dev/nvme0n1p1" ] || fail "nvme partition path wrong"
ok "Partition path helper handles sdX, loopN, nvme0n1"

# 2. Target guard refuses regular files unless ALLOW_FILE_TARGET=1
FAKE_IMG="${TMP_DIR}/disk.img"
printf 'x' > "$FAKE_IMG"
if ALLOW_FILE_TARGET=0 wdmch_guard_target_device "$FAKE_IMG" "/mnt" 2>/dev/null; then
    fail "Target guard should refuse non-block regular file"
fi
ALLOW_FILE_TARGET=1 wdmch_guard_target_device "$FAKE_IMG" "/mnt" || fail "ALLOW_FILE_TARGET=1 should allow test image"
ok "Target guard refuses non-block devices by default"

# 3. Anti-lockout guard: SSH_ALLOW_PASSWORD=no without authorized_keys MUST fail
USB="${TMP_DIR}/usb"
mkdir -p "${USB}/payload/rootfs" "${USB}/payload/vendor-blobs"
for f in \
    sata.uImage rescue.sata.dtb \
    payload/sataboot-rootfs.bin payload/modules.tar.xz payload/verona-tool \
    payload/rootfs/debian13-arm64.tar.xz \
    payload/vendor-blobs/fwtable1.bin \
    payload/vendor-blobs/7.img payload/vendor-blobs/9.img payload/vendor-blobs/10.img \
    payload/vendor-blobs/11.img payload/vendor-blobs/12.img payload/vendor-blobs/13.img \
    payload/vendor-blobs/14.img payload/vendor-blobs/15.img payload/vendor-blobs/16.img \
    payload/vendor-blobs/17.img payload/vendor-blobs/18.img
do
    printf 'stub' > "${USB}/${f}"
done

wdmch_config_set_defaults
if wdmch_guard_payload "$USB" "debian13" 2>/dev/null; then
    fail "Payload guard MUST fail when SSH_ALLOW_PASSWORD=no and authorized_keys is missing"
fi
ok "Anti-lockout guard rejects missing authorized_keys when password login disabled"

# 4. Adding authorized_keys satisfies payload guard
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey user@host\n' > "${USB}/authorized_keys"
wdmch_guard_payload "$USB" "debian13" || fail "Payload guard should pass with complete stub payload + key"
ok "Payload guard passes when all required files and SSH key are present"

# 5. End-to-end installer --dry-run against virtual 64 GiB sparse image
cp "${REPO_ROOT}/config/wdmch-install.conf.example" "${USB}/wdmch-install.conf"
if command -v truncate >/dev/null 2>&1; then
    truncate -s 64G "$FAKE_IMG"
    out="$(ALLOW_FILE_TARGET=1 sh "${REPO_ROOT}/installer/install-wdmch.sh" \
        --dry-run --usb-root "$USB" --device "$FAKE_IMG")"
    printf '%s\n' "$out" | grep -q 'WDMCH_ROOT'             || fail "Dry-run output missing WDMCH_ROOT"
    printf '%s\n' "$out" | grep -q 'SSD Over-Provisioning'  || fail "Dry-run output missing Over-Provisioning summary"
    printf '%s\n' "$out" | grep -q 'Nothing was written'    || fail "Dry-run output missing confirmation line"
    ok "End-to-end install-wdmch.sh --dry-run passes cleanly"
else
    printf '  SKIP: truncate unavailable for dry-run sparse file\n'
fi

printf '[test-safety-guards] %d tests passed.\n' "$PASS"
