#!/usr/bin/env bash
# Extract and SHA-256 verify user-supplied WD Monarch vendor firmware blobs
# (fwtable1.bin, 7.img, 9.img..18.img) from a local .7z archive or directory
# into vendor-blobs/ (gitignored — never committed to Git).
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=config/sources.lock.env
. "${REPO_ROOT}/config/sources.lock.env"

SRC="${1:-}"
OUT_DIR="${2:-${REPO_ROOT}/vendor-blobs}"

if [ -z "$SRC" ]; then
    cat >&2 <<EOF
Usage: $(basename "$0") <archive.7z | backup-directory> [output-dir]

Extracts and verifies p1 (fwtable1.bin) and p7, p9..p18 (<N>.img) into
vendor-blobs/ for local USB stick assembly.
EOF
    exit 1
fi

mkdir -p "$OUT_DIR"
REQUIRED=(fwtable1.bin 7.img 9.img 10.img 11.img 12.img 13.img 14.img 15.img 16.img 17.img 18.img)

if [ -d "$SRC" ]; then
    for f in "${REQUIRED[@]}"; do
        if [ -f "${SRC}/${f}" ]; then
            cp -a "${SRC}/${f}" "${OUT_DIR}/${f}"
        elif [ -f "${SRC}/linux/${f}" ]; then
            cp -a "${SRC}/linux/${f}" "${OUT_DIR}/${f}"
        else
            printf 'ERROR: Missing %s in %s\n' "$f" "$SRC" >&2
            exit 1
        fi
    done
elif [ -f "$SRC" ]; then
    tmp_dir="$(mktemp -d)"
    trap 'rm -rf "$tmp_dir"' EXIT
    if command -v 7z >/dev/null 2>&1; then
        7z x -y "-o${tmp_dir}" "$SRC" linux/fwtable1.bin linux/7.img linux/9.img \
            linux/10.img linux/11.img linux/12.img linux/13.img linux/14.img \
            linux/15.img linux/16.img linux/17.img linux/18.img >/dev/null
    else
        tar -xf "$SRC" -C "$tmp_dir" linux/fwtable1.bin linux/7.img linux/9.img \
            linux/10.img linux/11.img linux/12.img linux/13.img linux/14.img \
            linux/15.img linux/16.img linux/17.img linux/18.img
    fi
    for f in "${REQUIRED[@]}"; do
        cp -a "${tmp_dir}/linux/${f}" "${OUT_DIR}/${f}"
    done
else
    printf 'ERROR: Source not found: %s\n' "$SRC" >&2
    exit 1
fi

verify_blob() {
    local name="$1"
    local expected="$2"
    local got
    got="$(sha256sum "${OUT_DIR}/${name}" | awk '{print $1}')"
    if [ "$got" != "$expected" ]; then
        printf 'WARN: %s SHA-256 differs from reference (OK if dumped from your own unit):\n' "$name"
        printf '      got:      %s\n      expected: %s\n' "$got" "$expected"
    else
        printf '[blobs] Verified OK: %s\n' "$name"
    fi
}

verify_blob "fwtable1.bin" "$VENDOR_BLOB_FWTABLE_SHA256"
verify_blob "7.img"        "$VENDOR_BLOB_7_SHA256"
verify_blob "9.img"        "$VENDOR_BLOB_9_SHA256"
verify_blob "10.img"       "$VENDOR_BLOB_10_SHA256"
verify_blob "11.img"       "$VENDOR_BLOB_11_SHA256"
verify_blob "12.img"       "$VENDOR_BLOB_12_SHA256"
verify_blob "13.img"       "$VENDOR_BLOB_13_SHA256"
verify_blob "14.img"       "$VENDOR_BLOB_14_SHA256"
verify_blob "15.img"       "$VENDOR_BLOB_15_SHA256"
verify_blob "16.img"       "$VENDOR_BLOB_16_SHA256"
verify_blob "17.img"       "$VENDOR_BLOB_17_SHA256"
verify_blob "18.img"       "$VENDOR_BLOB_18_SHA256"

printf '[blobs] Vendor blobs staged in %s\n' "$OUT_DIR"
