#!/usr/bin/env bash
# Assemble the complete FAT32 USB staging tree in dist/usb-tree/.
# Note: vendor-blobs/ is OPTIONAL during open-source CI builds (so CI never
# handles proprietary WD blobs), and included automatically when present locally.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=config/sources.lock.env
. "${REPO_ROOT}/config/sources.lock.env"
# shellcheck source=builder/lib-verona-check.sh
. "${SCRIPT_DIR}/lib-verona-check.sh"

ALLOW_GLIBC_VERONA="${ALLOW_GLIBC_VERONA:-0}"
RELEASE_TAG="${RELEASE_TAG:-}"
POS_ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --allow-glibc-verona)
            ALLOW_GLIBC_VERONA=1
            shift
            ;;
        --release-tag)
            RELEASE_TAG="${2:-}"
            [ -n "$RELEASE_TAG" ] || { printf 'ERROR: --release-tag requires a value\n' >&2; exit 1; }
            shift 2
            ;;
        --)
            shift
            while [ $# -gt 0 ]; do
                POS_ARGS+=("$1")
                shift
            done
            ;;
        -*)
            printf 'ERROR: Unknown option: %s\n' "$1" >&2
            exit 1
            ;;
        *)
            POS_ARGS+=("$1")
            shift
            ;;
    esac
done

BUILD_DIR="${REPO_ROOT}/build"
DIST_DIR="${REPO_ROOT}/dist"
VENDOR_DIR="${REPO_ROOT}/vendor-blobs"
if [ ${#POS_ARGS[@]} -ge 1 ]; then BUILD_DIR="${POS_ARGS[0]}"; fi
if [ ${#POS_ARGS[@]} -ge 2 ]; then DIST_DIR="${POS_ARGS[1]}"; fi
if [ ${#POS_ARGS[@]} -ge 3 ]; then VENDOR_DIR="${POS_ARGS[2]}"; fi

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

if [ -s "${BUILD_DIR}/rescue-tools.tar.xz" ]; then
    cp -a "${BUILD_DIR}/rescue-tools.tar.xz" "${TREE}/payload/rescue-tools.tar.xz"
    printf '[assemble] Included offline ARM64 rescue-tools.tar.xz (sfdisk/lsblk/mkfs.ext4/mkfs.btrfs).\n'
fi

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

# Verify verona-tool ELF static linking (required for Alpine musl / BusyBox rescue)
verona_linking="$(wdmch_verona_linking "${TREE}/payload/verona-tool")"
case "$verona_linking" in
    static)
        verona_static_json="true"
        printf '[assemble] Verified payload/verona-tool is a statically linked ELF binary.\n'
        ;;
    dynamic)
        verona_static_json="false"
        if [ -f "${TREE}/payload/rootfs/alpine324-arm64.tar.xz" ] && [ "$ALLOW_GLIBC_VERONA" != "1" ]; then
            printf 'ERROR: payload/verona-tool is dynamically linked (glibc), which CANNOT execute on Alpine Linux (musl).\n' >&2
            printf 'Rebuild with Go (make fetch) so CGO_ENABLED=0 produces a static binary, or pass --allow-glibc-verona for Debian-only testing.\n' >&2
            exit 1
        fi
        printf '[assemble] WARN: payload/verona-tool is dynamically linked (glibc); Alpine Linux (musl) will not be able to run wdmch-update.\n' >&2
        ;;
    not-elf|missing)
        printf 'ERROR: payload/verona-tool is invalid (%s); expected a valid ARM64 ELF binary.\n' "$verona_linking" >&2
        exit 1
        ;;
    *)
        verona_static_json="null"
        printf '[assemble] WARN: Could not confirm ELF static linking of payload/verona-tool (%s).\n' "$verona_linking" >&2
        ;;
esac

zram_algos_json="$(wdmch_detect_zram_algos_json "${BUILD_DIR}/upstream/kernel-default.config")"

# Verify bootloader contract before checksums
rescue_size="$(stat -c '%s' "${TREE}/rescue.root.sata.cpio.gz_pad.img")"
if [ "$rescue_size" -ne 4194304 ]; then
    printf 'ERROR: rescue.root.sata.cpio.gz_pad.img is %d bytes (must be exact 4194304)\n' "$rescue_size" >&2
    exit 1
fi

# Write manifest.json BEFORE generating SHA256SUMS so manifest.json is covered too
{
    printf '{\n'
    printf '  "project": "galerio/WDMCH",\n'
    if [ -n "$RELEASE_TAG" ]; then
        printf '  "release_tag": "%s",\n' "$RELEASE_TAG"
    fi
    printf '  "kernel_tag": "%s",\n' "$KERNEL_TAG"
    printf '  "kernel_release": "%s",\n' "$KERNEL_RELEASE"
    printf '  "kernel_commit": "%s",\n' "$KERNEL_COMMIT"
    printf '  "verona_tag": "%s",\n' "$VERONA_TAG"
    printf '  "verona_commit": "%s",\n' "$VERONA_COMMIT"
    printf '  "verona_linking": "%s",\n' "$verona_linking"
    printf '  "verona_static": %s,\n' "$verona_static_json"
    printf '  "zram_algorithms": %s,\n' "$zram_algos_json"
    printf '  "debian_suite": "%s",\n' "$DEBIAN_SUITE"
    printf '  "alpine_release": "%s"\n' "$ALPINE_RELEASE"
    printf '}\n'
} > "${TREE}/manifest.json"

(
    cd "$TREE"
    sum_files=(
        sata.uImage
        rescue.sata.dtb
        rescue.root.sata.cpio.gz_pad.img
        payload/sataboot-rootfs.bin
        payload/modules.tar.xz
        payload/verona-tool
        payload/wdmch-update
        payload/clean-boot/fwtable-clean.bin
        payload/clean-boot/config-part.img.xz
        manifest.json
    )
    [ -s payload/rescue-tools.tar.xz ] && sum_files+=(payload/rescue-tools.tar.xz)
    for distro in debian13 alpine324; do
        [ -s "payload/rootfs/${distro}-arm64.tar.xz" ] && sum_files+=("payload/rootfs/${distro}-arm64.tar.xz")
    done
    sha256sum "${sum_files[@]}" > SHA256SUMS
)

printf '[assemble] USB staging tree ready at %s\n' "$TREE"
