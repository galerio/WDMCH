#!/usr/bin/env bash
# Automated test suite for builder/flash-disk-direct.sh (100% blob-free dry-run & guards).
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

PASS=0
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
ok()   { PASS=$((PASS + 1)); printf '  PASS: %s\n' "$1"; }

printf '[test-direct-flash] Running tests...\n'

# Create complete stub 100% blob-free USB tree + SSH key (ZERO vendor blobs!)
TREE="${TMP_DIR}/usb-tree"
mkdir -p "${TREE}/payload/rootfs" "${TREE}/payload/provisioning" "${TREE}/payload/clean-boot"

for f in \
    sata.uImage rescue.sata.dtb rescue.root.sata.cpio.gz_pad.img \
    payload/sataboot-rootfs.bin payload/modules.tar.xz payload/verona-tool \
    payload/rootfs/debian13-arm64.tar.xz payload/rootfs/alpine324-arm64.tar.xz \
    payload/clean-boot/fwtable-clean.bin payload/clean-boot/config-part.img.xz
do
    printf 'stub' > "${TREE}/${f}"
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
    --config "$CFG" --tree "$TREE" --dry-run 2>/dev/null; then
    fail "Should reject missing SSH keys when password auth is disabled"
fi
ok "Anti-lockout guard rejects missing SSH key in direct-flash mode"

# 3. 100% blob-free direct-flash --image --dry-run succeeds WITHOUT --vendor-blobs!
out="$(bash "${REPO_ROOT}/builder/flash-disk-direct.sh" \
    --image "${TMP_DIR}/virtual-120g.img" --image-size 120G \
    --config "$CFG" --tree "$TREE" \
    --ssh-keys "$KEY" --dry-run)"
[ ! -e "${TMP_DIR}/virtual-120g.img" ] || fail "Dry-run must not create image file"
printf '%s\n' "$out" | grep -q 'boot metadata: clean-room' || fail "Expected clean-room default"
printf '%s\n' "$out" | grep -q 'WDMCH_ROOT'                || fail "Missing WDMCH_ROOT in dry-run plan"
printf '%s\n' "$out" | grep -q 'WDMCH_DATA'                || fail "Missing WDMCH_DATA in dry-run plan"
printf '%s\n' "$out" | grep -q 'Nothing was written'       || fail "Missing dry-run confirmation"
ok "100% blob-free direct-flash --image --dry-run validates 120 GiB layout without writing"

# 4. Direct-flash --dry-run with Alpine 3.24 + 25% Over-Provisioning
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
    --config "$ALPINE_CFG" --tree "$TREE" \
    --ssh-keys "$KEY" --dry-run)"
printf '%s\n' "$out2" | grep -q 'Distro            : alpine324' || fail "Alpine distro not selected"
printf '%s\n' "$out2" | grep -q '25\.'                           || fail "Expected >=25% OP in summary"
ok "100% blob-free direct-flash --dry-run validates Alpine 3.24 + 25% Over-Provisioning"

# 5. Direct-flash --dry-run for 4 TiB mechanical NAS HDD (0% OP, full capacity, no TRIM)
out3="$(bash "${REPO_ROOT}/builder/flash-disk-direct.sh" \
    --image "${TMP_DIR}/virtual-4t-nas.img" --image-size 4T \
    --disk-type hdd --config "$CFG" --tree "$TREE" \
    --ssh-keys "$KEY" --dry-run)"
printf '%s\n' "$out3" | grep -q 'Disk type : hdd'         || fail "4T NAS dry-run did not resolve HDD profile"
printf '%s\n' "$out3" | grep -q 'full capacity allocated' || fail "4T NAS dry-run did not allocate full capacity"
printf '%s\n' "$out3" | grep -q 'blkdiscard=no'           || fail "4T NAS dry-run should disable blkdiscard"
printf '%s\n' "$out3" | grep -q 'weekly fstrim=no'        || fail "4T NAS dry-run should disable fstrim"
ok "100% blob-free direct-flash --image-size 4T --disk-type hdd allocates full NAS capacity"

# 6. Direct-flash --dry-run for 4 TiB HDD with explicit OVERPROVISION_PCT=15 emits warning
HDD_OP_CFG="${TMP_DIR}/hdd-explicit-op.conf"
cat > "$HDD_OP_CFG" <<'EOF'
DISK_TYPE="hdd"
OVERPROVISION_PCT=15
EOF
out4="$(bash "${REPO_ROOT}/builder/flash-disk-direct.sh" \
    --image "${TMP_DIR}/virtual-4t-warn.img" --image-size 4T \
    --config "$HDD_OP_CFG" --tree "$TREE" \
    --ssh-keys "$KEY" --dry-run)"
printf '%s\n' "$out4" | grep -q 'WARN    : Mechanical HDD target' || fail "Expected explicit HDD OP warning"
ok "Direct-flash warns cleanly when explicit OP > 0 is used on a mechanical HDD"

# 7. fetch-kit.sh --help and offline missing-tree hint
fetch_help="$(bash "${REPO_ROOT}/builder/fetch-kit.sh" --help)"
printf '%s\n' "$fetch_help" | grep -q 'GitHub Releases' || fail "fetch-kit.sh --help missing expected text"

missing_err=""
if missing_err="$(bash "${REPO_ROOT}/builder/flash-disk-direct.sh" \
    --image "${TMP_DIR}/x.img" --image-size 64G \
    --config "$CFG" --tree "${TMP_DIR}/nonexistent-tree" \
    --ssh-keys "$KEY" --no-auto-fetch --dry-run 2>&1)"; then
    fail "Should fail when --tree is missing and --no-auto-fetch is set"
fi
printf '%s\n' "$missing_err" | grep -q 'builder/fetch-kit.sh' || fail "Missing fetch-kit.sh hint on missing --tree"
printf '%s\n' "$missing_err" | grep -q 'make build-usb'        || fail "Missing make build-usb hint on missing --tree"
ok "fetch-kit.sh CLI and missing-kit beginner hints verified"

printf '[test-direct-flash] %d tests passed.\n' "$PASS"
