#!/bin/sh
# Strict, CRLF-safe declarative parser and validator for wdmch-install.conf.
# POSIX /bin/sh compatible (works in BusyBox ash, dash, and bash).
# Never executes config files with 'source'/'.' — parses KEY=VALUE safely.
# shellcheck disable=SC2034  # Library assigns variables consumed by callers.

wdmch_config_set_defaults() {
    DISTRO="debian13"
    DISK_TYPE="auto"
    ROOT_SIZE_GB=20
    SWAP_SIZE_GB=0
    DATA_SIZE_GB="auto"
    DATA_FS="ext4"
    DATA_MOUNTPOINT="/mnt/data"
    OVERPROVISION_PCT="auto"
    OVERPROVISION_GB=0
    SSD_BLKDISCARD="auto"

    HOSTNAME="wdmch"
    TIMEZONE="UTC"
    NET_MODE="dhcp"
    STATIC_IP=""
    STATIC_GW=""
    STATIC_DNS="1.1.1.1 9.9.9.9"

    SSH_KEYS_FILE="authorized_keys"
    SSH_ALLOW_PASSWORD="no"
    INITIAL_ROOT_PASSWORD=""
    ENABLE_FIREWALL="yes"

    ENABLE_ZRAM="yes"
    ZRAM_SIZE_MB=512
    ZRAM_ALGO="lzo-rle"
    CPU_GOVERNOR="schedutil"
    JOURNALD_VOLATILE="yes"
    ENABLE_FSTRIM_TIMER="auto"
    HDD_SPINDOWN_MINUTES=0
    ENABLE_WATCHDOG="yes"

    CONTAINER_RUNTIME="docker"
    FILESHARING="none"
    INSTALL_KOPIA="no"
    INSTALL_SMARTMONTOOLS="yes"
    INSTALL_WIREGUARD="no"
    INSTALL_NUT_CLIENT="no"
    UNATTENDED_UPGRADES="yes"
    ENABLE_USB_AUTOMOUNT="no"
}

_wdmch_is_uint() {
    case "$1" in
        ""|*[!0-9]*|0[0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

_wdmch_is_ipv4() {
    _ip="$1"
    _old_ifs="$IFS"
    IFS='.'
    # shellcheck disable=SC2086
    set -- $_ip
    IFS="$_old_ifs"
    [ $# -eq 4 ] || return 1
    case "$_ip" in
        .*|*.) return 1 ;;
    esac
    for _oct in "$1" "$2" "$3" "$4"; do
        _wdmch_is_uint "$_oct" || return 1
        [ "$_oct" -le 255 ] || return 1
    done
    return 0
}

_wdmch_is_ipv4_cidr() {
    case "$1" in
        */*/*) return 1 ;;
        */*)
            _cidr_ip="${1%%/*}"
            _cidr_pfx="${1#*/}"
            _wdmch_is_ipv4 "$_cidr_ip" || return 1
            _wdmch_is_uint "$_cidr_pfx" || return 1
            [ "$_cidr_pfx" -ge 1 ] && [ "$_cidr_pfx" -le 32 ] || return 1
            return 0
            ;;
        *) return 1 ;;
    esac
}

_wdmch_sh_quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

_wdmch_is_yesno() {
    case "$1" in
        yes|no) return 0 ;;
        *) return 1 ;;
    esac
}

_wdmch_is_yesno_auto() {
    case "$1" in
        yes|no|auto) return 0 ;;
        *) return 1 ;;
    esac
}

_wdmch_strip_quotes() {
    val="$1"
    # Trim leading spaces/tabs
    val="${val#"${val%%[! 	]*}"}"
    case "$val" in
        \"*)
            _sq_rest="${val#\"}"
            case "$_sq_rest" in
                *\"*)
                    _sq_inner="${_sq_rest%%\"*}"
                    _sq_after="${_sq_rest#*\"}"
                    _sq_after="${_sq_after#"${_sq_after%%[! 	]*}"}"
                    case "$_sq_after" in
                        ""|\#*)
                            printf '%s' "$_sq_inner"
                            return 0
                            ;;
                    esac
                    ;;
            esac
            ;;
        \'*)
            _sq_rest="${val#\'}"
            case "$_sq_rest" in
                *\'*)
                    _sq_inner="${_sq_rest%%\'*}"
                    _sq_after="${_sq_rest#*\'}"
                    _sq_after="${_sq_after#"${_sq_after%%[! 	]*}"}"
                    case "$_sq_after" in
                        ""|\#*)
                            printf '%s' "$_sq_inner"
                            return 0
                            ;;
                    esac
                    ;;
            esac
            ;;
    esac
    val="${val%%#*}"
    val="${val%"${val##*[! 	]}"}"
    printf '%s' "$val"
}

wdmch_config_load() {
    cfg_file="$1"
    wdmch_config_set_defaults

    if [ ! -f "$cfg_file" ]; then
        printf 'ERROR: Configuration file not found: %s\n' "$cfg_file" >&2
        return 1
    fi

    cr="$(printf '\r')"
    bom="$(printf '\357\273\277')"
    line_no=0
    # Strip UTF-8 BOM (line 1) & CR (\r) for Windows-edited files; process even without trailing newline
    while IFS= read -r raw_line || [ -n "$raw_line" ]; do
        line_no=$((line_no + 1))
        line="${raw_line%"$cr"}"
        if [ "$line_no" -eq 1 ]; then
            line="${line#"$bom"}"
        fi
        # Trim leading spaces/tabs without spawning subshells
        trimmed="${line#"${line%%[! 	]*}"}"
        case "$trimmed" in
            ""|\#*) continue ;;
        esac

        case "$trimmed" in
            *=*) ;;
            *)
                printf 'ERROR: Invalid syntax at %s:%d: %s\n' "$cfg_file" "$line_no" "$trimmed" >&2
                return 1
                ;;
        esac

        key="${trimmed%%=*}"
        raw_val="${trimmed#*=}"
        # Trim trailing spaces/tabs around key
        key="${key%"${key##*[! 	]}"}"
        val="$(_wdmch_strip_quotes "$raw_val")"

        case "$key" in
            DISTRO)                DISTRO="$val" ;;
            DISK_TYPE)             DISK_TYPE="$val" ;;
            ROOT_SIZE_GB)          ROOT_SIZE_GB="$val" ;;
            SWAP_SIZE_GB)          SWAP_SIZE_GB="$val" ;;
            DATA_SIZE_GB)          DATA_SIZE_GB="$val" ;;
            DATA_FS)               DATA_FS="$val" ;;
            DATA_MOUNTPOINT)       DATA_MOUNTPOINT="$val" ;;
            OVERPROVISION_PCT)     OVERPROVISION_PCT="$val" ;;
            OVERPROVISION_GB)      OVERPROVISION_GB="$val" ;;
            SSD_BLKDISCARD)        SSD_BLKDISCARD="$val" ;;
            HOSTNAME)              HOSTNAME="$val" ;;
            TIMEZONE)              TIMEZONE="$val" ;;
            NET_MODE)              NET_MODE="$val" ;;
            STATIC_IP)             STATIC_IP="$val" ;;
            STATIC_GW)             STATIC_GW="$val" ;;
            STATIC_DNS)            STATIC_DNS="$val" ;;
            SSH_KEYS_FILE)         SSH_KEYS_FILE="$val" ;;
            SSH_ALLOW_PASSWORD)    SSH_ALLOW_PASSWORD="$val" ;;
            INITIAL_ROOT_PASSWORD) INITIAL_ROOT_PASSWORD="$val" ;;
            ENABLE_FIREWALL)       ENABLE_FIREWALL="$val" ;;
            ENABLE_ZRAM)           ENABLE_ZRAM="$val" ;;
            ZRAM_SIZE_MB)          ZRAM_SIZE_MB="$val" ;;
            ZRAM_ALGO)             ZRAM_ALGO="$val" ;;
            CPU_GOVERNOR)          CPU_GOVERNOR="$val" ;;
            JOURNALD_VOLATILE)     JOURNALD_VOLATILE="$val" ;;
            ENABLE_FSTRIM_TIMER)   ENABLE_FSTRIM_TIMER="$val" ;;
            HDD_SPINDOWN_MINUTES)  HDD_SPINDOWN_MINUTES="$val" ;;
            ENABLE_WATCHDOG)       ENABLE_WATCHDOG="$val" ;;
            CONTAINER_RUNTIME)     CONTAINER_RUNTIME="$val" ;;
            FILESHARING)           FILESHARING="$val" ;;
            INSTALL_KOPIA)         INSTALL_KOPIA="$val" ;;
            INSTALL_SMARTMONTOOLS) INSTALL_SMARTMONTOOLS="$val" ;;
            INSTALL_WIREGUARD)     INSTALL_WIREGUARD="$val" ;;
            INSTALL_NUT_CLIENT)    INSTALL_NUT_CLIENT="$val" ;;
            UNATTENDED_UPGRADES)   UNATTENDED_UPGRADES="$val" ;;
            ENABLE_USB_AUTOMOUNT)  ENABLE_USB_AUTOMOUNT="$val" ;;
            *)
                printf 'ERROR: Unknown configuration key "%s" at %s:%d\n' "$key" "$cfg_file" "$line_no" >&2
                return 1
                ;;
        esac
    done < "$cfg_file"

    wdmch_config_validate
}

wdmch_config_validate() {
    case "$DISTRO" in
        debian13|alpine324) ;;
        *)
            printf 'ERROR: Invalid DISTRO="%s" (allowed: debian13, alpine324)\n' "$DISTRO" >&2
            return 1
            ;;
    esac

    case "$DISK_TYPE" in
        auto|ssd|hdd) ;;
        *)
            printf 'ERROR: Invalid DISK_TYPE="%s" (allowed: auto, ssd, hdd)\n' "$DISK_TYPE" >&2
            return 1
            ;;
    esac

    if ! _wdmch_is_uint "$ROOT_SIZE_GB" || [ "$ROOT_SIZE_GB" -lt 4 ]; then
        printf 'ERROR: ROOT_SIZE_GB must be an integer >= 4 (got "%s")\n' "$ROOT_SIZE_GB" >&2
        return 1
    fi

    if ! _wdmch_is_uint "$SWAP_SIZE_GB" || [ "$SWAP_SIZE_GB" -gt 32 ]; then
        printf 'ERROR: SWAP_SIZE_GB must be an integer 0..32 (got "%s")\n' "$SWAP_SIZE_GB" >&2
        return 1
    fi

    if [ "$DATA_SIZE_GB" != "auto" ]; then
        if ! _wdmch_is_uint "$DATA_SIZE_GB" || [ "$DATA_SIZE_GB" -lt 1 ]; then
            printf 'ERROR: DATA_SIZE_GB must be "auto" or integer >= 1 (got "%s")\n' "$DATA_SIZE_GB" >&2
            return 1
        fi
    fi

    case "$DATA_FS" in
        ext4|btrfs|none) ;;
        *)
            printf 'ERROR: Invalid DATA_FS="%s" (allowed: ext4, btrfs, none)\n' "$DATA_FS" >&2
            return 1
            ;;
    esac

    case "$DATA_MOUNTPOINT" in
        /*) ;;
        *)
            printf 'ERROR: DATA_MOUNTPOINT must be an absolute path (got "%s")\n' "$DATA_MOUNTPOINT" >&2
            return 1
            ;;
    esac
    case "$DATA_MOUNTPOINT" in
        *[!\ /a-zA-Z0-9._-]*|*" "*|*".."*)
            printf 'ERROR: DATA_MOUNTPOINT contains unsafe characters or ".." (got "%s")\n' "$DATA_MOUNTPOINT" >&2
            return 1
            ;;
    esac
    _norm_mp="$DATA_MOUNTPOINT"
    while [ "$_norm_mp" != "/" ]; do
        case "$_norm_mp" in
            */) _norm_mp="${_norm_mp%/}" ;;
            *)  break ;;
        esac
    done
    case "$_norm_mp" in
        /|/bin|/boot|/dev|/etc|/lib|/lib64|/opt|/proc|/root|/run|/sbin|/sys|/tmp|/usr|/var)
            printf 'ERROR: DATA_MOUNTPOINT="%s" is a forbidden system directory\n' "$DATA_MOUNTPOINT" >&2
            return 1
            ;;
    esac

    if [ "$OVERPROVISION_PCT" != "auto" ]; then
        if ! _wdmch_is_uint "$OVERPROVISION_PCT" || [ "$OVERPROVISION_PCT" -gt 80 ]; then
            printf 'ERROR: OVERPROVISION_PCT must be "auto" or integer 0..80 (got "%s")\n' "$OVERPROVISION_PCT" >&2
            return 1
        fi
    fi

    if ! _wdmch_is_uint "$OVERPROVISION_GB"; then
        printf 'ERROR: OVERPROVISION_GB must be an integer >= 0 (got "%s")\n' "$OVERPROVISION_GB" >&2
        return 1
    fi

    if ! _wdmch_is_uint "$HDD_SPINDOWN_MINUTES" || [ "$HDD_SPINDOWN_MINUTES" -gt 330 ]; then
        printf 'ERROR: HDD_SPINDOWN_MINUTES must be an integer 0..330 (got "%s")\n' "$HDD_SPINDOWN_MINUTES" >&2
        return 1
    fi

    for yna_var in SSD_BLKDISCARD ENABLE_FSTRIM_TIMER; do
        yna_val=""
        eval "yna_val=\$$yna_var"
        if ! _wdmch_is_yesno_auto "$yna_val"; then
            printf 'ERROR: %s must be "auto", "yes", or "no" (got "%s")\n' "$yna_var" "$yna_val" >&2
            return 1
        fi
    done

    for yn_var in \
        SSH_ALLOW_PASSWORD ENABLE_FIREWALL ENABLE_ZRAM \
        JOURNALD_VOLATILE ENABLE_WATCHDOG \
        INSTALL_KOPIA INSTALL_SMARTMONTOOLS INSTALL_WIREGUARD \
        INSTALL_NUT_CLIENT UNATTENDED_UPGRADES ENABLE_USB_AUTOMOUNT
    do
        yn_val=""
        eval "yn_val=\$$yn_var"
        if ! _wdmch_is_yesno "$yn_val"; then
            printf 'ERROR: %s must be "yes" or "no" (got "%s")\n' "$yn_var" "$yn_val" >&2
            return 1
        fi
    done

    # Hostname validation (RFC 1123 subset)
    case "$HOSTNAME" in
        ""|-*|*-|*[!a-zA-Z0-9-]*)
            printf 'ERROR: Invalid HOSTNAME="%s" (alphanumeric and hyphens only)\n' "$HOSTNAME" >&2
            return 1
            ;;
    esac

    # Timezone validation (safe IANA characters only; blocks shell injection)
    case "$TIMEZONE" in
        ""|/*|*".."*|*[!A-Za-z0-9_/+.-]*)
            printf 'ERROR: Invalid TIMEZONE="%s"\n' "$TIMEZONE" >&2
            return 1
            ;;
    esac

    # Relative SSH keys file path on USB stick
    case "$SSH_KEYS_FILE" in
        ""|/*|*".."*|*[!A-Za-z0-9._/-]*)
            printf 'ERROR: Invalid SSH_KEYS_FILE="%s" (must be a safe relative path)\n' "$SSH_KEYS_FILE" >&2
            return 1
            ;;
    esac

    case "$NET_MODE" in
        dhcp) ;;
        static)
            if ! _wdmch_is_ipv4_cidr "$STATIC_IP"; then
                printf 'ERROR: NET_MODE=static requires valid IPv4 STATIC_IP in CIDR format (e.g. 192.168.1.210/24; got "%s")\n' "$STATIC_IP" >&2
                return 1
            fi
            if ! _wdmch_is_ipv4 "$STATIC_GW"; then
                printf 'ERROR: NET_MODE=static requires valid IPv4 STATIC_GW (got "%s")\n' "$STATIC_GW" >&2
                return 1
            fi
            _dns_count=0
            for _dns_entry in $STATIC_DNS; do
                if ! _wdmch_is_ipv4 "$_dns_entry"; then
                    printf 'ERROR: Invalid IPv4 server in STATIC_DNS="%s"\n' "$STATIC_DNS" >&2
                    return 1
                fi
                _dns_count=$((_dns_count + 1))
            done
            if [ "$_dns_count" -eq 0 ]; then
                printf 'ERROR: NET_MODE=static requires at least one IPv4 server in STATIC_DNS\n' >&2
                return 1
            fi
            ;;
        *)
            printf 'ERROR: Invalid NET_MODE="%s" (allowed: dhcp, static)\n' "$NET_MODE" >&2
            return 1
            ;;
    esac

    if ! _wdmch_is_uint "$ZRAM_SIZE_MB" || [ "$ZRAM_SIZE_MB" -lt 64 ] || [ "$ZRAM_SIZE_MB" -gt 2048 ]; then
        printf 'ERROR: ZRAM_SIZE_MB must be 64..2048 (got "%s")\n' "$ZRAM_SIZE_MB" >&2
        return 1
    fi

    case "$ZRAM_ALGO" in
        lzo-rle|zstd|lz4) ;;
        *)
            printf 'ERROR: Invalid ZRAM_ALGO="%s" (allowed: lzo-rle, zstd, lz4)\n' "$ZRAM_ALGO" >&2
            return 1
            ;;
    esac

    case "$CPU_GOVERNOR" in
        schedutil|ondemand|powersave|performance) ;;
        *)
            printf 'ERROR: Invalid CPU_GOVERNOR="%s"\n' "$CPU_GOVERNOR" >&2
            return 1
            ;;
    esac

    case "$CONTAINER_RUNTIME" in
        docker|podman|none) ;;
        *)
            printf 'ERROR: Invalid CONTAINER_RUNTIME="%s" (allowed: docker, podman, none)\n' "$CONTAINER_RUNTIME" >&2
            return 1
            ;;
    esac

    case "$FILESHARING" in
        none|ksmbd|samba) ;;
        *)
            printf 'ERROR: Invalid FILESHARING="%s" (allowed: none, ksmbd, samba)\n' "$FILESHARING" >&2
            return 1
            ;;
    esac

    return 0
}

wdmch_config_write_firstboot() {
    out_file="$1"
    {
        printf '# Auto-generated by WDMCH installer — consumed once by wdmch-firstboot.\n'
        printf 'DISTRO=%s\n'                "$(_wdmch_sh_quote "$DISTRO")"
        printf 'DISK_TYPE=%s\n'             "$(_wdmch_sh_quote "$DISK_TYPE")"
        printf 'RESOLVED_DISK_TYPE=%s\n'    "$(_wdmch_sh_quote "${LAYOUT_DISK_TYPE:-ssd}")"
        printf 'HOSTNAME=%s\n'              "$(_wdmch_sh_quote "$HOSTNAME")"
        printf 'TIMEZONE=%s\n'              "$(_wdmch_sh_quote "$TIMEZONE")"
        printf 'ENABLE_FIREWALL=%s\n'       "$(_wdmch_sh_quote "$ENABLE_FIREWALL")"
        printf 'ENABLE_ZRAM=%s\n'           "$(_wdmch_sh_quote "$ENABLE_ZRAM")"
        printf 'ZRAM_SIZE_MB=%s\n'          "$(_wdmch_sh_quote "$ZRAM_SIZE_MB")"
        printf 'ZRAM_ALGO=%s\n'             "$(_wdmch_sh_quote "$ZRAM_ALGO")"
        printf 'CPU_GOVERNOR=%s\n'          "$(_wdmch_sh_quote "$CPU_GOVERNOR")"
        printf 'JOURNALD_VOLATILE=%s\n'     "$(_wdmch_sh_quote "$JOURNALD_VOLATILE")"
        printf 'ENABLE_FSTRIM_TIMER=%s\n'   "$(_wdmch_sh_quote "$ENABLE_FSTRIM_TIMER")"
        printf 'HDD_SPINDOWN_MINUTES=%s\n'  "$(_wdmch_sh_quote "$HDD_SPINDOWN_MINUTES")"
        printf 'ENABLE_WATCHDOG=%s\n'       "$(_wdmch_sh_quote "$ENABLE_WATCHDOG")"
        printf 'CONTAINER_RUNTIME=%s\n'     "$(_wdmch_sh_quote "$CONTAINER_RUNTIME")"
        printf 'FILESHARING=%s\n'           "$(_wdmch_sh_quote "$FILESHARING")"
        printf 'INSTALL_KOPIA=%s\n'         "$(_wdmch_sh_quote "$INSTALL_KOPIA")"
        printf 'INSTALL_SMARTMONTOOLS=%s\n' "$(_wdmch_sh_quote "$INSTALL_SMARTMONTOOLS")"
        printf 'INSTALL_WIREGUARD=%s\n'     "$(_wdmch_sh_quote "$INSTALL_WIREGUARD")"
        printf 'INSTALL_NUT_CLIENT=%s\n'    "$(_wdmch_sh_quote "$INSTALL_NUT_CLIENT")"
        printf 'UNATTENDED_UPGRADES=%s\n'   "$(_wdmch_sh_quote "$UNATTENDED_UPGRADES")"
        printf 'ENABLE_USB_AUTOMOUNT=%s\n'  "$(_wdmch_sh_quote "$ENABLE_USB_AUTOMOUNT")"
        printf 'DATA_FS=%s\n'               "$(_wdmch_sh_quote "$DATA_FS")"
        printf 'DATA_MOUNTPOINT=%s\n'       "$(_wdmch_sh_quote "$DATA_MOUNTPOINT")"
    } > "$out_file"
}
