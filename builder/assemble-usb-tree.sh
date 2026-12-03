#!/usr/bin/env bash
# Assemble the complete FAT32 USB staging tree in dist/usb-tree/.
# Note: vendor-blobs/ is OPTIONAL during open-source CI builds (so CI never
# handles proprietary WD blobs), and included automatically when present locally.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=config/sources.lock.env
. "${REPO_ROOT}/config/sources.lock.env"

BUILD_DIR="${1:-${REPO_ROOT}/build}"
DIST_DIR="${2:-${REPO_ROOT}/dist}"
VENDOR_DIR="${3:-${REPO_ROOT}/vendor-blobs}"

mkdir -p "$BUILD_DIR" "$DIST_DIR"
BUILD_DIR="$(cd -- "$BUILD_DIR" && pwd)"
DIST_DIR="$(cd -- "$DIST_DIR" && pwd)"

TREE="${DIST_DIR}/usb-tree"
rm -rf "$TREE"
mkdir -p "${TREE}/payload/rootfs" "${TREE}/payload/provisioning" "${TREE}/payload/clean-boot" "${TREE}/payload/vendor-blobs"

# Fixed root-level bootloader filenames (NO boot/ subdirectory!)
cp -a "${BUILD_DIR}/upstream/sata.uImage"              "${TREE}/sata.uImage"
cp -a "${BUILD_DIR}/upstream/rescue.sata.dtb"          "${TREE}/rescue.sata.dtb"
cp -a "${BUILD_DIR}/rescue.root.sata.cpio.gz_pad.img"  "${TREE}/rescue.root.sata.cpio.gz_pad.img"

# Editable config template at USB root
if [ -f "${REPO_ROOT}/config/wdmch-install.conf" ]; then
    cp -a "${REPO_ROOT}/config/wdmch-install.conf" "${TREE}/wdmch-install.conf"
else
    cp -a "${REPO_ROOT}/config/wdmch-install.conf.example" "${TREE}/wdmch-install.conf"
fi
if [ -f "${REPO_ROOT}/config/authorized_keys" ]; then
    cp -a "${REPO_ROOT}/config/authorized_keys" "${TREE}/authorized_keys"
fi

# Clean-room open-source boot metadata (100% blob-free default!)
cp -a "${BUILD_DIR}/clean-boot/fwtable-clean.bin"  "${TREE}/payload/clean-boot/fwtable-clean.bin"
cp -a "${BUILD_DIR}/clean-boot/config-part.img.xz" "${TREE}/payload/clean-boot/config-part.img.xz"

# Payload artifacts
cp -a "${BUILD_DIR}/sataboot-rootfs.bin"         "${TREE}/payload/sataboot-rootfs.bin"
cp -a "${BUILD_DIR}/upstream/modules.tar.xz"     "${TREE}/payload/modules.tar.xz"
cp -a "${BUILD_DIR}/upstream/verona-tool"        "${TREE}/payload/verona-tool"
cp -a "${REPO_ROOT}/installer/wdmch-update.sh"   "${TREE}/payload/wdmch-update"
chmod 0755 "${TREE}/payload/verona-tool" "${TREE}/payload/wdmch-update"

for distro in debian13 alpine324; do
    if [ -f "${BUILD_DIR}/${distro}-arm64.tar.xz" ]; then
        cp -a "${BUILD_DIR}/${distro}-arm64.tar.xz" "${TREE}/payload/rootfs/${distro}-arm64.tar.xz"
    fi
done

cp -a "${REPO_ROOT}/provisioning/." "${TREE}/payload/provisioning/"

if [ -d "$VENDOR_DIR" ] && [ -f "${VENDOR_DIR}/fwtable1.bin" ]; then
    for f in fwtable1.bin 7.img 9.img 10.img 11.img 12.img 13.img 14.img 15.img 16.img 17.img 18.img; do
        if [ -f "${VENDOR_DIR}/${f}" ]; then
            cp -a "${VENDOR_DIR}/${f}" "${TREE}/payload/vendor-blobs/${f}"
        fi
    done
    printf '[assemble] Included optional local vendor-blobs from %s\n' "$VENDOR_DIR"
else
    cat > "${TREE}/payload/vendor-blobs/README.txt" <<'EOF'
OPTIONAL FALLBACK DIRECTORY — NOT REQUIRED!
By default, WDMCH installs 100% blob-free using payload/clean-boot/
(clean-room VERONA FW_TABLE + FAT32 CONFIG partition + open-source GOLD rescue).
Only populate this folder if you explicitly want --use-vendor-blobs mode.
See docs/BLOB-FREE-BOOT.md and docs/VENDOR-BLOBS.md for details.
EOF
    printf '[assemble] 100%% blob-free USB tree assembled (clean-boot included).\n'
fi

# Verify bootloader contract before checksums
rescue_size="$(stat -c '%s' "${TREE}/rescue.root.sata.cpio.gz_pad.img")"
if [ "$rescue_size" -ne 4194304 ]; then
    printf 'ERROR: rescue.root.sata.cpio.gz_pad.img is %d bytes (must be exact 4194304)\n' "$rescue_size" >&2
    exit 1
fi

(
    cd "$TREE"
    sha256sum sata.uImage rescue.sata.dtb rescue.root.sata.cpio.gz_pad.img \
              payload/sataboot-rootfs.bin payload/modules.tar.xz payload/verona-tool \
              payload/wdmch-update \
              payload/clean-boot/fwtable-clean.bin payload/clean-boot/config-part.img.xz > SHA256SUMS
)

cat > "${TREE}/manifest.json" <<EOF
{
  "project": "galerio/WDMCH",
  "kernel_tag": "${KERNEL_TAG}",
  "kernel_release": "${KERNEL_RELEASE}",
  "kernel_commit": "${KERNEL_COMMIT}",
  "verona_tag": "${VERONA_TAG}",
  "verona_commit": "${VERONA_COMMIT}",
  "debian_suite": "${DEBIAN_SUITE}",
  "alpine_release": "${ALPINE_RELEASE}"
}
EOF

printf '[assemble] USB staging tree ready at %s\n' "$TREE"
