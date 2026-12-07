#!/usr/bin/env bash
# Download and SHA-256 verify the prebuilt open-source WDMCH USB/Disk kit
# (wdmch-usb-kit-*.zip) from GitHub Releases into dist/usb-tree/.
#
# Supports both stable releases and pre-releases (e.g. v0.1.0-alpha.1) so
# users can flash a USB stick or SATA disk in a single command without running
# `make build-usb` locally.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

GITHUB_REPO="${WDMCH_GITHUB_REPO:-galerio/WDMCH}"
DEST_DIR="${REPO_ROOT}/dist/usb-tree"
KIT_TAG=""
FORCE=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Downloads and SHA-256 verifies the prebuilt WDMCH USB/Disk kit archive from
GitHub Releases (${GITHUB_REPO}) and extracts it into dist/usb-tree/.

Options:
  --dest DIR     Destination directory (default: dist/usb-tree)
  --tag TAG      Specific release tag (e.g. v0.1.0-alpha.1; default: latest)
  --repo OWNER/R GitHub repository (default: ${GITHUB_REPO})
  --force        Re-download even if destination already contains a kit
  -h, --help     Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dest)  DEST_DIR="$2"; shift 2 ;;
        --tag)   KIT_TAG="$2"; shift 2 ;;
        --repo)  GITHUB_REPO="$2"; shift 2 ;;
        --force) FORCE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) printf 'ERROR: Unknown option: %s\n' "$1" >&2; usage >&2; exit 1 ;;
    esac
done

if [ "$FORCE" -ne 1 ] && [ -s "${DEST_DIR}/sata.uImage" ] && [ -s "${DEST_DIR}/SHA256SUMS" ]; then
    printf '[fetch-kit] Prebuilt kit already present at %s (pass --force to re-download).\n' "$DEST_DIR"
    exit 0
fi

for cmd in curl unzip python3; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        printf 'ERROR: Required tool "%s" not found to auto-download the WDMCH kit.\n' "$cmd" >&2
        printf '       Install it (e.g. sudo apt install curl unzip python3) or build locally with: make build-usb\n' >&2
        exit 1
    fi
done

if command -v sha256sum >/dev/null 2>&1; then
    SHA256_CHECK_CMD=(sha256sum -c)
elif command -v shasum >/dev/null 2>&1; then
    SHA256_CHECK_CMD=(shasum -a 256 -c)
else
    printf 'ERROR: Neither sha256sum nor shasum is available to verify SHA-256 checksums.\n' >&2
    exit 1
fi

if [ -n "$KIT_TAG" ]; then
    API_URL="https://api.github.com/repos/${GITHUB_REPO}/releases/tags/${KIT_TAG}"
else
    API_URL="https://api.github.com/repos/${GITHUB_REPO}/releases?per_page=10"
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

printf '[fetch-kit] Querying GitHub Releases for %s ...\n' "$GITHUB_REPO"
META_JSON="${TMP_DIR}/releases.json"
if ! curl -fsSL --retry 3 -H "Accept: application/vnd.github+json" -H "User-Agent: WDMCH-Fetcher" -o "$META_JSON" "$API_URL"; then
    printf 'ERROR: Could not reach GitHub Releases (%s).\n' "$API_URL" >&2
    printf '       Check your Internet connection, download wdmch-usb-kit-*.zip manually into %s,\n' "$DEST_DIR" >&2
    printf '       or build the kit locally on Linux/WSL2 with: make build-usb\n' >&2
    exit 1
fi

PARSED="$(python3 - "$META_JSON" <<'PYEOF'
import json, sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    data = json.load(fh)

releases = [data] if isinstance(data, dict) else data
for rel in releases:
    if rel.get("draft"):
        continue
    assets = rel.get("assets") or []
    zip_asset = None
    sums_asset = None
    for a in assets:
        name = a.get("name", "")
        if name.startswith("wdmch-usb-kit-") and name.endswith(".zip"):
            zip_asset = a
        elif name == "SHA256SUMS":
            sums_asset = a
    if zip_asset:
        print(rel.get("tag_name", ""))
        print(zip_asset.get("name", ""))
        print(zip_asset.get("browser_download_url", ""))
        print(sums_asset.get("browser_download_url", "") if sums_asset else "")
        sys.exit(0)

sys.exit(1)
PYEOF
)" || {
    printf 'ERROR: No published WDMCH release with a wdmch-usb-kit-*.zip asset was found on %s.\n' "$GITHUB_REPO" >&2
    printf '       Build the kit locally on Linux/WSL2 with: make build-usb\n' >&2
    exit 1
}

REL_TAG="$(printf '%s\n' "$PARSED" | sed -n '1p')"
ZIP_NAME="$(printf '%s\n' "$PARSED" | sed -n '2p')"
ZIP_URL="$(printf '%s\n' "$PARSED" | sed -n '3p')"
SUMS_URL="$(printf '%s\n' "$PARSED" | sed -n '4p')"

printf '[fetch-kit] Downloading %s (release %s) ...\n' "$ZIP_NAME" "$REL_TAG"
curl -fL --retry 3 --progress-bar -o "${TMP_DIR}/${ZIP_NAME}" "$ZIP_URL"

if [ -n "$SUMS_URL" ]; then
    printf '[fetch-kit] Verifying release SHA256SUMS for %s ...\n' "$ZIP_NAME"
    curl -fsSL --retry 3 -o "${TMP_DIR}/SHA256SUMS" "$SUMS_URL"
    # Release SHA256SUMS lists all published assets (boot-update, GUI installers, kit zip);
    # verify strictly the downloaded archive line and fail closed if it is absent.
    zip_sum_line="$(awk -v f="$ZIP_NAME" '$2 == f || $2 == "*" f { print; exit 0 }' "${TMP_DIR}/SHA256SUMS")"
    if [ -z "$zip_sum_line" ]; then
        printf 'ERROR: %s is missing from release SHA256SUMS (refusing unverified archive).\n' "$ZIP_NAME" >&2
        exit 1
    fi
    (cd "$TMP_DIR" && printf '%s\n' "$zip_sum_line" | "${SHA256_CHECK_CMD[@]}" -)
else
    printf '[fetch-kit] WARN: Release has no top-level SHA256SUMS; inner kit SHA256SUMS will still be verified.\n'
fi

STAGE_DIR="${TMP_DIR}/extracted"
mkdir -p "$STAGE_DIR"
printf '[fetch-kit] Extracting %s ...\n' "$ZIP_NAME"
unzip -q "${TMP_DIR}/${ZIP_NAME}" -d "$STAGE_DIR"

# Verify inner bootloader contract and checksums before installing into DEST_DIR
if [ ! -s "${STAGE_DIR}/sata.uImage" ] || [ ! -s "${STAGE_DIR}/rescue.root.sata.cpio.gz_pad.img" ] || [ ! -s "${STAGE_DIR}/SHA256SUMS" ]; then
    printf 'ERROR: Extracted archive is missing required WDMCH kit files.\n' >&2
    exit 1
fi
rsz="$(wc -c < "${STAGE_DIR}/rescue.root.sata.cpio.gz_pad.img" | tr -d '[:space:]')"
if [ "$rsz" -ne 4194304 ]; then
    printf 'ERROR: Extracted rescue.root.sata.cpio.gz_pad.img is %s bytes (expected exact 4194304).\n' "$rsz" >&2
    exit 1
fi
(cd "$STAGE_DIR" && "${SHA256_CHECK_CMD[@]}" SHA256SUMS >/dev/null)

mkdir -p "$(dirname "$DEST_DIR")"
rm -rf "$DEST_DIR"
mv "$STAGE_DIR" "$DEST_DIR"
printf '[fetch-kit] Verified WDMCH kit (%s) ready at %s\n' "$REL_TAG" "$DEST_DIR"
