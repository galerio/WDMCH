#!/usr/bin/env bash
# Package a compact, self-contained WDMCH boot/kernel update archive
# (wdmch-boot-update-<tag>.tar.xz) from an assembled USB tree.
#
# Contains ONLY boot & kernel artifacts (zero rootfs tarballs):
#   - sata.uImage
#   - rescue.sata.dtb
#   - sataboot-rootfs.bin
#   - modules.tar.xz
#   - rescue.root.sata.cpio.gz_pad.img (exact 4,194,304 bytes, for optional --include-gold)
#   - verona-tool
#   - wdmch-update
#   - manifest.json
#   - SHA256SUMS
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=config/sources.lock.env
. "${REPO_ROOT}/config/sources.lock.env"

USB_TREE_DIR="${1:-${REPO_ROOT}/dist/usb-tree}"
OUT_DIR="${2:-${REPO_ROOT}/dist}"
RELEASE_TAG="${3:-${KERNEL_TAG}}"

if [ ! -d "$USB_TREE_DIR" ]; then
    printf 'ERROR: USB tree directory not found: %s\n' "$USB_TREE_DIR" >&2
    exit 1
fi
USB_TREE_DIR="$(cd -- "$USB_TREE_DIR" && pwd)"
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd -- "$OUT_DIR" && pwd)"

UPDATER_SRC="${USB_TREE_DIR}/payload/wdmch-update"
if [ ! -s "$UPDATER_SRC" ]; then
    UPDATER_SRC="${REPO_ROOT}/installer/wdmch-update.sh"
fi

for req in \
    "${USB_TREE_DIR}/sata.uImage" \
    "${USB_TREE_DIR}/rescue.sata.dtb" \
    "${USB_TREE_DIR}/rescue.root.sata.cpio.gz_pad.img" \
    "${USB_TREE_DIR}/payload/sataboot-rootfs.bin" \
    "${USB_TREE_DIR}/payload/modules.tar.xz" \
    "${USB_TREE_DIR}/payload/verona-tool" \
    "$UPDATER_SRC"
do
    if [ ! -s "$req" ]; then
        printf 'ERROR: Missing or empty required boot-update artifact: %s\n' "$req" >&2
        exit 1
    fi
done

rescue_bytes="$(wc -c < "${USB_TREE_DIR}/rescue.root.sata.cpio.gz_pad.img" | tr -d '[:space:]')"
if [ "$rescue_bytes" -ne 4194304 ]; then
    printf 'ERROR: rescue.root.sata.cpio.gz_pad.img is %s bytes (must be exact 4194304)\n' "$rescue_bytes" >&2
    exit 1
fi

STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

cp -a "${USB_TREE_DIR}/sata.uImage"                     "${STAGE_DIR}/sata.uImage"
cp -a "${USB_TREE_DIR}/rescue.sata.dtb"                 "${STAGE_DIR}/rescue.sata.dtb"
cp -a "${USB_TREE_DIR}/rescue.root.sata.cpio.gz_pad.img" "${STAGE_DIR}/rescue.root.sata.cpio.gz_pad.img"
cp -a "${USB_TREE_DIR}/payload/sataboot-rootfs.bin"     "${STAGE_DIR}/sataboot-rootfs.bin"
cp -a "${USB_TREE_DIR}/payload/modules.tar.xz"          "${STAGE_DIR}/modules.tar.xz"
cp -a "${USB_TREE_DIR}/payload/verona-tool"             "${STAGE_DIR}/verona-tool"
cp -a "$UPDATER_SRC"                                    "${STAGE_DIR}/wdmch-update"
chmod 0755 "${STAGE_DIR}/verona-tool" "${STAGE_DIR}/wdmch-update"

cat > "${STAGE_DIR}/manifest.json" <<EOF
{
  "format_version": 1,
  "project": "galerio/WDMCH",
  "release_tag": "${RELEASE_TAG}",
  "kernel_tag": "${KERNEL_TAG}",
  "kernel_release": "${KERNEL_RELEASE}",
  "kernel_commit": "${KERNEL_COMMIT}",
  "verona_tag": "${VERONA_TAG}",
  "verona_commit": "${VERONA_COMMIT}"
}
EOF

(
    cd "$STAGE_DIR"
    sha256sum \
        sata.uImage \
        rescue.sata.dtb \
        sataboot-rootfs.bin \
        modules.tar.xz \
        rescue.root.sata.cpio.gz_pad.img \
        verona-tool \
        wdmch-update \
        manifest.json > SHA256SUMS
)

OUT_TAR="${OUT_DIR}/wdmch-boot-update-${RELEASE_TAG}.tar.xz"
TMP_TAR="${STAGE_DIR}/out.tar"

if command -v xz >/dev/null 2>&1; then
    if tar --numeric-owner --sort=name -C "$STAGE_DIR" -cf "$TMP_TAR" \
        sata.uImage rescue.sata.dtb sataboot-rootfs.bin modules.tar.xz \
        rescue.root.sata.cpio.gz_pad.img verona-tool wdmch-update manifest.json SHA256SUMS 2>/dev/null; then
        :
    else
        tar -C "$STAGE_DIR" -cf "$TMP_TAR" \
            sata.uImage rescue.sata.dtb sataboot-rootfs.bin modules.tar.xz \
            rescue.root.sata.cpio.gz_pad.img verona-tool wdmch-update manifest.json SHA256SUMS
    fi
    xz -9 -f "$TMP_TAR"
    mv "${TMP_TAR}.xz" "$OUT_TAR"
else
    # Fallback for hosts without standalone `xz` binary (uses Python stdlib tarfile + lzma)
    PYTHON_BIN=""
    for cand in python3 python; do
        if "$cand" --version >/dev/null 2>&1; then
            PYTHON_BIN="$cand"
            break
        fi
    done
    if [ -z "$PYTHON_BIN" ]; then
        printf 'ERROR: Neither xz nor python3 is available to compress %s\n' "$OUT_TAR" >&2
        exit 1
    fi
    "$PYTHON_BIN" - "$STAGE_DIR" "$OUT_TAR" <<'PYEOF'
import os, sys, tarfile

stage_dir, out_tar = sys.argv[1], sys.argv[2]
files = [
    "sata.uImage",
    "rescue.sata.dtb",
    "sataboot-rootfs.bin",
    "modules.tar.xz",
    "rescue.root.sata.cpio.gz_pad.img",
    "verona-tool",
    "wdmch-update",
    "manifest.json",
    "SHA256SUMS",
]
with tarfile.open(out_tar, "w:xz", preset=9) as tf:
    for name in sorted(files):
        tf.add(os.path.join(stage_dir, name), arcname=name)
PYEOF
fi

(
    cd "$OUT_DIR"
    sha256sum "$(basename "$OUT_TAR")" > "$(basename "$OUT_TAR").sha256"
)

printf '[boot-update] Packaged %s (%s bytes)\n' "$OUT_TAR" "$(wc -c < "$OUT_TAR" | tr -d '[:space:]')"
