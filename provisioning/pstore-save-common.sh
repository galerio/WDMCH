#!/bin/sh
# Shared installer for automatic pstore/ramoops crash log archiving
# (/usr/local/sbin/wdmch-pstore-save.sh).
# Sourced or executed by Debian and Alpine base-tuning.sh.
set -eu

wdmch_install_pstore_save_helper() {
    mkdir -p /usr/local/sbin

    cat > /usr/local/sbin/wdmch-pstore-save.sh <<'EOF'
#!/bin/sh
# Archive Linux pstore/ramoops crash logs to /var/log/wdmch-pstore/ on boot
# and clear /sys/fs/pstore so future kernel panics/watchdog resets are captured.
set -eu

PSTORE_DIR="${WDMCH_PSTORE_DIR:-/sys/fs/pstore}"
ARCHIVE_DIR="${WDMCH_PSTORE_DEST:-/var/log/wdmch-pstore}"
KEEP_MAX="${WDMCH_PSTORE_KEEP:-10}"
NO_MOUNT="${WDMCH_PSTORE_NO_MOUNT:-0}"

case "$KEEP_MAX" in
    ""|*[!0-9]*) KEEP_MAX=10 ;;
esac
[ "$KEEP_MAX" -ge 1 ] 2>/dev/null || KEEP_MAX=10

log_msg() {
    if command -v logger >/dev/null 2>&1; then
        logger -t wdmch-pstore "$*" || true
    fi
    printf '[wdmch-pstore] %s\n' "$*" >&2
}

if [ "$NO_MOUNT" != "1" ] && [ "$PSTORE_DIR" = "/sys/fs/pstore" ] && [ -d "$PSTORE_DIR" ]; then
    if ! awk '$2 == "/sys/fs/pstore" { found = 1 } END { exit !found }' /proc/mounts 2>/dev/null; then
        mount -t pstore pstore "$PSTORE_DIR" 2>/dev/null || true
    fi
fi

[ -d "$PSTORE_DIR" ] || exit 0

has_dmesg=0
has_any=0
for f in \
    "${PSTORE_DIR}"/dmesg-ramoops-* \
    "${PSTORE_DIR}"/console-ramoops-* \
    "${PSTORE_DIR}"/pmsg-ramoops-* \
    "${PSTORE_DIR}"/ftrace-ramoops-*
do
    [ -f "$f" ] || continue
    has_any=1
    case "$f" in
        */dmesg-ramoops-*) has_dmesg=1 ;;
    esac
done

# Zero-write fast path when no ramoops records exist
[ "$has_any" -eq 1 ] || exit 0

ts="${WDMCH_PSTORE_TIMESTAMP:-$(date -u '+%Y%m%dT%H%M%SZ')}"

if [ "$has_dmesg" -eq 1 ]; then
    crash_dir="${ARCHIVE_DIR}/${ts}"
    if [ -e "$crash_dir" ]; then
        crash_dir="${crash_dir}-$$"
    fi
    mkdir -p "$crash_dir"

    saved=0
    for f in \
        "${PSTORE_DIR}"/dmesg-ramoops-* \
        "${PSTORE_DIR}"/console-ramoops-* \
        "${PSTORE_DIR}"/pmsg-ramoops-* \
        "${PSTORE_DIR}"/ftrace-ramoops-*
    do
        [ -f "$f" ] || continue
        dest_file="${crash_dir}/$(basename -- "$f")"
        if cp -- "$f" "$dest_file" && [ -f "$dest_file" ]; then
            rm -f -- "$f" || log_msg "WARN: Failed to clear $f from pstore"
            saved=$((saved + 1))
        else
            log_msg "WARN: Failed to archive $f to $dest_file; keeping pstore entry"
        fi
    done

    if [ "$saved" -eq 0 ]; then
        rmdir "$crash_dir" 2>/dev/null || true
        exit 0
    fi

    log_msg "Archived ${saved} pstore crash file(s) to ${crash_dir}"

    # Retain only the newest KEEP_MAX crash directories (chronological UTC names; never touches last-console)
    dir_count=0
    for d in "${ARCHIVE_DIR}"/[0-9]*; do
        [ -d "$d" ] || continue
        dir_count=$((dir_count + 1))
    done

    if [ "$dir_count" -gt "$KEEP_MAX" ]; then
        to_remove=$((dir_count - KEEP_MAX))
        removed=0
        for d in "${ARCHIVE_DIR}"/[0-9]*; do
            [ -d "$d" ] || continue
            if [ "$removed" -ge "$to_remove" ]; then
                break
            fi
            rm -rf -- "$d"
            removed=$((removed + 1))
        done
    fi
else
    # Warm-boot / hardware-watchdog reset without dmesg-ramoops-*:
    # store in a single rotating last-console slot so routine reboots never evict real panic dumps.
    mkdir -p "$ARCHIVE_DIR"
    tmp_dir="${ARCHIVE_DIR}/.last-console.tmp.$$"
    rm -rf -- "$tmp_dir"
    mkdir -p "$tmp_dir"

    saved=0
    copied_list=""
    for f in \
        "${PSTORE_DIR}"/console-ramoops-* \
        "${PSTORE_DIR}"/pmsg-ramoops-* \
        "${PSTORE_DIR}"/ftrace-ramoops-*
    do
        [ -f "$f" ] || continue
        dest_file="${tmp_dir}/$(basename -- "$f")"
        if cp -- "$f" "$dest_file" && [ -f "$dest_file" ]; then
            copied_list="${copied_list}${f}
"
            saved=$((saved + 1))
        else
            log_msg "WARN: Failed to copy $f to $dest_file; keeping pstore entry"
        fi
    done

    if [ "$saved" -eq 0 ]; then
        rm -rf -- "$tmp_dir"
        exit 0
    fi

    printf '%s\n' "$ts" > "${tmp_dir}/captured-at.txt"
    rm -rf -- "${ARCHIVE_DIR}/last-console"
    mv -- "$tmp_dir" "${ARCHIVE_DIR}/last-console"

    old_ifs="$IFS"
    IFS='
'
    for f in $copied_list; do
        [ -n "$f" ] || continue
        rm -f -- "$f" || log_msg "WARN: Failed to clear $f from pstore"
    done
    IFS="$old_ifs"

    log_msg "Saved ${saved} warm-boot/watchdog pstore console file(s) to ${ARCHIVE_DIR}/last-console"
fi
EOF
    chmod 0755 /usr/local/sbin/wdmch-pstore-save.sh
}
