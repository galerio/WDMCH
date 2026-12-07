#!/usr/bin/env bash
# Automated test suite for Phase 1 fixes:
#   - FIX-01: ZRAM_ALGO runtime fallback in Debian/Alpine base-tuning.sh
#   - BOOT-03: pstore/ramoops crash log archiver (pstore-save-common.sh)
#   - OS-01: Native systemd watchdog on Debian + BusyBox OpenRC on Alpine
#   - FIX-02: verona-tool static ELF check & Alpine musl guard
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

PASS=0
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
ok()   { PASS=$((PASS + 1)); printf '  PASS: %s\n' "$1"; }

find_python() {
    local cand
    for cand in python3 python; do
        if "$cand" --version >/dev/null 2>&1; then
            printf '%s' "$cand"
            return 0
        fi
    done
    fail "Python 3 is required for synthetic ELF tests"
}

PYTHON_BIN="$(find_python)"

printf '[test-phase1-fixes] Running tests...\n'

# ---------------------------------------------------------------------------
# 1. FIX-01: ZRAM_ALGO runtime detection & fallback (Debian & Alpine)
# ---------------------------------------------------------------------------
DEB_TUNING="${REPO_ROOT}/provisioning/debian/base-tuning.sh"
ALP_TUNING="${REPO_ROOT}/provisioning/alpine/base-tuning.sh"
sh -n "$DEB_TUNING"
sh -n "$ALP_TUNING"

COMP_STOCK="${TMP_DIR}/comp_stock"
printf '[lzo-rle] lzo\n' > "$COMP_STOCK"
COMP_CUSTOM="${TMP_DIR}/comp_custom"
printf 'lzo [lzo-rle] lz4 zstd\n' > "$COMP_CUSTOM"
COMP_ONLY_LZO="${TMP_DIR}/comp_only_lzo"
printf '[lzo] deflate\n' > "$COMP_ONLY_LZO"

for script in "$DEB_TUNING" "$ALP_TUNING"; do
    WDMCH_BASE_TUNING_LIB_ONLY=1 sh -eu -c '
        . "$1"
        stock="$2"
        custom="$3"
        only_lzo="$4"
        missing="$5"

        err_file="${stock}.err"

        res="$(resolve_zram_algo "lzo-rle" "$stock" 2>"$err_file")"
        [ "$res" = "lzo-rle" ] || { echo "Expected lzo-rle, got $res"; exit 1; }
        [ ! -s "$err_file" ] || { echo "Unexpected warning for supported lzo-rle"; exit 1; }

        res="$(resolve_zram_algo "zstd" "$stock" 2>"$err_file")"
        [ "$res" = "lzo-rle" ] || { echo "Expected fallback to lzo-rle, got $res"; exit 1; }
        grep -q "WARN: ZRAM_ALGO=zstd is not supported" "$err_file" || { echo "Missing fallback warning for zstd"; exit 1; }

        res="$(resolve_zram_algo "lz4" "$stock" 2>"$err_file")"
        [ "$res" = "lzo-rle" ] || { echo "Expected fallback to lzo-rle for lz4, got $res"; exit 1; }
        grep -q "WARN: ZRAM_ALGO=lz4 is not supported" "$err_file" || { echo "Missing fallback warning for lz4"; exit 1; }

        res="$(resolve_zram_algo "zstd" "$custom" 2>"$err_file")"
        [ "$res" = "zstd" ] || { echo "Expected zstd on custom kernel, got $res"; exit 1; }
        [ ! -s "$err_file" ] || { echo "Unexpected warning when zstd is supported"; exit 1; }

        res="$(resolve_zram_algo "zstd" "$only_lzo" 2>"$err_file")"
        [ "$res" = "lzo" ] || { echo "Expected fallback to first available lzo, got $res"; exit 1; }
        grep -q "falling back to lzo" "$err_file" || { echo "Missing lzo fallback log"; exit 1; }

        res="$(resolve_zram_algo "zstd" "$missing" 2>"$err_file")"
        [ "$res" = "zstd" ] || { echo "Expected passthrough when sysfs missing, got $res"; exit 1; }
    ' sh "$script" "$COMP_STOCK" "$COMP_CUSTOM" "$COMP_ONLY_LZO" "${TMP_DIR}/nonexistent-comp"
done
ok "FIX-01: Debian and Alpine resolve_zram_algo handles stock fallback, custom kernels, and missing sysfs"
grep -q '10-wdmch-builtin-zram.conf' "$DEB_TUNING" || fail "Debian base-tuning.sh missing builtin zram drop-in"
grep -q '/sys/block/zram0/reset' "$DEB_TUNING" || fail "Debian base-tuning.sh missing sysfs zram0/reset"
grep -q 'systemctl restart zramswap.service' "$DEB_TUNING" || fail "Debian base-tuning.sh must restart zramswap.service immediately"
grep -q 'systemctl disable zramswap.service' "$DEB_TUNING" || fail "Debian base-tuning.sh missing ENABLE_ZRAM=no disable branch"
grep -q 'unload_on_stop=no' "$ALP_TUNING" || fail "Alpine base-tuning.sh must set unload_on_stop=no for builtin zram"
grep -q 'rc-update del zram-init boot' "$ALP_TUNING" || fail "Alpine base-tuning.sh missing ENABLE_ZRAM=no disable branch"
ok "FIX-01b: Debian builtin zram drop-in, immediate restart, ENABLE_ZRAM=no, and Alpine unload_on_stop=no verified"

# ---------------------------------------------------------------------------
# 2. BOOT-03: pstore / ramoops crash log archiver
# ---------------------------------------------------------------------------
PSTORE_COMMON="${REPO_ROOT}/provisioning/pstore-save-common.sh"
sh -n "$PSTORE_COMMON"

PSTORE_SCRIPT="${TMP_DIR}/wdmch-pstore-save.sh"
awk 'index($0, "cat > /usr/local/sbin/wdmch-pstore-save.sh <<") > 0 {flag=1;next} flag && $0 == "EOF" {exit} flag {print}' "$PSTORE_COMMON" > "$PSTORE_SCRIPT"
[ -s "$PSTORE_SCRIPT" ] || fail "Failed to extract wdmch-pstore-save.sh"
sh -n "$PSTORE_SCRIPT"
chmod +x "$PSTORE_SCRIPT"

FAKE_PSTORE="${TMP_DIR}/pstore"
FAKE_ARCHIVE="${TMP_DIR}/archive"
mkdir -p "$FAKE_PSTORE"

# Empty pstore must exit 0 without creating archive directory
WDMCH_PSTORE_NO_MOUNT=1 WDMCH_PSTORE_DIR="$FAKE_PSTORE" WDMCH_PSTORE_DEST="$FAKE_ARCHIVE" sh "$PSTORE_SCRIPT"
[ ! -e "$FAKE_ARCHIVE" ] || fail "Empty pstore should not create archive directory"

# Populate crash files and verify archival + clearing
printf 'kernel panic backtrace\n' > "${FAKE_PSTORE}/dmesg-ramoops-0"
printf 'console tail line\n' > "${FAKE_PSTORE}/console-ramoops-0"
WDMCH_PSTORE_NO_MOUNT=1 WDMCH_PSTORE_DIR="$FAKE_PSTORE" WDMCH_PSTORE_DEST="$FAKE_ARCHIVE" \
    WDMCH_PSTORE_TIMESTAMP="20261204T010000Z" sh "$PSTORE_SCRIPT"

[ ! -e "${FAKE_PSTORE}/dmesg-ramoops-0" ] || fail "dmesg-ramoops-0 should be cleared from pstore after archival"
[ ! -e "${FAKE_PSTORE}/console-ramoops-0" ] || fail "console-ramoops-0 should be cleared from pstore after archival"
grep -q 'kernel panic backtrace' "${FAKE_ARCHIVE}/20261204T010000Z/dmesg-ramoops-0" || fail "Archived dmesg content mismatch"
grep -q 'console tail line' "${FAKE_ARCHIVE}/20261204T010000Z/console-ramoops-0" || fail "Archived console content mismatch"

# Retention pruning (keep newest 2 out of 4 crash directories)
for ts in 20261204T020000Z 20261204T030000Z 20261204T040000Z; do
    printf 'crash %s\n' "$ts" > "${FAKE_PSTORE}/dmesg-ramoops-0"
    WDMCH_PSTORE_NO_MOUNT=1 WDMCH_PSTORE_DIR="$FAKE_PSTORE" WDMCH_PSTORE_DEST="$FAKE_ARCHIVE" \
        WDMCH_PSTORE_TIMESTAMP="$ts" WDMCH_PSTORE_KEEP=2 sh "$PSTORE_SCRIPT"
done
[ ! -d "${FAKE_ARCHIVE}/20261204T010000Z" ] || fail "Oldest pstore dir 010000Z should have been pruned"
[ ! -d "${FAKE_ARCHIVE}/20261204T020000Z" ] || fail "Second oldest pstore dir 020000Z should have been pruned"
[ -d "${FAKE_ARCHIVE}/20261204T030000Z" ] || fail "Newest pstore dir 030000Z should be kept"
[ -d "${FAKE_ARCHIVE}/20261204T040000Z" ] || fail "Newest pstore dir 040000Z should be kept"

# Console-only warm reboot / watchdog reset must rotate in last-console/ and NEVER evict panic dirs
for ts in 20261204T050000Z 20261204T060000Z 20261204T070000Z; do
    printf 'warm reboot console %s\n' "$ts" > "${FAKE_PSTORE}/console-ramoops-0"
    printf 'ftrace sample %s\n' "$ts" > "${FAKE_PSTORE}/ftrace-ramoops-0"
    WDMCH_PSTORE_NO_MOUNT=1 WDMCH_PSTORE_DIR="$FAKE_PSTORE" WDMCH_PSTORE_DEST="$FAKE_ARCHIVE" \
        WDMCH_PSTORE_TIMESTAMP="$ts" WDMCH_PSTORE_KEEP=2 sh "$PSTORE_SCRIPT"
done
[ ! -e "${FAKE_PSTORE}/console-ramoops-0" ] || fail "console-ramoops-0 should be cleared after saving last-console"
[ ! -e "${FAKE_PSTORE}/ftrace-ramoops-0" ] || fail "ftrace-ramoops-0 should be cleared after saving last-console"
[ -d "${FAKE_ARCHIVE}/20261204T030000Z" ] || fail "Panic dir 030000Z must NOT be evicted by console-only reboots"
[ -d "${FAKE_ARCHIVE}/20261204T040000Z" ] || fail "Panic dir 040000Z must NOT be evicted by console-only reboots"
[ ! -d "${FAKE_ARCHIVE}/20261204T070000Z" ] || fail "Console-only reboot must not create timestamped panic dir"
grep -q 'warm reboot console 20261204T070000Z' "${FAKE_ARCHIVE}/last-console/console-ramoops-0" || fail "last-console should hold latest console-ramoops-0"
grep -q 'ftrace sample 20261204T070000Z' "${FAKE_ARCHIVE}/last-console/ftrace-ramoops-0" || fail "last-console should hold latest ftrace-ramoops-0"
grep -q '20261204T070000Z' "${FAKE_ARCHIVE}/last-console/captured-at.txt" || fail "last-console missing captured-at.txt"

grep -q 'systemctl mask systemd-pstore.service' "$DEB_TUNING" || fail "Debian base-tuning.sh must mask systemd-pstore.service"
grep -q 'wdmch-pstore-save.service' "$DEB_TUNING" || fail "Debian base-tuning.sh missing wdmch-pstore-save.service"
grep -q '15-wdmch-pstore-save.start' "$ALP_TUNING" || fail "Alpine base-tuning.sh missing 15-wdmch-pstore-save.start"
ok "BOOT-03: pstore-save archives panic dumps, isolates console-only reboots in last-console, and masks systemd-pstore"

# ---------------------------------------------------------------------------
# 3. OS-01: Native systemd watchdog on Debian + BusyBox OpenRC watchdog on Alpine
# ---------------------------------------------------------------------------
DEB_EXTRAS="${REPO_ROOT}/provisioning/debian/module-extras.sh"
ALP_EXTRAS="${REPO_ROOT}/provisioning/alpine/module-extras.sh"
sh -n "$DEB_EXTRAS"
sh -n "$ALP_EXTRAS"

grep -q 'RuntimeWatchdogSec=15s' "$DEB_EXTRAS" || fail "Debian module-extras.sh missing RuntimeWatchdogSec=15s"
grep -q 'RebootWatchdogSec=2min' "$DEB_EXTRAS" || fail "Debian module-extras.sh missing RebootWatchdogSec=2min"
grep -q '/etc/systemd/system.conf.d/99-wdmch-watchdog.conf' "$DEB_EXTRAS" || fail "Debian module-extras.sh missing systemd drop-in"
if grep -q 'pkgs="\$pkgs watchdog"' "$DEB_EXTRAS"; then
    fail "Debian module-extras.sh must not install external watchdog daemon package"
fi
grep -q '/etc/conf.d/watchdog' "$ALP_EXTRAS" || fail "Alpine module-extras.sh missing /etc/conf.d/watchdog"
grep -q 'WATCHDOG_OPTS="-T 15 -t 5"' "$ALP_EXTRAS" || fail "Alpine module-extras.sh WATCHDOG_OPTS must not embed device path"
grep -q 'WATCHDOG_DEV="/dev/watchdog"' "$ALP_EXTRAS" || fail "Alpine module-extras.sh must set WATCHDOG_DEV=/dev/watchdog"
grep -q 'rc-update add watchdog' "$ALP_EXTRAS" || fail "Alpine module-extras.sh missing rc-update add watchdog"
ok "OS-01: Debian uses native systemd watchdog and Alpine configures BusyBox OpenRC watchdog"

# ---------------------------------------------------------------------------
# 4. FIX-02: verona-tool static ELF check & Alpine musl guard
# ---------------------------------------------------------------------------
VERONA_LIB="${REPO_ROOT}/builder/lib-verona-check.sh"
FETCH_SH="${REPO_ROOT}/builder/fetch-upstream.sh"
ASSEMBLE_SH="${REPO_ROOT}/builder/assemble-usb-tree.sh"
bash -n "$VERONA_LIB"
bash -n "$FETCH_SH"
bash -n "$ASSEMBLE_SH"

ELF_STATIC="${TMP_DIR}/verona-static"
ELF_DYNAMIC="${TMP_DIR}/verona-dynamic"
NON_ELF="${TMP_DIR}/not-elf"
printf '#!/bin/sh\necho hi\n' > "$NON_ELF"

"$PYTHON_BIN" - "$ELF_STATIC" "$ELF_DYNAMIC" <<'PYEOF'
import struct
import sys

def write_elf64_aarch64(path, dynamic=False):
    e_phoff = 64
    e_phentsize = 56
    e_phnum = 2 if dynamic else 1
    ehdr = bytearray(64)
    ehdr[0:4] = b"\x7fELF"
    ehdr[4] = 2      # ELFCLASS64
    ehdr[5] = 1      # ELFDATA2LSB
    ehdr[6] = 1      # EV_CURRENT
    struct.pack_into("<HHIQQQIHHHHHH", ehdr, 16,
                     2,      # ET_EXEC
                     183,    # EM_AARCH64
                     1,      # EV_CURRENT
                     0x400000,
                     e_phoff,
                     0,
                     0,
                     64,
                     e_phentsize,
                     e_phnum,
                     0, 0, 0)
    interp = b"/lib/ld-linux-aarch64.so.1\x00"
    interp_off = e_phoff + e_phentsize * e_phnum
    ph_load = struct.pack("<IIQQQQQQ", 1, 5, 0, 0x400000, 0x400000, 0x200, 0x200, 0x1000)
    ph_interp = struct.pack("<IIQQQQQQ", 3, 4, interp_off, 0x400000 + interp_off, 0x400000 + interp_off, len(interp), len(interp), 1)
    with open(path, "wb") as f:
        f.write(ehdr)
        if dynamic:
            f.write(ph_interp)
        f.write(ph_load)
        if dynamic:
            f.write(interp)
        f.write(b"\x00" * 64)

write_elf64_aarch64(sys.argv[1], dynamic=False)
write_elf64_aarch64(sys.argv[2], dynamic=True)
PYEOF

# shellcheck source=builder/lib-verona-check.sh
. "$VERONA_LIB"
[ "$(wdmch_verona_linking "$ELF_STATIC")" = "static" ]   || fail "Expected static ELF detection"
[ "$(wdmch_verona_linking "$ELF_DYNAMIC")" = "dynamic" ] || fail "Expected dynamic ELF detection"
[ "$(wdmch_verona_linking "$NON_ELF")" = "not-elf" ]     || fail "Expected not-elf detection"
[ "$(wdmch_verona_linking "${TMP_DIR}/missing")" = "missing" ] || fail "Expected missing detection"

# Verify assemble-usb-tree.sh blocks dynamic verona-tool when Alpine rootfs is present
MOCK_BUILD="${TMP_DIR}/mock-build"
MOCK_DIST="${TMP_DIR}/mock-dist"
mkdir -p "${MOCK_BUILD}/upstream" "${MOCK_BUILD}/clean-boot"
printf 'uimage' > "${MOCK_BUILD}/upstream/sata.uImage"
printf 'dtb' > "${MOCK_BUILD}/upstream/rescue.sata.dtb"
printf 'mods' > "${MOCK_BUILD}/upstream/modules.tar.xz"
cat > "${MOCK_BUILD}/upstream/kernel-default.config" <<'EOF'
CONFIG_ZRAM=y
CONFIG_ZRAM_BACKEND_LZO=y
CONFIG_ZRAM_BACKEND_FORCE_LZO=y
# CONFIG_ZRAM_BACKEND_ZSTD is not set
EOF
printf 'fwtable' > "${MOCK_BUILD}/clean-boot/fwtable-clean.bin"
printf 'cfg' > "${MOCK_BUILD}/clean-boot/config-part.img.xz"
printf 'sataboot' > "${MOCK_BUILD}/sataboot-rootfs.bin"
"$PYTHON_BIN" -c 'import sys; open(sys.argv[1], "wb").write(b"\x00" * 4194304)' "${MOCK_BUILD}/rescue.root.sata.cpio.gz_pad.img"
printf 'alpine-rootfs' > "${MOCK_BUILD}/alpine324-arm64.tar.xz"

cp "$ELF_DYNAMIC" "${MOCK_BUILD}/upstream/verona-tool"
asm_err=""
if asm_err="$(bash "$ASSEMBLE_SH" "$MOCK_BUILD" "$MOCK_DIST" "${TMP_DIR}/no-vendor" 2>&1)"; then
    fail "assemble-usb-tree.sh MUST fail when Alpine rootfs is paired with dynamic glibc verona-tool"
fi
printf '%s\n' "$asm_err" | grep -q 'allow-glibc-verona' || fail "assemble-usb-tree.sh failed for unexpected reason: ${asm_err}"

# With --allow-glibc-verona, assemble succeeds and records verona_static=false
bash "$ASSEMBLE_SH" --allow-glibc-verona "$MOCK_BUILD" "$MOCK_DIST" "${TMP_DIR}/no-vendor" >/dev/null 2>&1
grep -q '"verona_static": false' "${MOCK_DIST}/usb-tree/manifest.json" || fail "manifest.json missing verona_static: false"

# Non-ELF verona-tool MUST fail even with --allow-glibc-verona
cp "$NON_ELF" "${MOCK_BUILD}/upstream/verona-tool"
nonelf_err=""
if nonelf_err="$(bash "$ASSEMBLE_SH" --allow-glibc-verona "$MOCK_BUILD" "$MOCK_DIST" "${TMP_DIR}/no-vendor" 2>&1)"; then
    fail "assemble-usb-tree.sh MUST reject non-ELF verona-tool even with --allow-glibc-verona"
fi
printf '%s\n' "$nonelf_err" | grep -q 'not-elf' || fail "Unexpected error for non-ELF verona-tool: ${nonelf_err}"

# With static ELF verona-tool, assemble succeeds cleanly and records static + zram_algorithms
cp "$ELF_STATIC" "${MOCK_BUILD}/upstream/verona-tool"
bash "$ASSEMBLE_SH" "$MOCK_BUILD" "$MOCK_DIST" "${TMP_DIR}/no-vendor" >/dev/null
grep -q '"verona_linking": "static"' "${MOCK_DIST}/usb-tree/manifest.json" || fail "manifest.json missing verona_linking: static"
grep -q '"verona_static": true' "${MOCK_DIST}/usb-tree/manifest.json" || fail "manifest.json missing verona_static: true"
grep -q '"zram_algorithms": \["lzo-rle", "lzo"\]' "${MOCK_DIST}/usb-tree/manifest.json" || fail "manifest.json missing zram_algorithms"

# Verify fetch-upstream.sh fails fast when go is missing and --allow-glibc-verona is not set
# Strip `go` from every PATH entry (handles /bin -> /usr/bin usrmerge symlinks and multiple Go dirs)
FETCH_PATH=""
IFS=':' read -r -a _path_parts <<< "$PATH"
_shadow_idx=0
for _pdir in "${_path_parts[@]}"; do
    [ -n "$_pdir" ] || continue
    if [ -x "${_pdir}/go" ] || [ -x "${_pdir}/go.exe" ]; then
        _shadow_idx=$((_shadow_idx + 1))
        _shadow_dir="${TMP_DIR}/no-go-${_shadow_idx}"
        mkdir -p "$_shadow_dir"
        for _entry in "${_pdir}"/*; do
            [ -e "$_entry" ] || continue
            _bname="$(basename "$_entry")"
            case "$_bname" in
                go|go.exe|gofmt|gofmt.exe) continue ;;
            esac
            ln -sf "$_entry" "${_shadow_dir}/${_bname}" 2>/dev/null || true
        done
        _add_dir="$_shadow_dir"
    else
        _add_dir="$_pdir"
    fi
    if [ -z "$FETCH_PATH" ]; then
        FETCH_PATH="$_add_dir"
    else
        FETCH_PATH="${FETCH_PATH}:${_add_dir}"
    fi
done
if PATH="$FETCH_PATH" command -v go >/dev/null 2>&1; then
    fail "Internal test error: go still visible in sanitized PATH"
fi
fetch_err=""
if fetch_err="$(PATH="$FETCH_PATH" bash "$FETCH_SH" "${TMP_DIR}/fetch-build" 2>&1)"; then
    fail "fetch-upstream.sh MUST fail when Go is missing and --allow-glibc-verona is not passed"
fi
printf '%s\n' "$fetch_err" | grep -q 'allow-glibc-verona' || fail "fetch-upstream.sh failed for unexpected reason: ${fetch_err}"
ok "FIX-02: verona-tool static ELF detection, Alpine guard, fetch guard, and manifest.json verified"

printf '[test-phase1-fixes] %d tests passed.\n' "$PASS"
