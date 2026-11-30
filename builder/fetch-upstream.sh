#!/usr/bin/env bash
# Fetch and SHA-256 verify pinned upstream kernel 6.18.59 assets and build
# static ARM64 verona-tool (CGO_ENABLED=0) so it runs on Debian, Alpine, and
# BusyBox rescue environments without libc dependencies.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=config/sources.lock.env
. "${REPO_ROOT}/config/sources.lock.env"

BUILD_DIR="${1:-${REPO_ROOT}/build}"
mkdir -p "$BUILD_DIR"
BUILD_DIR="$(cd -- "$BUILD_DIR" && pwd)"
UPSTREAM_DIR="${BUILD_DIR}/upstream"
mkdir -p "$UPSTREAM_DIR"

fetch_verified() {
    local url="$1"
    local expected_sha="$2"
    local out_path="$3"

    if [ -f "$out_path" ]; then
        local cur_sha
        cur_sha="$(sha256sum "$out_path" | awk '{print $1}')"
        if [ "$cur_sha" = "$expected_sha" ]; then
            printf '[fetch] Cached OK: %s\n' "$(basename "$out_path")"
            return 0
        fi
        rm -f "$out_path"
    fi

    printf '[fetch] Downloading %s ...\n' "$url"
    curl -fsSL --retry 3 -o "${out_path}.tmp" "$url"
    local got_sha
    got_sha="$(sha256sum "${out_path}.tmp" | awk '{print $1}')"
    if [ "$got_sha" != "$expected_sha" ]; then
        rm -f "${out_path}.tmp"
        printf 'ERROR: SHA-256 mismatch for %s\n  expected: %s\n  got:      %s\n' \
            "$url" "$expected_sha" "$got_sha" >&2
        exit 1
    fi
    mv "${out_path}.tmp" "$out_path"
    printf '[fetch] Verified OK: %s\n' "$(basename "$out_path")"
}

fetch_verified "$KERNEL_UIMAGE_URL"        "$KERNEL_UIMAGE_SHA256"        "${UPSTREAM_DIR}/sata.uImage"
fetch_verified "$KERNEL_DTB_URL"           "$KERNEL_DTB_SHA256"           "${UPSTREAM_DIR}/rescue.sata.dtb"
fetch_verified "$KERNEL_RESCUE_INITRD_URL" "$KERNEL_RESCUE_INITRD_SHA256" "${UPSTREAM_DIR}/upstream-rescue.cpio.gz_pad.img"
fetch_verified "$KERNEL_MODULES_URL"       "$KERNEL_MODULES_SHA256"       "${UPSTREAM_DIR}/modules.tar.xz"
fetch_verified "$KERNEL_CONFIG_URL"        "$KERNEL_CONFIG_SHA256"        "${UPSTREAM_DIR}/kernel-default.config"
fetch_verified "$ALPINE_MINIROOTFS_URL"    "$ALPINE_MINIROOTFS_SHA256"    "${UPSTREAM_DIR}/alpine-minirootfs-${ALPINE_RELEASE}-${ALPINE_ARCH}.tar.gz"

# Build static ARM64 verona-tool from pinned commit if Go is installed,
# otherwise fall back to verified prebuilt release binary.
VERONA_OUT="${UPSTREAM_DIR}/verona-tool"
if command -v go >/dev/null 2>&1; then
    VERONA_SRC="${BUILD_DIR}/verona-tool-src"
    if [ ! -d "${VERONA_SRC}/.git" ]; then
        git clone --filter=blob:none "$VERONA_REPO" "$VERONA_SRC"
    fi
    git -C "$VERONA_SRC" fetch --depth 1 origin "$VERONA_COMMIT" 2>/dev/null || true
    git -C "$VERONA_SRC" checkout --force "$VERONA_COMMIT"
    actual_commit="$(git -C "$VERONA_SRC" rev-parse HEAD)"
    if [ "$actual_commit" != "$VERONA_COMMIT" ]; then
        printf 'ERROR: verona-tool commit mismatch: expected %s, got %s\n' "$VERONA_COMMIT" "$actual_commit" >&2
        exit 1
    fi
    printf '[fetch] Building static linux/arm64 verona-tool (CGO_ENABLED=0)...\n'
    (
        cd "$VERONA_SRC"
        CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags='-s -w' -o "$VERONA_OUT" ./cmd/verona-tool
    )
    chmod +x "$VERONA_OUT"
else
    printf '[fetch] Go toolchain not found; falling back to pinned prebuilt verona-tool (glibc >= 2.34).\n'
    fetch_verified "$VERONA_PREBUILT_URL" "$VERONA_PREBUILT_SHA256" "$VERONA_OUT"
    chmod +x "$VERONA_OUT"
fi

printf '[fetch] All upstream assets verified in %s\n' "$UPSTREAM_DIR"
