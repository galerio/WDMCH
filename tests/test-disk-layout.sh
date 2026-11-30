#!/usr/bin/env bash
# Automated test suite for installer/lib/disk-layout.sh (GPT + Adaptive SSD/HDD Over-Provisioning).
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

assert_aligned() {
    local val="$1"
    local label="$2"
    [ $((val % 2048)) -eq 0 ] || fail "${label} (${val}) is NOT 1 MiB (2048-sector) aligned"
}

printf '[test-disk-layout] Running tests...\n'

# 1. 64 GiB SSD with default auto config -> 15% OP, blkdiscard=yes, fstrim=yes
wdmch_config_set_defaults
TOTAL_64G=$((64 * 2097152))
wdmch_layout_compute "$TOTAL_64G" "ssd" "rotational=0"
[ "$LAYOUT_DISK_TYPE" = "ssd" ]            || fail "Expected ssd disk type"
[ "$LAYOUT_OP_EFFECTIVE_PCT" -eq 15 ]      || fail "Expected auto SSD OP=15%"
[ "$LAYOUT_BLKDISCARD_EFFECTIVE" = "yes" ] || fail "Expected auto blkdiscard=yes on SSD"
[ "$LAYOUT_FSTRIM_EFFECTIVE" = "yes" ]     || fail "Expected auto fstrim=yes on SSD"
[ "$LAYOUT_ROOT_PART" -eq 19 ]             || fail "Expected root on p19"
[ "$LAYOUT_SWAP_PART" -eq 0 ]              || fail "Expected no swap partition"
[ "$LAYOUT_DATA_PART" -eq 20 ]             || fail "Expected data on p20"
assert_aligned "$LAYOUT_ROOT_START" "64G root start"
assert_aligned "$LAYOUT_ROOT_SIZE"  "64G root size"
assert_aligned "$LAYOUT_DATA_START" "64G data start"
assert_aligned "$LAYOUT_DATA_SIZE"  "64G data size"
[ "$LAYOUT_OP_ACTUAL_PCT_X10" -ge 150 ]    || fail "64G actual OP < 15.0% (got ${LAYOUT_OP_ACTUAL_PCT_X10})"
ok "64 GiB SSD default auto layout -> 15% OP + blkdiscard=yes + fstrim=yes + 1 MiB alignment"

# 2. 250 GB (~232.9 GiB) SSD mimicking production layout: 25G root + 3G swap + 100G fixed data
wdmch_config_set_defaults
ROOT_SIZE_GB=25
SWAP_SIZE_GB=3
DATA_SIZE_GB=100
OVERPROVISION_PCT=15
TOTAL_250GB=488397168  # Exact sector count of standard 250 GB SATA SSD (232.89 GiB)
wdmch_layout_compute "$TOTAL_250GB" "ssd"
[ "$LAYOUT_ROOT_PART" -eq 19 ] || fail "Expected root on p19"
[ "$LAYOUT_SWAP_PART" -eq 20 ] || fail "Expected swap on p20"
[ "$LAYOUT_DATA_PART" -eq 21 ] || fail "Expected data on p21"
assert_aligned "$LAYOUT_ROOT_START" "250GB root start"
assert_aligned "$LAYOUT_SWAP_START" "250GB swap start"
assert_aligned "$LAYOUT_DATA_START" "250GB data start"
# Actual unallocated OP should be ~104.6 GiB (~44.9%)
[ "$LAYOUT_OP_ACTUAL_PCT_X10" -ge 440 ] || fail "250GB fixed layout expected >=44% actual OP (got ${LAYOUT_OP_ACTUAL_PCT_X10})"
ok "250 GB SSD fixed 25G+3G+100G preserves ~45% unallocated Over-Provisioning"

# 3. Fixed OVERPROVISION_GB overrides OVERPROVISION_PCT
wdmch_config_set_defaults
ROOT_SIZE_GB=20
DATA_SIZE_GB="auto"
OVERPROVISION_PCT=5
OVERPROVISION_GB=40
TOTAL_120G=$((120 * 2097152))
wdmch_layout_compute "$TOTAL_120G" "ssd"
op_gib=$((LAYOUT_OP_ACTUAL_SECTORS / 2097152))
[ "$op_gib" -ge 40 ] || fail "Expected >= 40 GiB OP, got ${op_gib} GiB"
ok "OVERPROVISION_GB=40 overrides OVERPROVISION_PCT cleanly"

# 4. DATA_FS=none creates root-only (+ optional swap) and leaves rest unpartitioned
wdmch_config_set_defaults
ROOT_SIZE_GB=24
DATA_FS="none"
OVERPROVISION_PCT=10
wdmch_layout_compute "$TOTAL_120G" "ssd"
[ "$LAYOUT_DATA_PART" -eq 0 ]  || fail "Expected no data partition when DATA_FS=none"
[ "$LAYOUT_LAST_PART" -eq 19 ] || fail "Expected last partition p19"
ok "DATA_FS=none creates root-only layout with maximum unallocated OP"

# 5. 1 TiB SSD 64-bit arithmetic overflow check
wdmch_config_set_defaults
ROOT_SIZE_GB=30
DATA_SIZE_GB="auto"
OVERPROVISION_PCT=10
TOTAL_1TB=$((1024 * 2097152))
wdmch_layout_compute "$TOTAL_1TB" "ssd"
[ "$LAYOUT_DATA_SIZE" -gt $((800 * 2097152)) ] || fail "1 TiB data partition unexpectedly small"
[ "$LAYOUT_OP_ACTUAL_PCT_X10" -ge 100 ]        || fail "1 TiB actual OP < 10%"
ok "1 TiB SSD 64-bit sector math succeeds without overflow"

# 6. 4 TB mechanical NAS HDD (auto-detected) -> 0% OP, full capacity, blkdiscard=no, fstrim=no
wdmch_config_set_defaults
TOTAL_4TB_HDD=7814037168  # Exact sector count of standard 4 TB SATA HDD (~3726 GiB)
wdmch_layout_compute "$TOTAL_4TB_HDD" "hdd" "rotational=1"
[ "$LAYOUT_DISK_TYPE" = "hdd" ]                  || fail "Expected hdd disk type"
[ "$LAYOUT_OP_EFFECTIVE_PCT" -eq 0 ]             || fail "Expected auto HDD OP=0%"
[ "$LAYOUT_BLKDISCARD_EFFECTIVE" = "no" ]        || fail "Expected auto blkdiscard=no on HDD"
[ "$LAYOUT_FSTRIM_EFFECTIVE" = "no" ]            || fail "Expected auto fstrim=no on HDD"
[ -z "$LAYOUT_OP_WARNING" ]                      || fail "Unexpected OP warning on default auto HDD"
[ "$LAYOUT_OP_ACTUAL_PCT_X10" -eq 0 ]            || fail "4 TB HDD should have 0.0% unallocated tail (got ${LAYOUT_OP_ACTUAL_PCT_X10})"
[ "$LAYOUT_DATA_SIZE" -gt $((3700 * 2097152)) ]  || fail "4 TB HDD WDMCH_DATA should exceed 3700 GiB"
assert_aligned "$LAYOUT_ROOT_START" "4TB HDD root start"
assert_aligned "$LAYOUT_DATA_START" "4TB HDD data start"
assert_aligned "$LAYOUT_DATA_SIZE"  "4TB HDD data size"
ok "4 TB mechanical NAS HDD auto-allocates full capacity (~3705 GiB, 0% OP, no TRIM, 4K/1MiB aligned)"

# 7. 16 TB mechanical NAS HDD (forced DISK_TYPE=hdd) 64-bit arithmetic overflow check
wdmch_config_set_defaults
DISK_TYPE="hdd"
TOTAL_16TB_HDD=31251759104  # Standard 16 TB SATA HDD (~14901 GiB)
wdmch_layout_compute "$TOTAL_16TB_HDD" "unknown"
[ "$LAYOUT_DISK_TYPE" = "hdd" ]                  || fail "Expected forced hdd disk type"
[ "$LAYOUT_OP_ACTUAL_PCT_X10" -eq 0 ]            || fail "16 TB HDD actual OP should be 0.0%"
[ "$LAYOUT_DATA_SIZE" -gt $((14800 * 2097152)) ] || fail "16 TB HDD WDMCH_DATA should exceed 14800 GiB"
assert_aligned "$LAYOUT_DATA_START" "16TB HDD data start"
assert_aligned "$LAYOUT_DATA_SIZE"  "16TB HDD data size"
ok "16 TB mechanical NAS HDD 64-bit math allocates >14800 GiB cleanly without overflow"

# 8. Explicit OVERPROVISION_PCT=15 on mechanical HDD honors value AND emits warning
wdmch_config_set_defaults
OVERPROVISION_PCT=15
wdmch_layout_compute "$TOTAL_4TB_HDD" "hdd" "rotational=1"
[ "$LAYOUT_OP_ACTUAL_PCT_X10" -ge 150 ] || fail "Explicit 15% OP on HDD should be honored"
[ -n "$LAYOUT_OP_WARNING" ]             || fail "Explicit OP > 0 on HDD MUST emit a warning"
ok "Explicit OVERPROVISION_PCT=15 on HDD is honored with explicit capacity warning"

# 9. Explicit OVERPROVISION_PCT=0 on SSD honors value, keeps blkdiscard=yes, emits longevity note
wdmch_config_set_defaults
OVERPROVISION_PCT=0
wdmch_layout_compute "$TOTAL_250GB" "ssd" "rotational=0"
[ "$LAYOUT_OP_ACTUAL_PCT_X10" -eq 0 ]      || fail "Explicit 0% OP on SSD should be honored"
[ "$LAYOUT_BLKDISCARD_EFFECTIVE" = "yes" ] || fail "Auto blkdiscard should remain yes on SSD"
[ -n "$LAYOUT_OP_NOTE" ]                   || fail "Explicit 0% OP on SSD should emit a longevity note"
ok "Explicit OVERPROVISION_PCT=0 on SSD is honored while preserving TRIM & longevity note"

# 10. Impossible layouts must fail cleanly
wdmch_config_set_defaults
ROOT_SIZE_GB=20
OVERPROVISION_PCT=20
TOTAL_16G=$((16 * 2097152))
if wdmch_layout_compute "$TOTAL_16G" "ssd" 2>/dev/null; then
    fail "16 GiB SSD with 20 GiB root must fail"
fi
ROOT_SIZE_GB=20
DATA_SIZE_GB=45
OVERPROVISION_PCT=20
if wdmch_layout_compute "$TOTAL_64G" "ssd" 2>/dev/null; then
    fail "Fixed DATA_SIZE_GB violating 20% OP floor on 64 GiB SSD must fail"
fi
ok "Oversubscribed / OP-violating layouts are cleanly rejected"

# 11. Real sfdisk integration test on sparse 64 GiB SSD and 4 TiB NAS HDD (when sfdisk is present)
if command -v sfdisk >/dev/null 2>&1 && command -v truncate >/dev/null 2>&1; then
    wdmch_config_set_defaults
    IMG="${TMP_DIR}/virtual-64g-ssd.img"
    truncate -s 64G "$IMG"
    wdmch_layout_compute $((64 * 2097152)) "ssd"
    wdmch_layout_emit_sfdisk | sfdisk "$IMG" >/dev/null
    dump="$(sfdisk -d "$IMG")"
    printf '%s\n' "$dump" | grep -q 'name="FW_TABLE"'                   || fail "sfdisk SSD missing FW_TABLE"
    printf '%s\n' "$dump" | grep -q 'name="CONFIG".*GUID:63'            || fail "sfdisk SSD missing CONFIG GUID:63"
    printf '%s\n' "$dump" | grep -q 'start= *499712.*name="WDMCH_ROOT"' || fail "sfdisk SSD missing aligned WDMCH_ROOT at 499712"
    printf '%s\n' "$dump" | grep -q 'name="WDMCH_DATA"'                 || fail "sfdisk SSD missing WDMCH_DATA"

    wdmch_config_set_defaults
    DISK_TYPE="hdd"
    IMG_HDD="${TMP_DIR}/virtual-4t-hdd.img"
    truncate -s 4T "$IMG_HDD"
    wdmch_layout_compute $((4 * 2147483648)) "hdd"
    wdmch_layout_emit_sfdisk | sfdisk "$IMG_HDD" >/dev/null
    dump_hdd="$(sfdisk -d "$IMG_HDD")"
    printf '%s\n' "$dump_hdd" | grep -q 'start= *499712.*name="WDMCH_ROOT"' || fail "sfdisk 4T HDD missing WDMCH_ROOT"
    printf '%s\n' "$dump_hdd" | grep -q 'name="WDMCH_DATA"'                 || fail "sfdisk 4T HDD missing WDMCH_DATA"
    ok "Live sfdisk GPT creation verified on BOTH 64 GiB SSD and 4 TiB NAS HDD sparse images"
else
    printf '  SKIP: sfdisk not available on this host (runs automatically in Linux CI)\n'
fi

printf '[test-disk-layout] %d tests passed.\n' "$PASS"
