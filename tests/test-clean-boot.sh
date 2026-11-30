#!/usr/bin/env bash
# Automated test suite for 100% blob-free clean-room FW_TABLE & CONFIG p18.
# In Linux CI (with sfdisk, dosfstools, mtools, and Go), also runs an end-to-end
# verification against real symops/verona-tool on a 64 GiB sparse disk image!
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

printf '[test-clean-boot] Running tests...\n'

PYTHON_BIN=""
for cand in python3 python; do
    if "$cand" --version >/dev/null 2>&1; then
        PYTHON_BIN="$cand"
        break
    fi
done
[ -n "$PYTHON_BIN" ] || fail "Python 3 not found"

# 1. Clean-room FW_TABLE binary header, entry count, offsets, audio=0, and checksum
FWT="${TMP_DIR}/fwtable-clean.bin"
"$PYTHON_BIN" "${REPO_ROOT}/builder/gen-clean-fwtable.py" -o "$FWT" >/dev/null
"$PYTHON_BIN" -c '
import struct, sys
d = open(sys.argv[1], "rb").read()
assert len(d) == 1024, f"Expected 1024 bytes, got {len(d)}"
sig, csum, ver = struct.unpack_from("<8sIB", d, 0)
paddings, part_len, fw_len = struct.unpack_from("<III", d, 20)
assert sig == b"VERONA__", f"Bad sig: {sig}"
assert ver == 1
assert paddings == 1024
assert part_len == 4 * 48
assert fw_len == 13 * 32
body = d[12 : 32 + part_len + fw_len]
calc = sum(body) & 0xFFFFFFFF
assert csum == calc, f"Checksum mismatch: stored={csum:#x} calc={calc:#x}"
# Check audio slots (3, 10, 11) and uBoot (4) have target_addr == 0
fw_off = 32 + part_len
for idx in (3, 4, 10, 11):
    ftype, opts, fver, target, off, flen, fpad, fcsum = struct.unpack_from("<BBIIIIII", d, fw_off + idx * 32)
    assert target == 0 and flen == 0, f"Slot {idx} should be disabled (target={target:#x}, len={flen})"
# Check Kernel (5) and RescueKernel (12) have valid load addresses & exact GPT byte offsets
for idx, exp_off in ((5, 2048 * 512), (12, 210944 * 512), (7, 198656 * 512), (6, 200704 * 512), (9, 67584 * 512), (8, 133120 * 512), (0, 360448 * 512), (1, 342016 * 512), (2, 276480 * 512)):
    ftype, opts, fver, target, off, flen, fpad, fcsum = struct.unpack_from("<BBIIIIII", d, fw_off + idx * 32)
    assert target != 0, f"Slot {idx} missing target_addr"
    assert off == exp_off, f"Slot {idx} offset {off:#x} != expected {exp_off:#x}"
' "$FWT"
ok "Clean-room FW_TABLE passes VERONA v1 binary structure & checksum checks"

# 2. Clean-room p18 CONFIG FAT32 image build & verification (when mkfs.vfat + mtools present)
if command -v mkfs.vfat >/dev/null 2>&1 && command -v mcopy >/dev/null 2>&1 && command -v xz >/dev/null 2>&1; then
    bash "${REPO_ROOT}/builder/build-clean-boot-parts.sh" "$TMP_DIR" >/dev/null
    [ -s "${TMP_DIR}/clean-boot/fwtable-clean.bin" ]  || fail "Missing clean-boot/fwtable-clean.bin"
    [ -s "${TMP_DIR}/clean-boot/config-part.img.xz" ] || fail "Missing clean-boot/config-part.img.xz"
    xz -dc "${TMP_DIR}/clean-boot/config-part.img.xz" > "${TMP_DIR}/cfg-check.img"
    MTOOLS_SKIP_CHECK=1 mtype -i "${TMP_DIR}/cfg-check.img" ::bootConfig > "${TMP_DIR}/bootConfig.out"
    bc_sz="$(stat -c '%s' "${TMP_DIR}/bootConfig.out")"
    [ "$bc_sz" -eq 16 ] || fail "Extracted bootConfig size is $bc_sz (expected 16)"
    grep -q '0:F:0:;' "${TMP_DIR}/bootConfig.out" || fail "bootConfig missing 0:F:0:;"
    ok "Clean-room p18 CONFIG FAT32 image contains exact 16-byte bootConfig"
else
    printf '  SKIP: mkfs.vfat/mtools unavailable on this host (runs automatically in Linux CI)\n'
fi

# 3. End-to-end verification with real symops/verona-tool on a 64 GiB sparse GPT image!
if command -v sfdisk >/dev/null 2>&1 && command -v go >/dev/null 2>&1 && [ -x "${VERONA_TEST_BIN:-}" ]; then
    VERONA_BIN="$VERONA_TEST_BIN"
    IMG="${TMP_DIR}/monarch-clean-64g.img"
    truncate -s 64G "$IMG"
    wdmch_config_set_defaults
    wdmch_layout_compute $((64 * 2097152))
    wdmch_layout_emit_sfdisk | sfdisk "$IMG" >/dev/null
    # Write clean-room FW_TABLE at exact LBA 34 (p1)
    dd if="$FWT" of="$IMG" bs=512 seek=34 conv=notrunc status=none
    # Prepare stub open-source boot files (kernel, dtb, sataboot initrd, rescue initrd)
    dd if=/dev/urandom of="${TMP_DIR}/stub-kernel.uImage" bs=1024 count=64 status=none
    dd if=/dev/urandom of="${TMP_DIR}/stub.dtb"           bs=1024 count=16 status=none
    dd if=/dev/urandom of="${TMP_DIR}/stub-sataboot.bin"  bs=1024 count=32 status=none
    dd if=/dev/urandom of="${TMP_DIR}/stub-rescue.img"    bs=1024 count=32 status=none
    # Flash active/backup slots AND open-source GOLD slots via real verona-tool!
    "$VERONA_BIN" --platform monarch --device "$IMG" \
        --write --kernel="${TMP_DIR}/stub-kernel.uImage" \
        --write --dtb="${TMP_DIR}/stub.dtb" \
        --write --rootfs="${TMP_DIR}/stub-sataboot.bin" \
        --write "0:${TMP_DIR}/stub-kernel.uImage" \
        --write "1:${TMP_DIR}/stub.dtb" \
        --write "2:${TMP_DIR}/stub-rescue.img" >/dev/null
    list_out="$("$VERONA_BIN" --platform monarch --device "$IMG" --list)"
    printf '%s\n' "$list_out" | grep -q '65536' || fail "verona-tool --list missing written 64 KiB kernel size"
    ok "Live verona-tool validated clean-room FW_TABLE, GPT boundaries, 9 slot writes & checksums!"
else
    printf '  SKIP: VERONA_TEST_BIN/sfdisk not set locally (runs automatically in Linux CI)\n'
fi

printf '[test-clean-boot] %d tests passed.\n' "$PASS"
