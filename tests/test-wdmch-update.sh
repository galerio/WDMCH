#!/usr/bin/env bash
# Automated test suite for builder/build-boot-update.sh, installer/wdmch-update.sh,
# and installer/install-wdmch.sh --upgrade-boot-only.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=installer/lib/config-parser.sh
. "${REPO_ROOT}/installer/lib/config-parser.sh"
# shellcheck source=installer/lib/disk-layout.sh
. "${REPO_ROOT}/installer/lib/disk-layout.sh"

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
    fail "Python 3 is required for synthetic ELF stub generation"
}

PYTHON_BIN="$(find_python)"

write_stub_elf() {
    local out_path="$1"
    local is_dyn="${2:-0}"
    "$PYTHON_BIN" - "$out_path" "$is_dyn" <<'PYEOF'
import struct, sys
out_path, is_dyn = sys.argv[1], sys.argv[2] == "1"
e_phoff, e_phentsize, e_phnum = 64, 56, (2 if is_dyn else 1)
ehdr = bytearray(64)
ehdr[0:4] = b"\x7fELF"
ehdr[4], ehdr[5], ehdr[6] = 2, 1, 1
struct.pack_into("<HHIQQQIHHHHHH", ehdr, 16, 2, 183, 1, 0x400000, e_phoff, 0, 0, 64, e_phentsize, e_phnum, 0, 0, 0)
interp = b"/lib/ld-linux-aarch64.so.1\x00"
interp_off = e_phoff + e_phentsize * e_phnum
ph_load = struct.pack("<IIQQQQQQ", 1, 5, 0, 0x400000, 0x400000, 0x200, 0x200, 0x1000)
ph_interp = struct.pack("<IIQQQQQQ", 3, 4, interp_off, 0x400000 + interp_off, 0x400000 + interp_off, len(interp), len(interp), 1)
with open(out_path, "wb") as f:
    f.write(ehdr)
    if is_dyn:
        f.write(ph_interp)
    f.write(ph_load)
    if is_dyn:
        f.write(interp)
    f.write(b"\x00" * 64)
PYEOF
    chmod 0755 "$out_path"
}

printf '[test-wdmch-update] Running tests...\n'

make_stub_modules_xz() {
    local kver="$1"
    local out_xz="$2"
    local work="${TMP_DIR}/mods-${kver}"
    rm -rf "$work"
    mkdir -p "${work}/${kver}/kernel/drivers/phy/realtek"
    printf 'ko-stub-%s' "$kver" > "${work}/${kver}/kernel/drivers/phy/realtek/phy-rtk-sata.ko"
    printf 'kernel/drivers/phy/realtek/phy-rtk-sata.ko:\n' > "${work}/${kver}/modules.dep"
    tar -C "$work" -cJf "$out_xz" "./${kver}"
}

make_stub_usb_tree() {
    local dir="$1"
    local kver="$2"
    local verona_mode="${3:-elf}"
    rm -rf "$dir"
    mkdir -p "${dir}/payload/rootfs" "${dir}/payload/clean-boot"
    printf 'uimage-%s' "$kver" > "${dir}/sata.uImage"
    printf 'dtb-%s' "$kver" > "${dir}/rescue.sata.dtb"
    dd if=/dev/zero of="${dir}/rescue.root.sata.cpio.gz_pad.img" bs=4096 count=1024 status=none
    printf 'sataboot-%s' "$kver" > "${dir}/payload/sataboot-rootfs.bin"
    make_stub_modules_xz "$kver" "${dir}/payload/modules.tar.xz"
    if [ "$verona_mode" = "sh" ]; then
        printf '#!/bin/sh\nexit 0\n' > "${dir}/payload/verona-tool"
        chmod 0755 "${dir}/payload/verona-tool"
    else
        write_stub_elf "${dir}/payload/verona-tool" 0
    fi
    cp "${REPO_ROOT}/installer/wdmch-update.sh" "${dir}/payload/wdmch-update"
    chmod 0755 "${dir}/payload/wdmch-update"
    printf 'stub-clean' > "${dir}/payload/clean-boot/fwtable-clean.bin"
    printf 'stub-cfg' > "${dir}/payload/clean-boot/config-part.img.xz"
    cat > "${dir}/manifest.json" <<EOF
{
  "project": "galerio/WDMCH",
  "kernel_tag": "v${kver}",
  "kernel_release": "${kver}",
  "verona_tag": "v1.0",
  "verona_linking": "static",
  "verona_static": true,
  "zram_algorithms": ["lzo-rle", "lzo"]
}
EOF
    (
        cd "$dir"
        sha256sum sata.uImage rescue.sata.dtb rescue.root.sata.cpio.gz_pad.img \
                  payload/sataboot-rootfs.bin payload/modules.tar.xz payload/verona-tool \
                  payload/wdmch-update payload/clean-boot/fwtable-clean.bin \
                  payload/clean-boot/config-part.img.xz > SHA256SUMS
    )
}

# 1. build-boot-update.sh produces valid, rootfs-free wdmch-boot-update-*.tar.xz
TREE_65="${TMP_DIR}/tree-65"
make_stub_usb_tree "$TREE_65" "6.18.65"
OUT_UPD="${TMP_DIR}/out-upd"
bash "${REPO_ROOT}/builder/build-boot-update.sh" "$TREE_65" "$OUT_UPD" "v0.2.0" >/dev/null
UPD_TAR="${OUT_UPD}/wdmch-boot-update-v0.2.0.tar.xz"
[ -s "$UPD_TAR" ] || fail "build-boot-update.sh did not create ${UPD_TAR}"
[ -s "${UPD_TAR}.sha256" ] || fail "build-boot-update.sh did not create .sha256"
(cd "$OUT_UPD" && sha256sum -c "$(basename "$UPD_TAR").sha256" >/dev/null)
tar_listing="$(tar -tJf "$UPD_TAR")"
for expected in sata.uImage rescue.sata.dtb sataboot-rootfs.bin modules.tar.xz rescue.root.sata.cpio.gz_pad.img verona-tool wdmch-update manifest.json SHA256SUMS; do
    printf '%s\n' "$tar_listing" | grep -qx "$expected" || fail "Boot update archive missing ${expected}"
done
if printf '%s\n' "$tar_listing" | grep -q 'rootfs/'; then
    fail "Boot update archive must NOT contain rootfs/ tarballs"
fi
ota_manifest="$(tar -xJOf "$UPD_TAR" manifest.json)"
printf '%s\n' "$ota_manifest" | grep -q '"verona_static": true' || fail "OTA manifest.json missing verona_static: true"
printf '%s\n' "$ota_manifest" | grep -q '"zram_algorithms": \["lzo-rle", "lzo"\]' || fail "OTA manifest.json missing zram_algorithms"

# Verify build-boot-update.sh rejects dynamic ELF verona-tool unless --allow-glibc-verona is passed
TREE_DYN="${TMP_DIR}/tree-dyn"
make_stub_usb_tree "$TREE_DYN" "6.18.65"
write_stub_elf "${TREE_DYN}/payload/verona-tool" 1
if bash "${REPO_ROOT}/builder/build-boot-update.sh" "$TREE_DYN" "${TMP_DIR}/out-dyn" "v0.2.0" >/dev/null 2>&1; then
    fail "build-boot-update.sh MUST reject dynamic glibc verona-tool without --allow-glibc-verona"
fi
ok "build-boot-update.sh packages cohesive boot-only tarball, enforces static ELF & propagates metadata"

# 2. POSIX GitHub Releases JSON parser handles both pretty & minified JSON, skips drafts, prefers boot-update
JSON_PRETTY="${TMP_DIR}/releases-pretty.json"
cat > "$JSON_PRETTY" <<'EOF'
[
  {
    "tag_name": "v9.9.9-draft",
    "draft": true,
    "assets": [
      { "name": "wdmch-boot-update-v9.9.9-draft.tar.xz", "browser_download_url": "https://example.invalid/draft.tar.xz" }
    ]
  },
  {
    "tag_name": "v0.2.0",
    "draft": false,
    "body": "Notes with \"quotes\" and {braces}",
    "author": { "login": "galerio", "name": "wrong-name" },
    "assets": [
      {
        "name": "wdmch-usb-kit-v0.2.0.zip",
        "uploader": { "login": "bot", "name": "ignored" },
        "browser_download_url": "https://example.invalid/wdmch-usb-kit-v0.2.0.zip"
      },
      {
        "name": "wdmch-boot-update-v0.2.0.tar.xz",
        "browser_download_url": "https://example.invalid/wdmch-boot-update-v0.2.0.tar.xz"
      },
      {
        "name": "SHA256SUMS",
        "browser_download_url": "https://example.invalid/SHA256SUMS"
      }
    ]
  }
]
EOF
parsed_pretty="$(sh "${REPO_ROOT}/installer/wdmch-update.sh" --parse-release-json "$JSON_PRETTY")"
[ "$(printf '%s\n' "$parsed_pretty" | sed -n '1p')" = "v0.2.0" ] || fail "Pretty JSON wrong tag"
[ "$(printf '%s\n' "$parsed_pretty" | sed -n '2p')" = "wdmch-boot-update-v0.2.0.tar.xz" ] || fail "Pretty JSON should prefer boot-update"
[ "$(printf '%s\n' "$parsed_pretty" | sed -n '3p')" = "https://example.invalid/wdmch-boot-update-v0.2.0.tar.xz" ] || fail "Pretty JSON wrong URL"
[ "$(printf '%s\n' "$parsed_pretty" | sed -n '4p')" = "https://example.invalid/SHA256SUMS" ] || fail "Pretty JSON wrong SHA256SUMS URL"

JSON_MIN="${TMP_DIR}/releases-min.json"
printf '%s' '{"tag_name":"v0.1.0","draft":false,"assets":[{"name":"wdmch-usb-kit-v0.1.0.zip","browser_download_url":"https://example.invalid/kit.zip"},{"name":"SHA256SUMS","browser_download_url":"https://example.invalid/sums"}]}' > "$JSON_MIN"
parsed_min="$(sh "${REPO_ROOT}/installer/wdmch-update.sh" --parse-release-json "$JSON_MIN")"
[ "$(printf '%s\n' "$parsed_min" | sed -n '1p')" = "v0.1.0" ] || fail "Minified JSON wrong tag"
[ "$(printf '%s\n' "$parsed_min" | sed -n '2p')" = "wdmch-usb-kit-v0.1.0.zip" ] || fail "Minified JSON fallback kit failed"
ok "Pure POSIX GitHub Releases JSON parser handles pretty/minified JSON, drafts, and asset preference"

# 3. Mock verona-tool + rootfs simulation for dry-run, real update, backup, rollback, guards, prune
MOCK_LOG="${TMP_DIR}/verona-mock.log"
MOCK_VERONA="${TMP_DIR}/verona-mock.sh"
cat > "$MOCK_VERONA" <<EOF
#!/bin/sh
set -eu
printf 'CALL:%s\n' "\$*" >> "${MOCK_LOG}"
is_dry=0
bfile=""
for a in "\$@"; do
    case "\$a" in
        --dry-run|-n) is_dry=1 ;;
    esac
done
while [ \$# -gt 0 ]; do
    case "\$1" in
        --list|-l)
            printf 'Slot 5 Kernel\nSlot 7 KernelDeviceTree\nSlot 9 KernelRootFS\n'
            exit 0
            ;;
        --backup=*)
            [ "\$is_dry" -eq 0 ] && printf 'fwtable-backup' > "\${1#*=}"
            shift
            ;;
        --backup|-B)
            [ "\$is_dry" -eq 0 ] && printf 'fwtable-backup' > "\$2"
            shift 2
            ;;
        --read|-r)
            spec="\$2"
            out_f="\${spec#*:}"
            [ "\$is_dry" -eq 0 ] && printf 'slot-%s' "\${spec%%:*}" > "\$out_f"
            shift 2
            ;;
        *)
            shift
            ;;
    esac
done
EOF
chmod 0755 "$MOCK_VERONA"

FAKE_DISK="${TMP_DIR}/fake-sata.img"
printf 'disk-stub' > "$FAKE_DISK"
FAKE_ROOT="${TMP_DIR}/fake-root"
mkdir -p "${FAKE_ROOT}/lib/modules/6.18.59/kernel" "${FAKE_ROOT}/lib/modules/6.18.50/kernel" "${FAKE_ROOT}/etc" "${FAKE_ROOT}/usr/local/sbin"
printf 'ko-59' > "${FAKE_ROOT}/lib/modules/6.18.59/kernel/dummy.ko"
printf 'ko-50' > "${FAKE_ROOT}/lib/modules/6.18.50/kernel/old.ko"
cat > "${FAKE_ROOT}/etc/wdmch-release" <<'EOF'
WDMCH_KERNEL_RELEASE="6.18.59"
WDMCH_KERNEL_TAG="v6.18.59"
WDMCH_KIT_TAG="v0.1.0"
WDMCH_DISTRO="debian13"
WDMCH_BOOT_META_MODE="clean-room"
EOF
cat > "${FAKE_ROOT}/etc/fstab" <<'EOF'
LABEL=WDMCH_ROOT  /  ext4  defaults,noatime  0  1
UUID=1234-5678  /mnt/external  ext4  defaults,noatime  0  2
EOF

# 3a. Dry-run writes nothing, emits missing-nofail warning for /mnt/external
dry_out="$(WDMCH_FAKE_UNAME_R="6.18.59" ALLOW_FILE_TARGET=1 sh "${REPO_ROOT}/installer/wdmch-update.sh" \
    --from-usb "$UPD_TAR" \
    --device "$FAKE_DISK" \
    --root-dir "$FAKE_ROOT" \
    --verona-bin "$MOCK_VERONA" \
    --dry-run 2>&1)"
printf '%s\n' "$dry_out" | grep -q 'lacks "nofail"' || fail "Expected fstab missing-nofail warning"
[ ! -d "${FAKE_ROOT}/lib/modules/6.18.65" ] || fail "Dry-run must not extract new modules"
[ ! -d "${FAKE_ROOT}/var/backups/wdmch-boot" ] || fail "Dry-run must not create backups"
ok "wdmch-update --dry-run validates archive, warns on missing fstab nofail, and writes nothing"

# 3b. Duplicate LABEL=WDMCH_ROOT on external drive aborts unless --force
#     (including prefix-collision case /dev/sda vs /dev/sdaa1)
FAKE_BLKID="${TMP_DIR}/fake-blkid.txt"
cat > "$FAKE_BLKID" <<'EOF'
/dev/sda19: LABEL="WDMCH_ROOT" TYPE="ext4"
/dev/sdb1: LABEL="WDMCH_ROOT" TYPE="ext4"
EOF
if WDMCH_FAKE_UNAME_R="6.18.59" WDMCH_FAKE_BLKID_FILE="$FAKE_BLKID" ALLOW_FILE_TARGET=1 \
    sh "${REPO_ROOT}/installer/wdmch-update.sh" \
    --from-usb "$UPD_TAR" --device "$FAKE_DISK" --root-dir "$FAKE_ROOT" \
    --verona-bin "$MOCK_VERONA" --yes 2>/dev/null; then
    fail "Should refuse update when external device has duplicate LABEL=WDMCH_ROOT"
fi
cat > "$FAKE_BLKID" <<'EOF'
/dev/sda19: LABEL="WDMCH_ROOT" TYPE="ext4"
/dev/sdaa1: LABEL="WDMCH_ROOT" TYPE="ext4"
EOF
if WDMCH_FAKE_UNAME_R="6.18.59" WDMCH_FAKE_BLKID_FILE="$FAKE_BLKID" ALLOW_FILE_TARGET=1 \
    sh "${REPO_ROOT}/installer/wdmch-update.sh" \
    --from-usb "$UPD_TAR" --device "/dev/sda" --root-dir "$FAKE_ROOT" \
    --verona-bin "$MOCK_VERONA" --dry-run 2>/dev/null; then
    fail "Should refuse update when /dev/sdaa1 collides with /dev/sda prefix"
fi
ok "wdmch-update refuses duplicate WDMCH_ROOT/WDMCH_DATA label on external drive (incl. sda vs sdaa1)"

# 3b2. Fail-closed when sibling SHA256SUMS lacks entry for archive
ORPHAN_SUMS_DIR="${TMP_DIR}/orphan-sums"
mkdir -p "$ORPHAN_SUMS_DIR"
cp "$UPD_TAR" "${ORPHAN_SUMS_DIR}/$(basename "$UPD_TAR")"
printf '0000000000000000000000000000000000000000000000000000000000000000  unrelated-file.tar.xz\n' > "${ORPHAN_SUMS_DIR}/SHA256SUMS"
if WDMCH_FAKE_UNAME_R="6.18.59" ALLOW_FILE_TARGET=1 \
    sh "${REPO_ROOT}/installer/wdmch-update.sh" \
    --from-usb "${ORPHAN_SUMS_DIR}/$(basename "$UPD_TAR")" --device "$FAKE_DISK" --root-dir "$FAKE_ROOT" \
    --verona-bin "$MOCK_VERONA" --dry-run 2>/dev/null; then
    fail "Should fail closed when sibling SHA256SUMS omits target archive"
fi
ok "wdmch-update fails closed when sibling SHA256SUMS omits target archive"

# 3b3. CLI --repo overrides /etc/wdmch-update.conf end-to-end
printf 'WDMCH_GITHUB_REPO="from-conf/repo"\n' > "${FAKE_ROOT}/etc/wdmch-update.conf"
MOCK_BIN="${TMP_DIR}/mock-bin"
MOCK_CURL_LOG="${TMP_DIR}/mock-curl.log"
mkdir -p "$MOCK_BIN"
cat > "${MOCK_BIN}/curl" <<EOF
#!/bin/sh
set -eu
out=""
url=""
while [ \$# -gt 0 ]; do
    case "\$1" in
        -o) out="\$2"; shift 2 ;;
        http://*|https://*) url="\$1"; shift ;;
        *) shift ;;
    esac
done
printf '%s\n' "\$url" >> "${MOCK_CURL_LOG}"
if [ -n "\$out" ]; then
    cp "${JSON_MIN}" "\$out"
fi
EOF
chmod 0755 "${MOCK_BIN}/curl"
PATH="${MOCK_BIN}:${PATH}" sh "${REPO_ROOT}/installer/wdmch-update.sh" \
    --check --repo "cli-owner/cli-repo" --root-dir "$FAKE_ROOT" >/dev/null
grep -q 'api.github.com/repos/cli-owner/cli-repo/' "$MOCK_CURL_LOG" \
    || fail "--repo CLI flag was overridden by /etc/wdmch-update.conf (log: $(cat "$MOCK_CURL_LOG"))"
: > "$MOCK_CURL_LOG"
PATH="${MOCK_BIN}:${PATH}" sh "${REPO_ROOT}/installer/wdmch-update.sh" \
    --check --root-dir "$FAKE_ROOT" >/dev/null
grep -q 'api.github.com/repos/from-conf/repo/' "$MOCK_CURL_LOG" \
    || fail "/etc/wdmch-update.conf was not used when --repo was omitted"
rm -f "${FAKE_ROOT}/etc/wdmch-update.conf"
ok "wdmch-update preserves --repo CLI precedence over /etc/wdmch-update.conf"

# 3c. Corrupt SHA256SUMS aborts before touching modules or disk
BAD_DIR="${TMP_DIR}/bad-bundle"
mkdir -p "$BAD_DIR"
tar -C "$BAD_DIR" -xJf "$UPD_TAR"
printf 'corrupted' >> "${BAD_DIR}/sata.uImage"
if WDMCH_FAKE_UNAME_R="6.18.59" ALLOW_FILE_TARGET=1 \
    sh "${REPO_ROOT}/installer/wdmch-update.sh" \
    --from-usb "$BAD_DIR" --device "$FAKE_DISK" --root-dir "$FAKE_ROOT" \
    --verona-bin "$MOCK_VERONA" --yes 2>/dev/null; then
    fail "Corrupt SHA256SUMS should fail before flashing"
fi
[ ! -d "${FAKE_ROOT}/lib/modules/6.18.65" ] || fail "Corrupt bundle must not install modules"
ok "wdmch-update rejects corrupt SHA256SUMS before touching modules or SATA slots"

# 3d. Real update (no GOLD by default), creates backup, preserves running 6.18.59 modules
: > "$MOCK_LOG"
WDMCH_FAKE_UNAME_R="6.18.59" ALLOW_FILE_TARGET=1 \
    sh "${REPO_ROOT}/installer/wdmch-update.sh" \
    --from-usb "$UPD_TAR" --device "$FAKE_DISK" --root-dir "$FAKE_ROOT" \
    --verona-bin "$MOCK_VERONA" --yes >/dev/null
[ -s "${FAKE_ROOT}/lib/modules/6.18.65/kernel/drivers/phy/realtek/phy-rtk-sata.ko" ] || fail "New 6.18.65 modules missing"
[ -s "${FAKE_ROOT}/lib/modules/6.18.59/kernel/dummy.ko" ] || fail "Running 6.18.59 modules must be preserved!"
[ -d "${FAKE_ROOT}/var/backups/wdmch-boot/latest" ] || fail "Backup latest symlink missing"
[ -s "${FAKE_ROOT}/var/backups/wdmch-boot/latest/fwtable.img" ] || fail "Backup fwtable.img missing"
grep -q 'WDMCH_KERNEL_RELEASE="6.18.65"' "${FAKE_ROOT}/etc/wdmch-release" || fail "/etc/wdmch-release not updated"
if grep -q '0:' "$MOCK_LOG"; then
    fail "GOLD slot 0 must NOT be flashed without --include-gold"
fi
ok "wdmch-update --from-usb deploys 6.18.65 modules, backs up slots, preserves running modules & GOLD"

# 3e. --prune-modules removes 6.18.50 while keeping running (6.18.59), active (6.18.65), and backup (6.18.59)
WDMCH_FAKE_UNAME_R="6.18.59" ALLOW_FILE_TARGET=1 \
    sh "${REPO_ROOT}/installer/wdmch-update.sh" \
    --prune-modules --root-dir "$FAKE_ROOT" >/dev/null
[ ! -d "${FAKE_ROOT}/lib/modules/6.18.50" ] || fail "Obsolete 6.18.50 modules should be pruned"
[ -d "${FAKE_ROOT}/lib/modules/6.18.59" ] || fail "Running/backup 6.18.59 modules must be kept"
[ -d "${FAKE_ROOT}/lib/modules/6.18.65" ] || fail "Active 6.18.65 modules must be kept"
ok "wdmch-update --prune-modules cleans obsolete trees while protecting running/active/backup"

# 3f. --rollback restores backup, and refuses if backup modules are missing
WDMCH_FAKE_UNAME_R="6.18.65" ALLOW_FILE_TARGET=1 \
    sh "${REPO_ROOT}/installer/wdmch-update.sh" \
    --rollback --device "$FAKE_DISK" --root-dir "$FAKE_ROOT" \
    --verona-bin "$MOCK_VERONA" --yes >/dev/null
grep -q 'WDMCH_KERNEL_RELEASE="6.18.59"' "${FAKE_ROOT}/etc/wdmch-release" || fail "Rollback did not restore /etc/wdmch-release"
grep -q 'WDMCH_KERNEL_TAG="v6.18.59"' "${FAKE_ROOT}/etc/wdmch-release" || fail "Rollback did not restore WDMCH_KERNEL_TAG"
grep -q 'WDMCH_KIT_TAG="v0.1.0"' "${FAKE_ROOT}/etc/wdmch-release" || fail "Rollback did not restore WDMCH_KIT_TAG"

rm -rf "${FAKE_ROOT}/lib/modules/6.18.59"
if WDMCH_FAKE_UNAME_R="6.18.65" ALLOW_FILE_TARGET=1 \
    sh "${REPO_ROOT}/installer/wdmch-update.sh" \
    --rollback --device "$FAKE_DISK" --root-dir "$FAKE_ROOT" \
    --verona-bin "$MOCK_VERONA" --yes 2>/dev/null; then
    fail "Rollback MUST refuse when backup's /lib/modules/<ver> is missing"
fi
ok "wdmch-update --rollback restores boot slots & refuses when backup modules are absent"

# 4. install-wdmch.sh --upgrade-boot-only --dry-run works WITHOUT wdmch-install.conf or rootfs tarballs!
NO_CONF_USB="${TMP_DIR}/usb-no-conf"
make_stub_usb_tree "$NO_CONF_USB" "6.18.66" "sh"
rm -rf "${NO_CONF_USB}/payload/rootfs"
upg_out="$(ALLOW_FILE_TARGET=1 sh "${REPO_ROOT}/installer/install-wdmch.sh" \
    --upgrade-boot-only --dry-run --usb-root "$NO_CONF_USB" --device "$FAKE_DISK" 2>&1)"
printf '%s\n' "$upg_out" | grep -q 'New kernel release : 6.18.66' || fail "install-wdmch --upgrade-boot-only dry-run missing expected release"
ok "install-wdmch.sh --upgrade-boot-only --dry-run works without wdmch-install.conf or rootfs tarballs"

# 5. Live verona-tool integration test on 64 GiB sparse GPT image (runs in Linux CI)
if command -v sfdisk >/dev/null 2>&1 && [ -x "${VERONA_TEST_BIN:-}" ]; then
    LIVE_IMG="${TMP_DIR}/live-monarch-64g.img"
    truncate -s 64G "$LIVE_IMG"
    wdmch_config_set_defaults
    wdmch_layout_compute $((64 * 2097152))
    wdmch_layout_emit_sfdisk | sfdisk "$LIVE_IMG" >/dev/null
    python3 "${REPO_ROOT}/builder/gen-clean-fwtable.py" -o "${TMP_DIR}/fwtable.bin" >/dev/null
    dd if="${TMP_DIR}/fwtable.bin" of="$LIVE_IMG" bs=512 seek=34 conv=notrunc status=none

    LIVE_ROOT="${TMP_DIR}/live-root"
    mkdir -p "${LIVE_ROOT}/lib/modules/6.18.59/kernel" "${LIVE_ROOT}/etc" "${LIVE_ROOT}/usr/local/sbin"
    printf 'WDMCH_KERNEL_RELEASE="6.18.59"\nWDMCH_KIT_TAG="v0.1.0"\n' > "${LIVE_ROOT}/etc/wdmch-release"

    # Pre-seed initial 6.18.59 boot slots (matching a real installed WDMCH disk)
    TREE_59="${TMP_DIR}/tree-59"
    make_stub_usb_tree "$TREE_59" "6.18.59"
    "$VERONA_TEST_BIN" --platform monarch --device "$LIVE_IMG" \
        --write --kernel="${TREE_59}/sata.uImage" \
        --write --dtb="${TREE_59}/rescue.sata.dtb" \
        --write --rootfs="${TREE_59}/payload/sataboot-rootfs.bin" >/dev/null

    WDMCH_FAKE_UNAME_R="6.18.59" ALLOW_FILE_TARGET=1 \
        sh "${REPO_ROOT}/installer/wdmch-update.sh" \
        --from-usb "$UPD_TAR" --device "$LIVE_IMG" --root-dir "$LIVE_ROOT" \
        --verona-bin "$VERONA_TEST_BIN" --yes >/dev/null

    "$VERONA_TEST_BIN" --platform monarch --device "$LIVE_IMG" --list | grep -q '13' || fail "Live verona-tool list missing 13-byte kernel size"
    for bf in fwtable.img sata.uImage rescue.sata.dtb sataboot-rootfs.bin; do
        [ -s "${LIVE_ROOT}/var/backups/wdmch-boot/latest/${bf}" ] || fail "Live backup missing/empty ${bf}"
    done

    WDMCH_FAKE_UNAME_R="6.18.65" ALLOW_FILE_TARGET=1 \
        sh "${REPO_ROOT}/installer/wdmch-update.sh" \
        --rollback --device "$LIVE_IMG" --root-dir "$LIVE_ROOT" \
        --verona-bin "$VERONA_TEST_BIN" --yes >/dev/null
    grep -q 'WDMCH_KERNEL_RELEASE="6.18.59"' "${LIVE_ROOT}/etc/wdmch-release" || fail "Live rollback failed"
    ok "Live verona-tool verified real boot-update flashing, backup & rollback on 64 GiB GPT image!"
else
    printf '  SKIP: VERONA_TEST_BIN/sfdisk not set locally (runs automatically in Linux CI)\n'
fi

printf '[test-wdmch-update] %d tests passed.\n' "$PASS"
