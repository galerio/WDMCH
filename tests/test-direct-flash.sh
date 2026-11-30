#!/usr/bin/env bash
# Automated test suite for builder/flash-disk-direct.sh (dry-run & argument safety).
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

PASS=0
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
ok()   { PASS=$((PASS + 1)); printf '  PASS: %s\n' "$1"; }

printf '[test-direct-flash] Running tests...\n'

# Create complete stub USB tree + vendor blobs + SSH key
TREE="${TMP_DIR}/usb-tree"
BLOBS="${TMP_DIR}/vendor-blobs"
mkdir -p "${TREE}/payload/rootfs" "${TREE}/payload/provisioning" "$BLOBS"

for f in \
    sata.uImage rescue.sata.dtb \
    payload/sataboot-rootfs.bin payload/modules.tar.xz payload/verona-tool \
    payload/rootfs/debian13-arm64.tar.xz payload/rootfs/alpine324-arm64.tar.xz
do
    printf 'stub' > "${TREE}/${f}"
done
for b in fwtable1.bin 7.img 9.img 10.img 11.img 12.img 13.img 14.img 15.img 16.img 17.img 18.img; do
    printf 'blob' > "${BLOBS}/${b}"
done
KEY="${TMP_DIR}/id_ed25519.pub"
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestDirectKey user@host\n' > "$KEY"
CFG="${REPO_ROOT}/config/wdmch-install.conf.example"

# 1. Reject specifying both --device and --image
if bash "${REPO_ROOT}/builder/flash-disk-direct.sh" \
    --device /dev/null --image "${TMP_DIR}/x.img" --dry-run 2>/dev/null; then
    fail "Should reject both --device and --image"
fi
ok "Rejects conflicting --device and --image arguments"

# 2. Reject missing SSH key when SSH_ALLOW_PASSWORD=no
if bash "${REPO_ROOT}/builder/flash-disk-direct.sh" \
    --image "${TMP_DIR}/x.img" --image-size 64G \
    --config "$CFG" --tree "$TREE" --vendor-blobs "$BLOBS" --dry-run 2>/dev/null; then
    fail "Should reject missing SSH keys when password auth is disabled"
fi
ok "Anti-lockout guard rejects missing SSH key in direct-flash mode"

# 3. Direct-flash --image --dry-run succeeds and writes nothing
out="$(bash "${REPO_ROOT}/builder/flash-disk-direct.sh" \
    --image "${TMP_DIR}/virtual-120g.img" --image-size 120G \
    --config "$CFG" --tree "$TREE" --vendor-blobs "$BLOBS" \
    --ssh-keys "$KEY" --dry-run)"
[ ! -e "${TMP_DIR}/virtual-120g.img" ] || fail "Dry-run must not create image file"
printf '%s\n' "$out" | grep -q 'DIRECT PC-TO-SSD FLASH' || fail "Missing direct flash mode banner"
printf '%s\n' "$out" | grep -q 'WDMCH_ROOT'             || fail "Missing WDMCH_ROOT in dry-run plan"
printf '%s\n' "$out" | grep -q 'WDMCH_DATA'             || fail "Missing WDMCH_DATA in dry-run plan"
printf '%s\n' "$out" | grep -q 'Nothing was written'    || fail "Missing dry-run confirmation"
ok "Direct-flash --image --dry-run validates 120 GiB layout without writing"

# 4. Direct-flash --dry-run with Alpine 3.24 + fixed Over-Provisioning
ALPINE_CFG="${TMP_DIR}/alpine.conf"
cat > "$ALPINE_CFG" <<'EOF'
DISTRO="alpine324"
ROOT_SIZE_GB=16
SWAP_SIZE_GB=0
DATA_SIZE_GB="auto"
OVERPROVISION_PCT=25
CONTAINER_RUNTIME="docker"
FILESHARING="ksmbd"
EOF
out2="$(bash "${REPO_ROOT}/builder/flash-disk-direct.sh" \
    --image "${TMP_DIR}/virtual-64g.img" --image-size 64G \
    --config "$ALPINE_CFG" --tree "$TREE" --vendor-blobs "$BLOBS" \
    --ssh-keys "$KEY" --dry-run)"
printf '%s\n' "$out2" | grep -q 'Distro            : alpine324' || fail "Alpine distro not selected"
printf '%s\n' "$out2" | grep -q '25\.'                           || fail "Expected >=25% OP in summary"
ok "Direct-flash --dry-run validates Alpine 3.24 + 25% Over-Provisioning"

printf '[test-direct-flash] %d tests passed.\n' "$PASS"
