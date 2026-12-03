#!/bin/sh
# Optional lightweight USB storage automount (udev -> systemd-mount unit) for Debian 13.
set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=provisioning/usb-automount-common.sh
. "${SCRIPT_DIR}/../usb-automount-common.sh"

apt-get install -y exfatprogs

wdmch_install_usb_automount_helpers

cat > /etc/systemd/system/wdmch-usb-mount@.service <<'EOF'
[Unit]
Description=WDMCH USB Storage Auto-Mount (%i)
BindsTo=dev-%i.device
After=dev-%i.device local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/wdmch-usb-mount.sh add /dev/%i
ExecStop=/usr/local/sbin/wdmch-usb-mount.sh remove /dev/%i
EOF

cat > /etc/udev/rules.d/99-wdmch-usb-automount.rules <<'EOF'
# Trigger systemd mount unit (avoids systemd-udevd private mount namespace)
ACTION=="add", SUBSYSTEM=="block", ENV{ID_BUS}=="usb", ENV{DEVTYPE}=="partition", ENV{ID_FS_USAGE}=="filesystem", TAG+="systemd", ENV{SYSTEMD_WANTS}="wdmch-usb-mount@%k.service"
ACTION=="add", SUBSYSTEM=="block", ENV{ID_BUS}=="usb", ENV{DEVTYPE}=="disk", ENV{ID_PART_TABLE_TYPE}!="?*", ENV{ID_FS_USAGE}=="filesystem", TAG+="systemd", ENV{SYSTEMD_WANTS}="wdmch-usb-mount@%k.service"
EOF

systemctl daemon-reload || true
udevadm control --reload-rules || true
