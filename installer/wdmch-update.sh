#!/bin/sh
# WDMCH Unified Boot & Kernel Updater (OTA via GitHub Releases + Offline USB + Rollback).
# POSIX /bin/sh compatible (works on Debian 13 dash/bash, Alpine 3.24 ash, and USB rescue BusyBox).
set -eu

WDMCH_UPDATE_VERSION="1.0.0"

MODE=""
SOURCE_ARG=""
ROLLBACK_ARG=""
PARSE_JSON_FILE=""

GITHUB_REPO="${WDMCH_GITHUB_REPO:-galerio/WDMCH}"
REPO_CLI_SET=0
KIT_TAG=""
TARGET_DEV=""
ROOT_DIR="/"
BACKUP_BASE=""
VERONA_BIN=""
INCLUDE_GOLD=0
DRY_RUN=0
ASSUME_YES=0
FORCE=0

TMP_WORK=""
USB_TMP_MNT=""
LOCK_ACTIVE=0

usage() {
    cat <<EOF
WDMCH Unified Boot & Kernel Updater v${WDMCH_UPDATE_VERSION}

Updates the Linux kernel (sata.uImage), Device Tree (rescue.sata.dtb), SATA boot
initrd (sataboot-rootfs.bin), and /lib/modules/<release> on your internal SATA
drive WITHOUT touching user files, configurations, or Docker/NAS data.

Usage:
  wdmch-update --check [options]
  wdmch-update --online [options]
  wdmch-update --from-usb [PATH|DEV] [options]
  wdmch-update --rollback [BACKUP_DIR] [options]
  wdmch-update --list-backups [options]
  wdmch-update --prune-modules [options]

Modes (choose one):
  --check                  Check GitHub Releases for a newer boot/kernel update
  --online                 Download, SHA-256 verify, and flash update from GitHub
  --from-usb [SRC]         Update offline from a USB stick, directory, .tar.xz
                           update bundle, or mounted path (auto-scans if omitted)
  --rollback [DIR]         Restore backed-up kernel/DTB/initrd (default: latest)
  --list-backups           List saved boot backups under <root>/var/backups/wdmch-boot
  --prune-modules          Remove obsolete /lib/modules/* directories while keeping
                           running, active, and latest-backup kernel modules

Options:
  --tag TAG                Target a specific GitHub release tag (e.g. v0.2.0)
  --repo OWNER/REPO        GitHub repository (default: ${GITHUB_REPO})
  --device DEV             Internal SATA disk (default: auto-detected from <root>)
  --root-dir DIR           Target OS root directory (default: /)
  --backup-dir DIR         Backup base directory (default: <root>/var/backups/wdmch-boot)
  --verona-bin PATH        Path to verona-tool binary (default: auto-detect)
  --include-gold           Also update on-disk GOLD rescue slots (0, 1, 2)
  --dry-run                Validate everything & simulate verona-tool; write NOTHING
  --yes                    Skip interactive YES confirmation prompt
  --force                  Proceed even if duplicate-label safety check warns
  -h, --help               Show this help
EOF
}

cleanup() {
    if [ -n "$USB_TMP_MNT" ]; then
        umount "$USB_TMP_MNT" >/dev/null 2>&1 || true
        rmdir "$USB_TMP_MNT" >/dev/null 2>&1 || true
    fi
    if [ -n "$TMP_WORK" ] && [ -d "$TMP_WORK" ]; then
        rm -rf "$TMP_WORK"
    fi
    # Keep flock lockfile on disk (unlinking an active flock file allows inode races)
}
trap cleanup EXIT

root_path() {
    rp_rel="${1#/}"
    if [ "$ROOT_DIR" = "/" ]; then
        printf '/%s' "$rp_rel"
    else
        printf '%s/%s' "${ROOT_DIR%/}" "$rp_rel"
    fi
}

log_info() {
    printf '[wdmch-update] %s\n' "$*"
}

log_warn() {
    printf '[wdmch-update] WARN: %s\n' "$*" >&2
}

log_err() {
    printf '[wdmch-update] ERROR: %s\n' "$*" >&2
}

# Strictly parse KEY=VALUE files without executing shell code.
read_kv_value() {
    kv_file="$1"
    kv_key="$2"
    [ -r "$kv_file" ] || return 1
    awk -v k="$kv_key" '
        {
            sub(/\r$/, "")
            if ($0 ~ /^[ \t]*($|#)/) next
            idx = index($0, "=")
            if (idx <= 0) next
            key = substr($0, 1, idx - 1)
            gsub(/^[ \t]+|[ \t]+$/, "", key)
            if (key != k) next
            val = substr($0, idx + 1)
            gsub(/^[ \t]+|[ \t]+$/, "", val)
            q = sprintf("%c", 39)
            if (val ~ /^".*"$/ || (length(val) >= 2 && substr(val, 1, 1) == q && substr(val, length(val), 1) == q)) {
                val = substr(val, 2, length(val) - 2)
            }
            print val
            found = 1
            exit 0
        }
        END { if (!found) exit 1 }
    ' "$kv_file"
}

load_optional_conf() {
    conf_file="$(root_path etc/wdmch-update.conf)"
    [ -r "$conf_file" ] || return 0
    cfg_repo="$(read_kv_value "$conf_file" "WDMCH_GITHUB_REPO" || true)"
    if [ -n "$cfg_repo" ] && [ "$REPO_CLI_SET" -eq 0 ] && [ -z "${WDMCH_GITHUB_REPO:-}" ]; then
        GITHUB_REPO="$cfg_repo"
    fi
}

# Pure POSIX awk parser for GitHub Releases API JSON (supports array or single object,
# pretty-printed or single-line minified). Prefers wdmch-boot-update-*.tar.xz, falls
# back to wdmch-usb-kit-*.zip. Prints 4 lines: tag, asset_name, asset_url, sums_url.
wdmch_parse_github_release_json() {
    json_file="$1"
    [ -r "$json_file" ] || {
        log_err "Release metadata file not readable: $json_file"
        return 1
    }
    awk '
    { buf = buf $0 "\n" }
    END {
        n = length(buf)
        in_str = 0
        esc = 0
        cur_str = ""
        cur_word = ""
        arr_depth = 0
        obj_depth = 0
        top_type = ""
        rel_obj_depth = 0
        in_rel = 0
        in_assets = 0
        assets_arr_depth = 0
        expect_rel_val = 0
        expect_asset_val = 0
        rel_key = ""
        asset_key = ""
        last_str = ""
        last_str_kind = ""

        tag = ""; draft = "false"
        boot_name = ""; boot_url = ""
        kit_name = ""; kit_url = ""
        sums_url = ""
        a_name = ""; a_url = ""

        for (i = 1; i <= n; i++) {
            c = substr(buf, i, 1)
            if (in_str) {
                if (esc) {
                    if (c == "n") cur_str = cur_str "\n"
                    else if (c == "t") cur_str = cur_str "\t"
                    else cur_str = cur_str c
                    esc = 0
                } else if (c == "\\") {
                    esc = 1
                } else if (c == "\"") {
                    in_str = 0
                    last_str = cur_str
                    last_str_kind = "str"
                    if (in_rel && !in_assets && obj_depth == rel_obj_depth && expect_rel_val) {
                        if (rel_key == "tag_name") tag = cur_str
                        expect_rel_val = 0
                    } else if (in_assets && obj_depth == rel_obj_depth + 1 && expect_asset_val) {
                        if (asset_key == "name") a_name = cur_str
                        else if (asset_key == "browser_download_url") a_url = cur_str
                        expect_asset_val = 0
                    }
                } else {
                    cur_str = cur_str c
                }
                continue
            }

            if (c == "\"") {
                cur_word = ""
                in_str = 1
                cur_str = ""
                continue
            }

            if (c ~ /[A-Za-z0-9_.+-]/) {
                cur_word = cur_word c
                continue
            }

            if (cur_word != "") {
                if (in_rel && !in_assets && obj_depth == rel_obj_depth && expect_rel_val) {
                    if (rel_key == "draft") draft = cur_word
                    expect_rel_val = 0
                } else if (in_assets && obj_depth == rel_obj_depth + 1 && expect_asset_val) {
                    expect_asset_val = 0
                }
                cur_word = ""
            }

            if (c == " " || c == "\t" || c == "\n" || c == "\r") continue

            if (c == "[") {
                if (top_type == "") top_type = "arr"
                arr_depth++
                if (in_rel && !in_assets && obj_depth == rel_obj_depth && expect_rel_val) {
                    if (rel_key == "assets") {
                        in_assets = 1
                        assets_arr_depth = arr_depth
                    }
                    expect_rel_val = 0
                }
                last_str_kind = ""
            } else if (c == "]") {
                if (in_assets && arr_depth == assets_arr_depth) {
                    in_assets = 0
                }
                arr_depth--
                last_str_kind = ""
            } else if (c == "{") {
                if (top_type == "") top_type = "obj"
                obj_depth++
                if (!in_rel && ((top_type == "arr" && arr_depth == 1 && obj_depth == 1) || (top_type == "obj" && obj_depth == 1))) {
                    in_rel = 1
                    rel_obj_depth = obj_depth
                    tag = ""; draft = "false"
                    boot_name = ""; boot_url = ""
                    kit_name = ""; kit_url = ""
                    sums_url = ""
                    expect_rel_val = 0
                } else if (in_assets && obj_depth == rel_obj_depth + 1) {
                    a_name = ""; a_url = ""
                    expect_asset_val = 0
                } else if (in_rel && !in_assets && obj_depth > rel_obj_depth && expect_rel_val) {
                    expect_rel_val = 0
                } else if (in_assets && obj_depth > rel_obj_depth + 1 && expect_asset_val) {
                    expect_asset_val = 0
                }
                last_str_kind = ""
            } else if (c == "}") {
                if (in_assets && obj_depth == rel_obj_depth + 1) {
                    if (a_name ~ /^wdmch-boot-update-.*\.tar\.xz$/ && boot_url == "") {
                        boot_name = a_name; boot_url = a_url
                    } else if (a_name ~ /^wdmch-usb-kit-.*\.zip$/ && kit_url == "") {
                        kit_name = a_name; kit_url = a_url
                    } else if (a_name == "SHA256SUMS" && sums_url == "") {
                        sums_url = a_url
                    }
                } else if (in_rel && obj_depth == rel_obj_depth) {
                    if (draft != "true" && tag != "") {
                        if (boot_url != "") {
                            print tag
                            print boot_name
                            print boot_url
                            print sums_url
                            found = 1
                            exit 0
                        } else if (kit_url != "") {
                            print tag
                            print kit_name
                            print kit_url
                            print sums_url
                            found = 1
                            exit 0
                        }
                    }
                    in_rel = 0
                    in_assets = 0
                }
                obj_depth--
                last_str_kind = ""
            } else if (c == ":") {
                if (last_str_kind == "str") {
                    if (in_rel && !in_assets && obj_depth == rel_obj_depth) {
                        rel_key = last_str
                        expect_rel_val = 1
                    } else if (in_assets && obj_depth == rel_obj_depth + 1) {
                        asset_key = last_str
                        expect_asset_val = 1
                    }
                }
                last_str_kind = ""
            } else if (c == ",") {
                if (in_rel && !in_assets && obj_depth == rel_obj_depth) expect_rel_val = 0
                if (in_assets && obj_depth == rel_obj_depth + 1) expect_asset_val = 0
                last_str_kind = ""
            }
        }
        if (!found) exit 1
    }
    ' "$json_file"
}

read_manifest_field() {
    mf_file="$1"
    mf_key="$2"
    [ -r "$mf_file" ] || return 0
    awk -v k="$mf_key" '
        {
            pat = "\"" k "\"[ \t]*:[ \t]*\"[^\"]*\""
            if (match($0, pat)) {
                s = substr($0, RSTART, RLENGTH)
                sub(/^[^:]*:[ \t]*"/, "", s)
                sub(/"$/, "", s)
                print s
                exit 0
            }
        }
    ' "$mf_file"
}

http_get() {
    hg_url="$1"
    hg_out="$2"
    hg_hdr="${3:-}"
    if command -v curl >/dev/null 2>&1; then
        if [ -n "$hg_hdr" ]; then
            curl -fsSL --retry 3 -H "$hg_hdr" -H "User-Agent: WDMCH-Updater" -o "$hg_out" "$hg_url"
        else
            curl -fL --retry 3 -H "User-Agent: WDMCH-Updater" -o "$hg_out" "$hg_url"
        fi
    elif command -v wget >/dev/null 2>&1; then
        if [ -n "$hg_hdr" ]; then
            wget -q --header="$hg_hdr" --header="User-Agent: WDMCH-Updater" -O "$hg_out" "$hg_url"
        else
            wget -q --header="User-Agent: WDMCH-Updater" -O "$hg_out" "$hg_url"
        fi
    else
        log_err "Neither curl nor wget is available for HTTP downloads."
        return 1
    fi
}

resolve_verona_bin() {
    if [ -n "$VERONA_BIN" ]; then
        [ -x "$VERONA_BIN" ] || {
            log_err "Specified --verona-bin is not executable: $VERONA_BIN"
            return 1
        }
        printf '%s' "$VERONA_BIN"
        return 0
    fi
    cand_root="$(root_path usr/local/sbin/verona-tool)"
    if [ -x "$cand_root" ]; then
        printf '%s' "$cand_root"
        return 0
    fi
    if [ -x "/usr/local/sbin/verona-tool" ]; then
        printf '%s' "/usr/local/sbin/verona-tool"
        return 0
    fi
    if command -v verona-tool >/dev/null 2>&1; then
        command -v verona-tool
        return 0
    fi
    log_err "verona-tool not found (expected /usr/local/sbin/verona-tool or --verona-bin)."
    return 1
}

is_usb_disk_name() {
    iud_name="$1"
    if [ -e "/sys/block/${iud_name}" ] && command -v readlink >/dev/null 2>&1; then
        iud_sys="$(readlink -f "/sys/block/${iud_name}" 2>/dev/null || true)"
        case "$iud_sys" in
            */usb*) return 0 ;;
        esac
    fi
    if command -v lsblk >/dev/null 2>&1; then
        iud_tran="$(lsblk -dn -o TRAN "/dev/${iud_name}" 2>/dev/null | tr -d '[:space:]' || true)"
        [ "$iud_tran" = "usb" ] && return 0
    fi
    return 1
}

wdmch_detect_internal_sata_disk() {
    det_src=""
    if [ -n "$TARGET_DEV" ]; then
        det_disk="$TARGET_DEV"
    else
        if command -v findmnt >/dev/null 2>&1; then
            det_src="$(findmnt -n -o SOURCE "$ROOT_DIR" 2>/dev/null || true)"
        fi
        if [ -z "$det_src" ] && [ -r /proc/mounts ]; then
            det_mp="${ROOT_DIR%/}"
            [ -n "$det_mp" ] || det_mp="/"
            det_src="$(awk -v m="$det_mp" '$2 == m && index($1, "/dev/") == 1 { print $1; exit }' /proc/mounts || true)"
        fi
        if [ -z "$det_src" ] && command -v blkid >/dev/null 2>&1; then
            for det_cand in $(blkid 2>/dev/null | sed -n '/LABEL="WDMCH_ROOT"/s/:.*//p'); do
                det_cbase="${det_cand##*/}"
                if [ -e "/sys/class/block/${det_cbase}/partition" ]; then
                    det_p="$(readlink -f "/sys/class/block/${det_cbase}/.." 2>/dev/null || true)"
                    det_p="${det_p##*/}"
                else
                    det_p="$det_cbase"
                fi
                if [ -n "$det_p" ] && ! is_usb_disk_name "$det_p"; then
                    det_src="$det_cand"
                    break
                fi
            done
        fi
        if [ -z "$det_src" ]; then
            log_err "Could not auto-detect internal SATA root disk for ${ROOT_DIR}. Pass --device /dev/sdX."
            return 1
        fi
        if command -v readlink >/dev/null 2>&1; then
            det_src="$(readlink -f "$det_src" 2>/dev/null || printf '%s' "$det_src")"
        fi
        det_base="${det_src##*/}"
        if [ -e "/sys/class/block/${det_base}/partition" ]; then
            det_parent="$(readlink -f "/sys/class/block/${det_base}/.." 2>/dev/null || true)"
            det_disk="/dev/${det_parent##*/}"
        else
            det_disk="/dev/${det_base}"
        fi
    fi

    if [ "${ALLOW_FILE_TARGET:-0}" = "1" ] && [ -f "$det_disk" ]; then
        if ! "$VERONA_TOOL" --platform monarch --device "$det_disk" --list >/dev/null 2>&1; then
            log_err "Target image ${det_disk} does not contain a valid Monarch VERONA FW_TABLE."
            return 1
        fi
        printf '%s' "$det_disk"
        return 0
    fi

    if [ ! -b "$det_disk" ]; then
        log_err "Target is not a block device: ${det_disk}"
        return 1
    fi

    det_bname="${det_disk##*/}"
    if [ -f "/sys/class/block/${det_bname}/partition" ]; then
        log_err "Target ${det_disk} is a partition, not a whole disk."
        return 1
    fi
    if [ -r "/sys/block/${det_bname}/removable" ]; then
        det_rem="$(tr -d '[:space:]' < "/sys/block/${det_bname}/removable" 2>/dev/null || echo 1)"
        if [ "$det_rem" != "0" ]; then
            log_err "SAFETY GUARD: Refusing removable device ${det_disk}!"
            return 1
        fi
    fi
    if is_usb_disk_name "$det_bname"; then
        log_err "SAFETY GUARD: Refusing USB-connected device ${det_disk}!"
        return 1
    fi
    if [ -r "/sys/block/${det_bname}/queue/logical_block_size" ]; then
        det_ss="$(tr -d '[:space:]' < "/sys/block/${det_bname}/queue/logical_block_size" 2>/dev/null || true)"
        if [ -n "$det_ss" ] && [ "$det_ss" != "512" ]; then
            log_err "Target ${det_disk} has unsupported logical sector size ${det_ss} (expected 512)."
            return 1
        fi
    fi

    if ! "$VERONA_TOOL" --platform monarch --device "$det_disk" --list >/dev/null 2>&1; then
        log_err "Target ${det_disk} does not contain a valid Monarch VERONA FW_TABLE."
        return 1
    fi

    printf '%s' "$det_disk"
}

# Preflight checks when external USB drives/sticks are attached or mounted.
wdmch_preflight_usb_mount_checks() {
    pf_target="$1"
    pf_target_base="${pf_target##*/}"

    # 1. Informational summary of mounted USB devices (never touched by --online)
    if [ -r /proc/mounts ]; then
        awk 'index($1, "/dev/") == 1 { print $1 " " $2 }' /proc/mounts | while IFS=' ' read -r mdev mpoint; do
            mb="${mdev##*/}"
            mparent="$mb"
            if [ -e "/sys/class/block/${mb}/partition" ] && command -v readlink >/dev/null 2>&1; then
                mparent="$(readlink -f "/sys/class/block/${mb}/.." 2>/dev/null || printf '%s' "$mb")"
                mparent="${mparent##*/}"
            fi
            if is_usb_disk_name "$mparent"; then
                log_info "Detected mounted USB storage ${mdev} at ${mpoint} (left untouched during update)."
                if [ -f "${mpoint}/sata.uImage" ]; then
                    log_warn "USB stick at ${mpoint} contains installer /sata.uImage — unplug it after rebooting or boot could enter USB rescue if Reset is held."
                fi
            fi
        done
    fi

    # 2. Duplicate LABEL=WDMCH_ROOT / WDMCH_DATA check on external devices
    pf_blkid_out=""
    if [ -n "${WDMCH_FAKE_BLKID_FILE:-}" ] && [ -r "$WDMCH_FAKE_BLKID_FILE" ]; then
        pf_blkid_out="$(cat "$WDMCH_FAKE_BLKID_FILE")"
    elif command -v blkid >/dev/null 2>&1; then
        pf_blkid_out="$(blkid 2>/dev/null || true)"
    fi

    if [ -n "$pf_blkid_out" ]; then
        pf_dup_devs="$(printf '%s\n' "$pf_blkid_out" | awk -v tb="$pf_target_base" '
            BEGIN { pre = (tb ~ /[0-9]$/ ? "^" tb "p[0-9]+$" : "^" tb "[0-9]+$") }
            /LABEL="(WDMCH_ROOT|WDMCH_DATA)"/ {
                dev = $1
                sub(/:$/, "", dev)
                base = dev
                sub(/^.*\//, "", base)
                if (!(base == tb || base ~ pre)) {
                    print dev
                }
            }
        ')"
        if [ -n "$pf_dup_devs" ]; then
            pf_list="$(printf '%s' "$pf_dup_devs" | tr '\n' ' ')"
            if [ "$FORCE" -eq 1 ]; then
                log_warn "External device(s) have duplicate WDMCH_ROOT/WDMCH_DATA labels (${pf_list}) — continuing because --force is set."
            else
                log_err "Duplicate WDMCH_ROOT/WDMCH_DATA label detected on external device(s): ${pf_list}"
                log_err "Relabel or unplug the external drive before rebooting (or pass --force to override)."
                return 1
            fi
        fi
    fi

    # 3. fstab missing-nofail check for non-internal persistent entries
    pf_fstab="$(root_path etc/fstab)"
    if [ -r "$pf_fstab" ]; then
        awk '
            /^[ \t]*($|#)/ { next }
            {
                spec=$1; mp=$2; fstype=$3; opts=$4
                if (fstype == "swap" || fstype == "tmpfs" || fstype == "proc" || fstype == "sysfs" || fstype == "devtmpfs" || fstype == "devpts") next
                if (spec == "LABEL=WDMCH_ROOT" || spec == "LABEL=WDMCH_DATA" || spec == "LABEL=WDMCH_SWAP") next
                if (mp == "/" || mp == "/tmp" || mp == "none") next
                if (("," opts ",") !~ /,nofail,/) {
                    printf "[wdmch-update] WARN: /etc/fstab entry \"%s -> %s\" lacks \"nofail\" — reboot may pause if that external drive is disconnected.\n", spec, mp > "/dev/stderr"
                }
            }
        ' "$pf_fstab"
    fi

    return 0
}

current_installed_release() {
    rel_file="$(root_path etc/wdmch-release)"
    if [ -r "$rel_file" ]; then
        val="$(read_kv_value "$rel_file" "WDMCH_KERNEL_RELEASE" || true)"
        if [ -n "$val" ]; then
            printf '%s' "$val"
            return 0
        fi
    fi
    printf '%s' "${WDMCH_FAKE_UNAME_R:-$(uname -r)}"
}

current_installed_kernel_tag() {
    rel_file="$(root_path etc/wdmch-release)"
    if [ -r "$rel_file" ]; then
        val="$(read_kv_value "$rel_file" "WDMCH_KERNEL_TAG" || true)"
        if [ -n "$val" ]; then
            printf '%s' "$val"
            return 0
        fi
    fi
    printf 'v%s' "$(current_installed_release)"
}

current_installed_verona_tag() {
    rel_file="$(root_path etc/wdmch-release)"
    if [ -r "$rel_file" ]; then
        val="$(read_kv_value "$rel_file" "WDMCH_VERONA_TAG" || true)"
        if [ -n "$val" ]; then
            printf '%s' "$val"
            return 0
        fi
    fi
    printf 'v1.0'
}

current_installed_tag() {
    rel_file="$(root_path etc/wdmch-release)"
    if [ -r "$rel_file" ]; then
        val="$(read_kv_value "$rel_file" "WDMCH_KIT_TAG" || true)"
        if [ -n "$val" ]; then
            printf '%s' "$val"
            return 0
        fi
        val="$(read_kv_value "$rel_file" "WDMCH_KERNEL_TAG" || true)"
        if [ -n "$val" ]; then
            printf '%s' "$val"
            return 0
        fi
    fi
    printf 'unknown'
}

fetch_release_info() {
    fr_meta="$1"
    if [ -n "$KIT_TAG" ]; then
        fr_api="https://api.github.com/repos/${GITHUB_REPO}/releases/tags/${KIT_TAG}"
    else
        fr_api="https://api.github.com/repos/${GITHUB_REPO}/releases?per_page=10"
    fi
    http_get "$fr_api" "$fr_meta" "Accept: application/vnd.github+json" || {
        log_err "Could not query GitHub Releases (${fr_api})."
        return 1
    }
    wdmch_parse_github_release_json "$fr_meta" || {
        log_err "No published release with a wdmch-boot-update-*.tar.xz or wdmch-usb-kit-*.zip asset found on ${GITHUB_REPO}."
        return 1
    }
}

make_temp_dir() {
    mt_base="$(root_path var/tmp)"
    if [ ! -d "$mt_base" ] || [ ! -w "$mt_base" ]; then
        mt_base="${TMPDIR:-/tmp}"
    fi
    mktemp -d "${mt_base%/}/wdmch-update.XXXXXX"
}

acquire_lock() {
    al_dir="$(root_path var/lock)"
    if [ ! -d "$al_dir" ] || [ ! -w "$al_dir" ]; then
        al_dir="${TMPDIR:-/tmp}"
    fi
    LOCK_FILE="${al_dir%/}/wdmch-update.lock"
    if command -v flock >/dev/null 2>&1; then
        exec 9>"$LOCK_FILE"
        if ! flock -n 9; then
            log_err "Another wdmch-update instance is currently running (${LOCK_FILE})."
            return 1
        fi
        LOCK_ACTIVE=1
    fi
    return 0
}

# Normalize any valid bundle directory (flat boot-update OR full usb-tree) into STAGE_DIR,
# verify SHA256SUMS + sizes + modules.tar.xz kernel version & phy-rtk-sata.ko.
prepare_stage_from_dir() {
    ps_src="$1"
    ps_stage="$2"

    mkdir -p "$ps_stage"

    if [ -s "${ps_src}/sata.uImage" ] && [ -s "${ps_src}/sataboot-rootfs.bin" ] && [ -s "${ps_src}/modules.tar.xz" ]; then
        # Flat boot-update layout
        ps_sums="${ps_src}/SHA256SUMS"
        if [ -s "$ps_sums" ]; then
            log_info "Verifying boot-update SHA256SUMS..."
            (cd "$ps_src" && sha256sum -c SHA256SUMS >/dev/null)
        else
            log_warn "No SHA256SUMS present in ${ps_src}; skipping checksum verification."
        fi
        cp -a "${ps_src}/sata.uImage" "${ps_stage}/sata.uImage"
        cp -a "${ps_src}/rescue.sata.dtb" "${ps_stage}/rescue.sata.dtb"
        cp -a "${ps_src}/sataboot-rootfs.bin" "${ps_stage}/sataboot-rootfs.bin"
        cp -a "${ps_src}/modules.tar.xz" "${ps_stage}/modules.tar.xz"
        [ -s "${ps_src}/rescue.root.sata.cpio.gz_pad.img" ] && cp -a "${ps_src}/rescue.root.sata.cpio.gz_pad.img" "${ps_stage}/rescue.root.sata.cpio.gz_pad.img"
        [ -s "${ps_src}/verona-tool" ] && cp -a "${ps_src}/verona-tool" "${ps_stage}/verona-tool"
        [ -s "${ps_src}/wdmch-update" ] && cp -a "${ps_src}/wdmch-update" "${ps_stage}/wdmch-update"
        [ -s "${ps_src}/manifest.json" ] && cp -a "${ps_src}/manifest.json" "${ps_stage}/manifest.json"
    elif [ -s "${ps_src}/sata.uImage" ] && [ -s "${ps_src}/payload/sataboot-rootfs.bin" ] && [ -s "${ps_src}/payload/modules.tar.xz" ]; then
        # Full usb-tree layout
        ps_sums="${ps_src}/SHA256SUMS"
        if [ -s "$ps_sums" ]; then
            log_info "Verifying USB kit SHA256SUMS..."
            (cd "$ps_src" && sha256sum -c SHA256SUMS >/dev/null)
        else
            log_warn "No SHA256SUMS present in ${ps_src}; skipping checksum verification."
        fi
        cp -a "${ps_src}/sata.uImage" "${ps_stage}/sata.uImage"
        cp -a "${ps_src}/rescue.sata.dtb" "${ps_stage}/rescue.sata.dtb"
        cp -a "${ps_src}/payload/sataboot-rootfs.bin" "${ps_stage}/sataboot-rootfs.bin"
        cp -a "${ps_src}/payload/modules.tar.xz" "${ps_stage}/modules.tar.xz"
        [ -s "${ps_src}/rescue.root.sata.cpio.gz_pad.img" ] && cp -a "${ps_src}/rescue.root.sata.cpio.gz_pad.img" "${ps_stage}/rescue.root.sata.cpio.gz_pad.img"
        [ -s "${ps_src}/payload/verona-tool" ] && cp -a "${ps_src}/payload/verona-tool" "${ps_stage}/verona-tool"
        [ -s "${ps_src}/payload/wdmch-update" ] && cp -a "${ps_src}/payload/wdmch-update" "${ps_stage}/wdmch-update"
        [ -s "${ps_src}/manifest.json" ] && cp -a "${ps_src}/manifest.json" "${ps_stage}/manifest.json"
    else
        log_err "Directory ${ps_src} does not contain a valid WDMCH boot update or USB kit."
        return 1
    fi

    for req_f in sata.uImage rescue.sata.dtb sataboot-rootfs.bin modules.tar.xz; do
        if [ ! -s "${ps_stage}/${req_f}" ]; then
            log_err "Missing or empty required boot artifact: ${req_f}"
            return 1
        fi
    done

    sb_bytes="$(wc -c < "${ps_stage}/sataboot-rootfs.bin" | tr -d '[:space:]')"
    if [ "$sb_bytes" -gt 4194304 ]; then
        log_err "sataboot-rootfs.bin (${sb_bytes} bytes) exceeds 4 MiB ceiling."
        return 1
    fi

    if [ "$INCLUDE_GOLD" -eq 1 ]; then
        if [ ! -s "${ps_stage}/rescue.root.sata.cpio.gz_pad.img" ]; then
            log_err "--include-gold requested, but rescue.root.sata.cpio.gz_pad.img is missing from update."
            return 1
        fi
        gold_bytes="$(wc -c < "${ps_stage}/rescue.root.sata.cpio.gz_pad.img" | tr -d '[:space:]')"
        if [ "$gold_bytes" -ne 4194304 ]; then
            log_err "rescue.root.sata.cpio.gz_pad.img is ${gold_bytes} bytes (must be exact 4194304)."
            return 1
        fi
    fi

    # Inspect modules.tar.xz for kernel release string & phy-rtk-sata.ko
    mod_list="$(tar -tJf "${ps_stage}/modules.tar.xz")" || {
        log_err "Failed to read modules.tar.xz archive."
        return 1
    }
    NEW_KERNEL_RELEASE="$(printf '%s\n' "$mod_list" | awk '
        {
            sub(/^\.\//, "")
            sub(/\/.*$/, "")
            if ($0 != "" && $0 != ".") { print $0; exit 0 }
        }
    ')"
    if [ -z "$NEW_KERNEL_RELEASE" ]; then
        log_err "Could not determine kernel release version from modules.tar.xz."
        return 1
    fi
    if ! printf '%s\n' "$mod_list" | grep -q 'phy-rtk-sata\.ko'; then
        log_err "modules.tar.xz for ${NEW_KERNEL_RELEASE} is missing phy-rtk-sata.ko (refusing unbootable kernel!)."
        return 1
    fi

    NEW_KERNEL_TAG="$(read_manifest_field "${ps_stage}/manifest.json" "kernel_tag")"
    NEW_KIT_TAG="$(read_manifest_field "${ps_stage}/manifest.json" "release_tag")"
    NEW_VERONA_TAG="$(read_manifest_field "${ps_stage}/manifest.json" "verona_tag")"
    [ -n "$NEW_KERNEL_TAG" ] || NEW_KERNEL_TAG="v${NEW_KERNEL_RELEASE}"
    [ -n "$NEW_KIT_TAG" ] || NEW_KIT_TAG="${KIT_TAG:-$NEW_KERNEL_TAG}"
    [ -n "$NEW_VERONA_TAG" ] || NEW_VERONA_TAG="v1.0"
    return 0
}

extract_archive_to_stage() {
    ea_archive="$1"
    ea_extract="$2"
    ea_stage="$3"

    mkdir -p "$ea_extract"
    ea_dir="$(dirname "$ea_archive")"
    ea_base="$(basename "$ea_archive")"

    if [ -s "${ea_dir}/${ea_base}.sha256" ]; then
        log_info "Verifying ${ea_base}.sha256..."
        (cd "$ea_dir" && sha256sum -c "${ea_base}.sha256" >/dev/null)
    elif [ -s "${ea_dir}/SHA256SUMS" ]; then
        ea_line="$(awk -v f="$ea_base" '$2 == f || $2 == "*" f { print; exit 0 }' "${ea_dir}/SHA256SUMS")"
        if [ -z "$ea_line" ]; then
            log_err "${ea_base} is missing from ${ea_dir}/SHA256SUMS (refusing unverified archive)."
            return 1
        fi
        log_info "Verifying ${ea_base} against SHA256SUMS..."
        (cd "$ea_dir" && printf '%s\n' "$ea_line" | sha256sum -c - >/dev/null)
    fi

    case "$ea_archive" in
        *.tar.xz|*.txz)
            tar -xJf "$ea_archive" -C "$ea_extract"
            ;;
        *.tar.gz|*.tgz)
            tar -xzf "$ea_archive" -C "$ea_extract"
            ;;
        *.zip)
            command -v unzip >/dev/null 2>&1 || {
                log_err "unzip is required to extract ${ea_base}."
                return 1
            }
            unzip -q "$ea_archive" -d "$ea_extract"
            ;;
        *)
            log_err "Unsupported archive format: ${ea_archive}"
            return 1
            ;;
    esac

    prepare_stage_from_dir "$ea_extract" "$ea_stage"
}

find_usb_update_source() {
    for cand_dir in /mnt/usb/* /media/* /mnt; do
        [ -d "$cand_dir" ] || continue
        for arc in "${cand_dir}"/wdmch-boot-update-*.tar.xz; do
            if [ -f "$arc" ]; then
                printf '%s' "$arc"
                return 0
            fi
        done
        if [ -s "${cand_dir}/sata.uImage" ] && [ -s "${cand_dir}/sataboot-rootfs.bin" ] && [ -s "${cand_dir}/modules.tar.xz" ]; then
            printf '%s' "$cand_dir"
            return 0
        fi
        if [ -s "${cand_dir}/sata.uImage" ] && [ -s "${cand_dir}/payload/sataboot-rootfs.bin" ] && [ -s "${cand_dir}/payload/modules.tar.xz" ]; then
            printf '%s' "$cand_dir"
            return 0
        fi
    done
    return 1
}

write_wdmch_release() {
    wr_rel_ver="$1"
    wr_ktag="$2"
    wr_kittag="$3"
    wr_vtag="$4"

    wr_file="$(root_path etc/wdmch-release)"
    wr_dir="$(dirname "$wr_file")"
    mkdir -p "$wr_dir"

    wr_distro="$(read_kv_value "$wr_file" "WDMCH_DISTRO" || true)"
    [ -n "$wr_distro" ] || wr_distro="unknown"
    wr_meta="$(read_kv_value "$wr_file" "WDMCH_BOOT_META_MODE" || true)"
    [ -n "$wr_meta" ] || wr_meta="clean-room"
    wr_now="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"

    wr_tmp="${wr_file}.tmp.$$"
    cat > "$wr_tmp" <<EOF
WDMCH_KERNEL_RELEASE="${wr_rel_ver}"
WDMCH_KERNEL_TAG="${wr_ktag}"
WDMCH_KIT_TAG="${wr_kittag}"
WDMCH_VERONA_TAG="${wr_vtag}"
WDMCH_DISTRO="${wr_distro}"
WDMCH_BOOT_META_MODE="${wr_meta}"
WDMCH_UPDATED_AT="${wr_now}"
EOF
    mv "$wr_tmp" "$wr_file"
}

perform_boot_flash() {
    pf_stage="$1"

    acquire_lock
    VERONA_TOOL="$(resolve_verona_bin)"
    TARGET_DISK="$(wdmch_detect_internal_sata_disk)"

    wdmch_preflight_usb_mount_checks "$TARGET_DISK"

    cur_rel="$(current_installed_release)"
    cur_ktag="$(current_installed_kernel_tag)"
    cur_tag="$(current_installed_tag)"
    cur_vtag="$(current_installed_verona_tag)"
    running_rel="${WDMCH_FAKE_UNAME_R:-$(uname -r)}"

    printf '\n'
    printf '============================================================\n'
    printf '  WDMCH Boot & Kernel Update Plan\n'
    printf '============================================================\n'
    printf '  Target SATA disk   : %s\n' "$TARGET_DISK"
    printf '  Target rootfs      : %s\n' "$ROOT_DIR"
    printf '  Running kernel     : %s\n' "$running_rel"
    printf '  Current release    : %s (%s)\n' "$cur_rel" "$cur_tag"
    printf '  New kernel release : %s (%s / kit %s)\n' "$NEW_KERNEL_RELEASE" "$NEW_KERNEL_TAG" "$NEW_KIT_TAG"
    printf '  Update GOLD slots  : %s\n' "$([ "$INCLUDE_GOLD" -eq 1 ] && printf 'yes (0,1,2)' || printf 'no (emergency GOLD preserved)')"
    printf '  Backup destination : %s\n' "$BACKUP_BASE"
    printf '============================================================\n'

    log_info "Running verona-tool --dry-run verification..."
    if [ "$INCLUDE_GOLD" -eq 1 ]; then
        "$VERONA_TOOL" --platform monarch --device "$TARGET_DISK" --dry-run \
            --write --kernel="${pf_stage}/sata.uImage" \
            --write --rootfs="${pf_stage}/sataboot-rootfs.bin" \
            --write --dtb="${pf_stage}/rescue.sata.dtb" \
            --write "0:${pf_stage}/sata.uImage" \
            --write "1:${pf_stage}/rescue.sata.dtb" \
            --write "2:${pf_stage}/rescue.root.sata.cpio.gz_pad.img"
    else
        "$VERONA_TOOL" --platform monarch --device "$TARGET_DISK" --dry-run \
            --write --kernel="${pf_stage}/sata.uImage" \
            --write --rootfs="${pf_stage}/sataboot-rootfs.bin" \
            --write --dtb="${pf_stage}/rescue.sata.dtb"
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
        printf '[DRY-RUN] Validation & verona-tool simulation passed. Nothing was written.\n'
        return 0
    fi

    if [ "$ASSUME_YES" -ne 1 ]; then
        printf 'Proceed with backing up and flashing boot slots on %s? Type YES to continue: ' "$TARGET_DISK"
        IFS= read -r reply
        if [ "$reply" != "YES" ]; then
            printf 'Aborted by user.\n'
            exit 1
        fi
    fi

    # 1. Automatic backup of current FW_TABLE + active kernel/dtb/initrd slots
    ts="$(date -u '+%Y%m%dT%H%M%SZ')"
    bdir="${BACKUP_BASE}/${ts}"
    mkdir -p "$bdir"
    log_info "Backing up current FW_TABLE and active boot slots to ${bdir}..."
    "$VERONA_TOOL" --platform monarch --device "$TARGET_DISK" \
        --backup="${bdir}/fwtable.img" \
        --read "5:${bdir}/sata.uImage" \
        --read "7:${bdir}/rescue.sata.dtb" \
        --read "9:${bdir}/sataboot-rootfs.bin"

    cat > "${bdir}/meta.env" <<EOF
BACKUP_KERNEL_RELEASE="${cur_rel}"
BACKUP_KERNEL_TAG="${cur_ktag}"
BACKUP_KIT_TAG="${cur_tag}"
BACKUP_VERONA_TAG="${cur_vtag}"
BACKUP_TIMESTAMP="${ts}"
TARGET_DEV="${TARGET_DISK}"
EOF
    ln -sfn "$ts" "${BACKUP_BASE}/latest"

    # 2. Deploy new /lib/modules/<release> WITHOUT deleting currently running modules
    mods_root="$(root_path lib/modules)"
    mkdir -p "$mods_root"
    log_info "Deploying kernel modules for ${NEW_KERNEL_RELEASE} into ${mods_root} (preserving ${running_rel})..."
    tar -xJf "${pf_stage}/modules.tar.xz" -C "$mods_root"
    if [ ! -s "${mods_root}/${NEW_KERNEL_RELEASE}/modules.dep" ] && command -v depmod >/dev/null 2>&1; then
        if [ "$ROOT_DIR" = "/" ]; then
            depmod -a "$NEW_KERNEL_RELEASE" >/dev/null 2>&1 || true
        else
            depmod -a -b "$ROOT_DIR" "$NEW_KERNEL_RELEASE" >/dev/null 2>&1 || true
        fi
    fi

    # 3. Refresh verona-tool / wdmch-update on target OS if bundled
    sbin_dir="$(root_path usr/local/sbin)"
    mkdir -p "$sbin_dir"
    if [ -s "${pf_stage}/verona-tool" ]; then
        cp "${pf_stage}/verona-tool" "${sbin_dir}/verona-tool.tmp.$$"
        chmod 0755 "${sbin_dir}/verona-tool.tmp.$$"
        mv "${sbin_dir}/verona-tool.tmp.$$" "${sbin_dir}/verona-tool"
    fi
    if [ -s "${pf_stage}/wdmch-update" ]; then
        cp "${pf_stage}/wdmch-update" "${sbin_dir}/wdmch-update.tmp.$$"
        chmod 0755 "${sbin_dir}/wdmch-update.tmp.$$"
        mv "${sbin_dir}/wdmch-update.tmp.$$" "${sbin_dir}/wdmch-update"
    fi

    # 4. Flash active & backup SATA boot slots via verona-tool (with read-back verification)
    log_info "Flashing SATA boot slots on ${TARGET_DISK} via verona-tool..."
    if [ "$INCLUDE_GOLD" -eq 1 ]; then
        "$VERONA_TOOL" --platform monarch --device "$TARGET_DISK" \
            --write --kernel="${pf_stage}/sata.uImage" \
            --write --rootfs="${pf_stage}/sataboot-rootfs.bin" \
            --write --dtb="${pf_stage}/rescue.sata.dtb" \
            --write "0:${pf_stage}/sata.uImage" \
            --write "1:${pf_stage}/rescue.sata.dtb" \
            --write "2:${pf_stage}/rescue.root.sata.cpio.gz_pad.img"
    else
        "$VERONA_TOOL" --platform monarch --device "$TARGET_DISK" \
            --write --kernel="${pf_stage}/sata.uImage" \
            --write --rootfs="${pf_stage}/sataboot-rootfs.bin" \
            --write --dtb="${pf_stage}/rescue.sata.dtb"
    fi

    write_wdmch_release "$NEW_KERNEL_RELEASE" "$NEW_KERNEL_TAG" "$NEW_KIT_TAG" "$NEW_VERONA_TAG"
    sync

    printf '\n============================================================\n'
    printf '  BOOT UPDATE COMPLETED SUCCESSFULLY!\n'
    printf '============================================================\n'
    printf '  Updated release : %s (%s)\n' "$NEW_KERNEL_RELEASE" "$NEW_KIT_TAG"
    printf '  Backup saved at : %s\n' "$bdir"
    printf '  Next steps:\n'
    printf '    1. Run "reboot" (NOT "reboot -f") so mounted USB drives sync & unmount cleanly.\n'
    printf '    2. Verify after boot: uname -r\n'
    printf '    3. Rollback anytime if needed: wdmch-update --rollback\n'
    printf '============================================================\n'
}

cmd_check() {
    TMP_WORK="$(make_temp_dir)"
    meta_json="${TMP_WORK}/releases.json"
    parsed="$(fetch_release_info "$meta_json")"
    rel_tag="$(printf '%s\n' "$parsed" | sed -n '1p')"
    asset_name="$(printf '%s\n' "$parsed" | sed -n '2p')"
    asset_url="$(printf '%s\n' "$parsed" | sed -n '3p')"

    cur_rel="$(current_installed_release)"
    cur_tag="$(current_installed_tag)"

    printf 'Repository         : %s\n' "$GITHUB_REPO"
    printf 'Current release    : %s (tag: %s)\n' "$cur_rel" "$cur_tag"
    printf 'Latest remote tag  : %s\n' "$rel_tag"
    printf 'Remote asset       : %s\n' "$asset_name"
    printf 'Download URL       : %s\n' "$asset_url"
    if [ "$cur_tag" = "$rel_tag" ]; then
        printf 'Status             : Up to date.\n'
    else
        printf 'Status             : Update available (run: wdmch-update --online%s).\n' "$([ -n "$KIT_TAG" ] && printf ' --tag %s' "$KIT_TAG" || true)"
    fi
}

cmd_online() {
    TMP_WORK="$(make_temp_dir)"
    meta_json="${TMP_WORK}/releases.json"
    parsed="$(fetch_release_info "$meta_json")"
    rel_tag="$(printf '%s\n' "$parsed" | sed -n '1p')"
    asset_name="$(printf '%s\n' "$parsed" | sed -n '2p')"
    asset_url="$(printf '%s\n' "$parsed" | sed -n '3p')"
    sums_url="$(printf '%s\n' "$parsed" | sed -n '4p')"

    [ -n "$KIT_TAG" ] || KIT_TAG="$rel_tag"

    log_info "Downloading ${asset_name} (${rel_tag}) from ${GITHUB_REPO}..."
    dl_dir="${TMP_WORK}/dl"
    mkdir -p "$dl_dir"
    http_get "$asset_url" "${dl_dir}/${asset_name}"
    if [ -n "$sums_url" ]; then
        http_get "$sums_url" "${dl_dir}/SHA256SUMS"
    fi

    extract_archive_to_stage "${dl_dir}/${asset_name}" "${TMP_WORK}/extract" "${TMP_WORK}/stage"
    perform_boot_flash "${TMP_WORK}/stage"
}

cmd_from_usb() {
    TMP_WORK="$(make_temp_dir)"
    src="$SOURCE_ARG"

    if [ -z "$src" ]; then
        src="$(find_usb_update_source || true)"
        if [ -z "$src" ]; then
            log_err "No WDMCH boot update bundle found under /mnt/usb/*, /media/*, or /mnt. Pass a path or device explicitly."
            return 1
        fi
        log_info "Auto-detected offline update source: ${src}"
    fi

    if [ -b "$src" ]; then
        USB_TMP_MNT="$(mktemp -d "${TMP_WORK}/usb-mnt.XXXXXX")"
        log_info "Mounting ${src} read-only at ${USB_TMP_MNT}..."
        mount -o ro "$src" "$USB_TMP_MNT"
        src="$USB_TMP_MNT"
    fi

    if [ -f "$src" ]; then
        extract_archive_to_stage "$src" "${TMP_WORK}/extract" "${TMP_WORK}/stage"
    elif [ -d "$src" ]; then
        found_arc=""
        for cand_arc in "${src}"/wdmch-boot-update-*.tar.xz; do
            if [ -f "$cand_arc" ]; then
                found_arc="$cand_arc"
                break
            fi
        done
        if [ -n "$found_arc" ]; then
            log_info "Found update archive in directory: ${found_arc}"
            extract_archive_to_stage "$found_arc" "${TMP_WORK}/extract" "${TMP_WORK}/stage"
        else
            prepare_stage_from_dir "$src" "${TMP_WORK}/stage"
        fi
    else
        log_err "Update source not found: ${src}"
        return 1
    fi

    perform_boot_flash "${TMP_WORK}/stage"
}

cmd_rollback() {
    acquire_lock
    VERONA_TOOL="$(resolve_verona_bin)"
    TARGET_DISK="$(wdmch_detect_internal_sata_disk)"

    rb_dir="$ROLLBACK_ARG"
    if [ -z "$rb_dir" ]; then
        rb_dir="${BACKUP_BASE}/latest"
    fi
    if [ -L "$rb_dir" ]; then
        rb_target="$(readlink -f "$rb_dir" 2>/dev/null || true)"
        [ -n "$rb_target" ] && rb_dir="$rb_target"
    fi
    if [ ! -d "$rb_dir" ]; then
        log_err "Backup directory not found: ${rb_dir}"
        return 1
    fi

    for req_f in fwtable.img sata.uImage rescue.sata.dtb sataboot-rootfs.bin meta.env; do
        if [ ! -s "${rb_dir}/${req_f}" ]; then
            log_err "Backup ${rb_dir} is incomplete (missing ${req_f})."
            return 1
        fi
    done

    rb_rel="$(read_kv_value "${rb_dir}/meta.env" "BACKUP_KERNEL_RELEASE" || true)"
    rb_tag="$(read_kv_value "${rb_dir}/meta.env" "BACKUP_KERNEL_TAG" || true)"
    rb_kit="$(read_kv_value "${rb_dir}/meta.env" "BACKUP_KIT_TAG" || true)"
    rb_verona="$(read_kv_value "${rb_dir}/meta.env" "BACKUP_VERONA_TAG" || true)"
    [ -n "$rb_rel" ] || {
        log_err "Backup metadata missing BACKUP_KERNEL_RELEASE in ${rb_dir}/meta.env"
        return 1
    }

    mods_dir="$(root_path "lib/modules/${rb_rel}")"
    if [ ! -d "$mods_dir" ]; then
        log_err "Refusing rollback: /lib/modules/${rb_rel} does not exist under ${ROOT_DIR} (would leave system without storage/PMIC modules!)."
        return 1
    fi

    log_info "Running verona-tool --dry-run for rollback to ${rb_rel} (${rb_dir})..."
    "$VERONA_TOOL" --platform monarch --device "$TARGET_DISK" --dry-run \
        --write --kernel="${rb_dir}/sata.uImage" \
        --write --rootfs="${rb_dir}/sataboot-rootfs.bin" \
        --write --dtb="${rb_dir}/rescue.sata.dtb"

    if [ "$DRY_RUN" -eq 1 ]; then
        printf '[DRY-RUN] Rollback simulation to %s (%s) passed. Nothing was written.\n' "$rb_rel" "$rb_dir"
        return 0
    fi

    if [ "$ASSUME_YES" -ne 1 ]; then
        printf 'Rollback SATA boot slots on %s to %s (%s)? Type YES to continue: ' "$TARGET_DISK" "$rb_rel" "$rb_dir"
        IFS= read -r reply
        if [ "$reply" != "YES" ]; then
            printf 'Aborted by user.\n'
            exit 1
        fi
    fi

    "$VERONA_TOOL" --platform monarch --device "$TARGET_DISK" \
        --write --kernel="${rb_dir}/sata.uImage" \
        --write --rootfs="${rb_dir}/sataboot-rootfs.bin" \
        --write --dtb="${rb_dir}/rescue.sata.dtb"

    write_wdmch_release "$rb_rel" "${rb_tag:-$rb_rel}" "${rb_kit:-$rb_tag}" "${rb_verona:-v1.0}"
    sync
    log_info "Rollback to ${rb_rel} completed. Run 'reboot' to boot the restored kernel."
}

cmd_list_backups() {
    if [ ! -d "$BACKUP_BASE" ]; then
        printf 'No backups found (%s does not exist).\n' "$BACKUP_BASE"
        return 0
    fi
    latest_target=""
    if [ -L "${BACKUP_BASE}/latest" ]; then
        latest_target="$(readlink "${BACKUP_BASE}/latest" 2>/dev/null || true)"
    fi
    found_any=0
    for d in "${BACKUP_BASE}"/*; do
        [ -d "$d" ] || continue
        [ -L "$d" ] && continue
        bname="$(basename "$d")"
        rel="$(read_kv_value "${d}/meta.env" "BACKUP_KERNEL_RELEASE" || printf 'unknown')"
        tag="$(read_kv_value "${d}/meta.env" "BACKUP_KIT_TAG" || printf 'unknown')"
        mark=""
        [ "$bname" = "$latest_target" ] && mark=" (latest)"
        printf '%s%s  kernel=%s  tag=%s\n' "$bname" "$mark" "$rel" "$tag"
        found_any=1
    done
    if [ "$found_any" -eq 0 ]; then
        printf 'No backups found in %s.\n' "$BACKUP_BASE"
    fi
}

cmd_prune_modules() {
    mods_root="$(root_path lib/modules)"
    if [ ! -d "$mods_root" ]; then
        printf 'No modules directory found at %s.\n' "$mods_root"
        return 0
    fi

    keep_running="${WDMCH_FAKE_UNAME_R:-$(uname -r)}"
    keep_active="$(current_installed_release)"
    keep_backup=""
    if [ -r "${BACKUP_BASE}/latest/meta.env" ]; then
        keep_backup="$(read_kv_value "${BACKUP_BASE}/latest/meta.env" "BACKUP_KERNEL_RELEASE" || true)"
    fi

    log_info "Protected kernel module trees: running=${keep_running}, active=${keep_active}, backup=${keep_backup:-none}"
    removed=0
    for mdir in "${mods_root}"/*; do
        [ -d "$mdir" ] || continue
        mver="$(basename "$mdir")"
        if [ "$mver" = "$keep_running" ] || [ "$mver" = "$keep_active" ] || { [ -n "$keep_backup" ] && [ "$mver" = "$keep_backup" ]; }; then
            printf '  KEEP   : %s\n' "$mdir"
            continue
        fi
        if [ "$DRY_RUN" -eq 1 ]; then
            printf '  PRUNE  : %s (dry-run, not removed)\n' "$mdir"
        else
            printf '  PRUNE  : %s\n' "$mdir"
            rm -rf "$mdir"
        fi
        removed=$((removed + 1))
    done
    if [ "$removed" -eq 0 ]; then
        log_info "No obsolete module directories to prune."
    fi
}

set_mode() {
    if [ -n "$MODE" ]; then
        log_err "Specify only one action mode (--check, --online, --from-usb, --rollback, --list-backups, --prune-modules)."
        exit 1
    fi
    MODE="$1"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --check)
            set_mode "check"
            shift
            ;;
        --online)
            set_mode "online"
            shift
            ;;
        --from-usb)
            set_mode "from-usb"
            if [ $# -ge 2 ]; then
                case "$2" in
                    -*) ;;
                    *) SOURCE_ARG="$2"; shift ;;
                esac
            fi
            shift
            ;;
        --rollback)
            set_mode "rollback"
            if [ $# -ge 2 ]; then
                case "$2" in
                    -*) ;;
                    *) ROLLBACK_ARG="$2"; shift ;;
                esac
            fi
            shift
            ;;
        --list-backups)
            set_mode "list-backups"
            shift
            ;;
        --prune-modules)
            set_mode "prune-modules"
            shift
            ;;
        --parse-release-json)
            set_mode "parse-json"
            PARSE_JSON_FILE="${2:-}"
            [ -n "$PARSE_JSON_FILE" ] || { log_err "--parse-release-json requires a file"; exit 1; }
            shift 2
            ;;
        --tag)
            KIT_TAG="${2:-}"
            [ -n "$KIT_TAG" ] || { log_err "--tag requires a value"; exit 1; }
            shift 2
            ;;
        --repo)
            GITHUB_REPO="${2:-}"
            [ -n "$GITHUB_REPO" ] || { log_err "--repo requires OWNER/REPO"; exit 1; }
            REPO_CLI_SET=1
            shift 2
            ;;
        --device)
            TARGET_DEV="${2:-}"
            [ -n "$TARGET_DEV" ] || { log_err "--device requires a path"; exit 1; }
            shift 2
            ;;
        --root-dir)
            ROOT_DIR="${2:-}"
            [ -n "$ROOT_DIR" ] || { log_err "--root-dir requires a directory"; exit 1; }
            shift 2
            ;;
        --backup-dir)
            BACKUP_BASE="${2:-}"
            [ -n "$BACKUP_BASE" ] || { log_err "--backup-dir requires a directory"; exit 1; }
            shift 2
            ;;
        --verona-bin)
            VERONA_BIN="${2:-}"
            [ -n "$VERONA_BIN" ] || { log_err "--verona-bin requires a path"; exit 1; }
            shift 2
            ;;
        --include-gold)
            INCLUDE_GOLD=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --yes)
            ASSUME_YES=1
            shift
            ;;
        --force)
            FORCE=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            log_err "Unknown option: $1"
            usage >&2
            exit 1
            ;;
    esac
done

[ -n "$MODE" ] || { usage >&2; exit 1; }

if [ "$ROOT_DIR" != "/" ]; then
    ROOT_DIR="${ROOT_DIR%/}"
    [ -n "$ROOT_DIR" ] || ROOT_DIR="/"
fi
[ -n "$BACKUP_BASE" ] || BACKUP_BASE="$(root_path var/backups/wdmch-boot)"

load_optional_conf

case "$MODE" in
    check)         cmd_check ;;
    online)        cmd_online ;;
    from-usb)      cmd_from_usb ;;
    rollback)      cmd_rollback ;;
    list-backups)  cmd_list_backups ;;
    prune-modules) cmd_prune_modules ;;
    parse-json)    wdmch_parse_github_release_json "$PARSE_JSON_FILE" ;;
esac
