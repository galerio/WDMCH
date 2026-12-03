#!/usr/bin/env bash
# Automated test suite for optional lightweight USB storage automount modules.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

PASS=0
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
ok()   { PASS=$((PASS + 1)); printf '  PASS: %s\n' "$1"; }

printf '[test-usb-automount] Running tests...\n'

COMMON="${REPO_ROOT}/provisioning/usb-automount-common.sh"
DEB_MOD="${REPO_ROOT}/provisioning/debian/module-usb-automount.sh"
ALP_MOD="${REPO_ROOT}/provisioning/alpine/module-usb-automount.sh"

# 1. POSIX sh syntax check on all three scripts
sh -n "$COMMON"
sh -n "$DEB_MOD"
sh -n "$ALP_MOD"
ok "Common, Debian, and Alpine USB automount scripts pass POSIX sh -n syntax check"

# 2. Debian module uses systemd templated unit + ENV{SYSTEMD_WANTS} (avoids udev private mount namespace)
grep -q 'wdmch-usb-mount@.service' "$DEB_MOD" || fail "Debian module missing systemd templated unit"
grep -q 'SYSTEMD_WANTS' "$DEB_MOD" || fail "Debian udev rule must delegate mount to systemd via SYSTEMD_WANTS"
if grep -q 'RUN+=' "$DEB_MOD"; then
    fail "Debian udev rule must NOT use RUN+= directly (systemd-udevd uses MountFlags=slave)"
fi
ok "Debian module delegates USB mounts via systemd templated unit (no udev private namespace trap)"

# 3. Alpine module installs exfatprogs, dosfstools, and eudev RUN+= rules
grep -q 'exfatprogs' "$ALP_MOD" || fail "Alpine module missing exfatprogs"
grep -q 'dosfstools' "$ALP_MOD" || fail "Alpine module missing dosfstools"
grep -q 'wdmch-usb-mount.sh add' "$ALP_MOD" || fail "Alpine udev rule missing add action"
grep -q 'wdmch-usb-mount.sh remove' "$ALP_MOD" || fail "Alpine udev rule missing remove action"
ok "Alpine module installs exfatprogs/dosfstools and eudev rules cleanly"

# 4. Extract embedded wdmch-usb-mount.sh and wdmch-usb-eject and syntax-check + unit-test helpers
MOUNT_SCRIPT="${TMP_DIR}/wdmch-usb-mount.sh"
EJECT_SCRIPT="${TMP_DIR}/wdmch-usb-eject"
awk 'index($0, "cat > /usr/local/sbin/wdmch-usb-mount.sh <<") > 0 {flag=1;next} flag && $0 == "EOF" {exit} flag {print}' "$COMMON" > "$MOUNT_SCRIPT"
awk 'index($0, "cat > /usr/local/sbin/wdmch-usb-eject <<") > 0 {flag=1;next} flag && $0 == "EOF" {exit} flag {print}' "$COMMON" > "$EJECT_SCRIPT"
[ -s "$MOUNT_SCRIPT" ] || fail "Failed to extract wdmch-usb-mount.sh"
[ -s "$EJECT_SCRIPT" ] || fail "Failed to extract wdmch-usb-eject"
sh -n "$MOUNT_SCRIPT"
sh -n "$EJECT_SCRIPT"
ok "Extracted wdmch-usb-mount.sh and wdmch-usb-eject pass POSIX sh -n"

# 5. Unit-test helper functions inside wdmch-usb-mount.sh
FAKE_FSTAB="${TMP_DIR}/fstab"
cat > "$FAKE_FSTAB" <<'EOF'
LABEL=WDMCH_ROOT  /  ext4  defaults  0  1
UUID=aaaa-bbbb  /mnt/usb-hdd  ext4  defaults,nofail  0  2
/dev/sdc1  /mnt/fixed  ext4  defaults,nofail  0  2
EOF

WDMCH_USB_FSTAB_FILE="$FAKE_FSTAB" WDMCH_USB_MOUNT_LIB_ONLY=1 sh -eu -c '
    . "$1"
    # Label sanitization (strips spaces, slashes, leading dots/dashes)
    s1="$(wdmch_usb_sanitize_label "My USB Drive / #1")"
    [ "$s1" = "My_USB_Drive_1" ] || { echo "Bad sanitize s1=$s1"; exit 1; }
    s2="$(wdmch_usb_sanitize_label "..hidden-name..")"
    [ "$s2" = "hidden-name" ] || { echo "Bad sanitize s2=$s2"; exit 1; }
    s3="$(wdmch_usb_sanitize_label "---...")"
    [ -z "$s3" ] || { echo "Bad sanitize s3=$s3"; exit 1; }

    # Reserved labels blocked
    wdmch_usb_is_reserved_label "WDMCH_ROOT" || exit 1
    wdmch_usb_is_reserved_label "WDMCH_DATA" || exit 1
    wdmch_usb_is_reserved_label "WDMCH_SWAP" || exit 1
    ! wdmch_usb_is_reserved_label "MY_USB" || exit 1

    # Filesystem mapping (ntfs -> ntfs3, exfat/vfat/ext4/btrfs allowed, swap rejected)
    [ "$(wdmch_usb_map_fstype ntfs)" = "ntfs3" ] || exit 1
    [ "$(wdmch_usb_map_fstype exfat)" = "exfat" ] || exit 1
    [ "$(wdmch_usb_map_fstype vfat)" = "vfat" ] || exit 1
    [ "$(wdmch_usb_map_fstype ext4)" = "ext4" ] || exit 1
    [ -z "$(wdmch_usb_map_fstype swap)" ] || exit 1

    # fstab collision detection
    wdmch_usb_is_in_fstab "sdb1" "aaaa-bbbb" "" || exit 1
    wdmch_usb_is_in_fstab "sdc1" "cccc-dddd" "" || exit 1
    ! wdmch_usb_is_in_fstab "sdd1" "eeee-ffff" "MY_USB" || exit 1
' sh "$MOUNT_SCRIPT"
ok "USB mount helper unit tests (sanitize, reserved labels, ntfs3/exfat map, fstab skip) pass"

printf '[test-usb-automount] %d tests passed.\n' "$PASS"
