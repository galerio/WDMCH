#!/bin/sh
# Optional lightweight USB storage automount (eudev + helper) for Alpine 3.24.
set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=provisioning/usb-automount-common.sh
. "${SCRIPT_DIR}/../usb-automount-common.sh"

apk add --no-cache exfatprogs dosfstools

wdmch_install_usb_automount_helpers

mkdir -p /etc/udev/rules.d
cat > /etc/udev/rules.d/99-wdmch-usb-automount.rules <<'EOF'
ACTION=="add", SUBSYSTEM=="block", ENV{ID_BUS}=="usb", ENV{DEVTYPE}=="partition", ENV{ID_FS_USAGE}=="filesystem", RUN+="/usr/local/sbin/wdmch-usb-mount.sh add %N"
ACTION=="add", SUBSYSTEM=="block", ENV{ID_BUS}=="usb", ENV{DEVTYPE}=="disk", ENV{ID_PART_TABLE_TYPE}!="?*", ENV{ID_FS_USAGE}=="filesystem", RUN+="/usr/local/sbin/wdmch-usb-mount.sh add %N"
ACTION=="remove", SUBSYSTEM=="block", ENV{ID_BUS}=="usb", RUN+="/usr/local/sbin/wdmch-usb-mount.sh remove %N"
EOF

if command -v udevadm >/dev/null 2>&1; then
    udevadm control --reload-rules || true
fi
