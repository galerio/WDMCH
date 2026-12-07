#!/bin/sh
# WDMCH First-Boot Modular Provisioning Runner.
# Runs once after the first boot from internal SATA, driven by /etc/wdmch-firstboot.conf.
set -eu

CONF="/etc/wdmch-firstboot.conf"
MARKER="/etc/wdmch-provisioned"
LOG="/var/log/wdmch-firstboot.log"
BASE_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"

[ ! -f "$MARKER" ] || exit 0
[ -f "$CONF" ] || { echo "ERROR: Missing $CONF" >&2; exit 1; }

# shellcheck disable=SC1090
. "$CONF"

mkdir -p "$(dirname "$LOG")"
exec >>"$LOG" 2>&1

printf '=== WDMCH First-Boot Provisioning started: %s ===\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
printf 'Distro: %s | Runtime: %s | Filesharing: %s\n' "$DISTRO" "$CONTAINER_RUNTIME" "$FILESHARING"

run_mod() {
    mod_path="$1"
    if [ -x "$mod_path" ]; then
        printf '[firstboot] Running %s ...\n' "$(basename "$mod_path")"
        "$mod_path"
    else
        printf '[firstboot] Skipping missing module: %s\n' "$mod_path"
    fi
}

case "$DISTRO" in
    debian13)
        MOD_DIR="${BASE_DIR}/debian"
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -y
        run_mod "${MOD_DIR}/base-tuning.sh"
        case "$CONTAINER_RUNTIME" in
            docker) run_mod "${MOD_DIR}/module-docker.sh" ;;
            podman) run_mod "${MOD_DIR}/module-podman.sh" ;;
            none)   ;;
        esac
        case "$FILESHARING" in
            ksmbd) run_mod "${MOD_DIR}/module-ksmbd.sh" ;;
            samba) run_mod "${MOD_DIR}/module-samba.sh" ;;
            none)  ;;
        esac
        [ "$INSTALL_KOPIA" = "yes" ]        && run_mod "${MOD_DIR}/module-kopia.sh"
        [ "$ENABLE_FIREWALL" = "yes" ]      && run_mod "${MOD_DIR}/module-firewall.sh"
        [ "${ENABLE_USB_AUTOMOUNT:-no}" = "yes" ] && run_mod "${MOD_DIR}/module-usb-automount.sh"
        run_mod "${MOD_DIR}/module-extras.sh"
        apt-get autoremove -y
        apt-get clean
        ;;
    alpine324)
        MOD_DIR="${BASE_DIR}/alpine"
        apk update
        run_mod "${MOD_DIR}/base-tuning.sh"
        case "$CONTAINER_RUNTIME" in
            docker) run_mod "${MOD_DIR}/module-docker.sh" ;;
            podman) apk add --no-cache podman podman-compose ;;
            none)   ;;
        esac
        case "$FILESHARING" in
            ksmbd) run_mod "${MOD_DIR}/module-ksmbd.sh" ;;
            samba)
                apk add --no-cache samba
                rc-update add samba default || true
                rc-service samba start || true
                ;;
            none)  ;;
        esac
        if [ "${INSTALL_KOPIA:-no}" = "yes" ]; then
            printf '[firstboot] WARN: INSTALL_KOPIA=yes is only supported on debian13 (skipped on alpine324).\n'
        fi
        [ "$ENABLE_FIREWALL" = "yes" ]      && run_mod "${MOD_DIR}/module-firewall.sh"
        [ "${ENABLE_USB_AUTOMOUNT:-no}" = "yes" ] && run_mod "${MOD_DIR}/module-usb-automount.sh"
        run_mod "${MOD_DIR}/module-extras.sh"
        ;;
    *)
        printf 'ERROR: Unsupported DISTRO=%s\n' "$DISTRO" >&2
        exit 1
        ;;
esac

date -u '+%Y-%m-%dT%H:%M:%SZ' > "$MARKER"
printf '=== WDMCH First-Boot Provisioning completed successfully ===\n'
