#!/usr/bin/env bash
# Fetch and SHA-256 verify pinned upstream kernel 6.18.59 assets and build
# static ARM64 verona-tool (CGO_ENABLED=0) so it runs on Debian, Alpine, and
# BusyBox rescue environments without libc dependencies.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=config/sources.lock.env
. "${REPO_ROOT}/config/sources.lock.env"
# shellcheck source=builder/lib-verona-check.sh
. "${SCRIPT_DIR}/lib-verona-check.sh"

ALLOW_GLIBC_VERONA="${ALLOW_GLIBC_VERONA:-0}"
POS_ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --allow-glibc-verona)
            ALLOW_GLIBC_VERONA=1
            shift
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
if [ ${#POS_ARGS[@]} -ge 1 ]; then
    BUILD_DIR="${POS_ARGS[0]}"
fi

if ! command -v go >/dev/null 2>&1 && [ "$ALLOW_GLIBC_VERONA" != "1" ]; then
    printf 'ERROR: Go toolchain (go) not found; prebuilt verona-tool requires glibc >= 2.34 and will fail on Alpine Linux (musl) and BusyBox rescue.\n' >&2
    printf 'Install Go (e.g. apt install golang-go) to build a static ARM64 binary, or pass --allow-glibc-verona (ALLOW_GLIBC_VERONA=1) for Debian-only local builds.\n' >&2
    exit 1
fi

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
    verona_linking="$(wdmch_verona_linking "$VERONA_OUT")"
    if [ "$verona_linking" != "static" ]; then
        printf 'ERROR: Built verona-tool is %s (expected static ELF binary for Alpine/BusyBox compatibility).\n' "$verona_linking" >&2
        exit 1
    fi
else
    printf '[fetch] WARN: --allow-glibc-verona set without Go; falling back to prebuilt verona-tool (glibc >= 2.34, NOT compatible with Alpine musl).\n' >&2
    fetch_verified "$VERONA_PREBUILT_URL" "$VERONA_PREBUILT_SHA256" "$VERONA_OUT"
    chmod +x "$VERONA_OUT"
    verona_linking="$(wdmch_verona_linking "$VERONA_OUT")"
    case "$verona_linking" in
        not-elf|missing)
            printf 'ERROR: Downloaded prebuilt verona-tool is invalid (%s); expected an ELF binary.\n' "$verona_linking" >&2
            exit 1
            ;;
        dynamic)
            printf '[fetch] Verified prebuilt verona-tool is dynamically linked (%s); Debian-only.\n' "$verona_linking"
            ;;
    esac
fi

printf '[fetch] All upstream assets verified in %s\n' "$UPSTREAM_DIR"
