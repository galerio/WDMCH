#!/usr/bin/env bash
# Package self-contained ARM64 partitioning & filesystem tools (sfdisk, lsblk,
# mkfs.ext4, mkfs.btrfs + musl loader + transitive DT_NEEDED shared libraries)
# from the built Alpine 3.24 ARM64 rootfs into build/rescue-tools.tar.xz.
#
# Keeping these tools in payload/rescue-tools.tar.xz on the FAT32 USB stick
# (extracted on demand to /tmp/wdmch-tools in RAM by install-wdmch.sh) preserves
# ample headroom under Monarch U-Boot's strict 4,194,304-byte rescue initrd limit
# while making Workflow B (USB Rescue installation) 100% functional offline.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

BUILD_DIR="${1:-${REPO_ROOT}/build}"
mkdir -p "$BUILD_DIR"
BUILD_DIR="$(cd -- "$BUILD_DIR" && pwd)"

ALPINE_ROOTFS_DIR="${2:-${BUILD_DIR}/rootfs-alpine324}"
ALPINE_TAR="${BUILD_DIR}/alpine324-arm64.tar.xz"
OUT_TAR="${BUILD_DIR}/rescue-tools.tar.xz"

PYTHON_BIN=""
for cand in python3 python; do
    if "$cand" --version >/dev/null 2>&1; then
        PYTHON_BIN="$cand"
        break
    fi
done
if [ -z "$PYTHON_BIN" ]; then
    printf 'ERROR: Python 3 is required to resolve ARM64 ELF DT_NEEDED dependencies.\n' >&2
    exit 1
fi

SRC_MODE=""
SRC_PATH=""
if [ -f "${ALPINE_ROOTFS_DIR}/sbin/sfdisk" ] && [ -f "${ALPINE_ROOTFS_DIR}/sbin/mkfs.ext4" ]; then
    SRC_MODE="dir"
    SRC_PATH="$ALPINE_ROOTFS_DIR"
elif [ -s "$ALPINE_TAR" ]; then
    SRC_MODE="tar"
    SRC_PATH="$ALPINE_TAR"
else
    printf 'ERROR: Neither %s nor %s is available. Build Alpine rootfs first.\n' \
        "$ALPINE_ROOTFS_DIR" "$ALPINE_TAR" >&2
    exit 1
fi

# Convert MSYS/Git-Bash paths on Windows if Python is native Windows Python
if command -v cygpath >/dev/null 2>&1 && "$PYTHON_BIN" -c 'import os,sys; sys.exit(0 if os.name == "nt" else 1)' 2>/dev/null; then
    SRC_PATH="$(cygpath -w "$SRC_PATH")"
    OUT_TAR_PY="$(cygpath -w "$OUT_TAR")"
else
    OUT_TAR_PY="$OUT_TAR"
fi

"$PYTHON_BIN" - "$SRC_MODE" "$SRC_PATH" "$OUT_TAR_PY" <<'PYEOF'
import io
import os
import posixpath
import struct
import sys
import tarfile

src_mode, src_path, out_tar = sys.argv[1], sys.argv[2], sys.argv[3]

TOOLS = {
    "sfdisk": ["sbin/sfdisk", "usr/sbin/sfdisk"],
    "lsblk": ["bin/lsblk", "usr/bin/lsblk", "sbin/lsblk", "usr/sbin/lsblk"],
    "mkfs.ext4": ["sbin/mkfs.ext4", "usr/sbin/mkfs.ext4"],
    "mkfs.btrfs": ["sbin/mkfs.btrfs", "usr/sbin/mkfs.btrfs", "bin/mkfs.btrfs", "usr/bin/mkfs.btrfs"],
}

LIB_SEARCH_DIRS = ["lib", "usr/lib"]
LOADER_NAME = "ld-musl-aarch64.so.1"


def norm_rel(p):
    p = p.replace("\\", "/")
    while p.startswith("./"):
        p = p[2:]
    p = posixpath.normpath("/" + p).lstrip("/")
    return "" if p == "." else p


class DirSource:
    def __init__(self, root):
        self.root = root

    def read_file(self, rel_path):
        cur = norm_rel(rel_path)
        for _ in range(32):
            full = os.path.join(self.root, *cur.split("/")) if cur else self.root
            if os.path.islink(full):
                target = os.readlink(full)
                if target.startswith("/"):
                    cur = norm_rel(target)
                else:
                    cur = norm_rel(posixpath.join(posixpath.dirname(cur), target))
            elif os.path.isfile(full):
                with open(full, "rb") as fh:
                    return cur, fh.read()
            else:
                return None
        return None


class TarSource:
    def __init__(self, tar_path):
        self.tf = tarfile.open(tar_path, "r:xz")
        self.members = {}
        for m in self.tf.getmembers():
            key = norm_rel(m.name)
            if key:
                self.members[key] = m

    def close(self):
        self.tf.close()

    def read_file(self, rel_path):
        cur = norm_rel(rel_path)
        for _ in range(32):
            m = self.members.get(cur)
            if m is None:
                return None
            if m.issym():
                target = m.linkname
                if target.startswith("/"):
                    cur = norm_rel(target)
                else:
                    cur = norm_rel(posixpath.join(posixpath.dirname(cur), target))
            elif m.islnk():
                cur = norm_rel(m.linkname)
            elif m.isfile():
                fh = self.tf.extractfile(m)
                if fh is None:
                    return None
                return cur, fh.read()
            else:
                return None
        return None


def elf_dt_needed(data, label):
    """Parse ELF64 DT_NEEDED sonames without requiring binutils/readelf."""
    if len(data) < 64 or data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        raise RuntimeError(f"Expected 64-bit little-endian ELF: {label}")
    e_shoff = struct.unpack_from("<Q", data, 40)[0]
    e_shentsize, e_shnum = struct.unpack_from("<HH", data, 58)
    if e_shoff == 0 or e_shnum == 0:
        return []
    sections = []
    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        _, sh_type, _, _, sh_offset, sh_size, sh_link, _, _, sh_entsize = struct.unpack_from("<IIQQQQIIQQ", data, off)
        sections.append((sh_type, sh_offset, sh_size, sh_link, sh_entsize))

    needed = []
    for sh_type, sh_offset, sh_size, sh_link, sh_entsize in sections:
        if sh_type != 6 or sh_link >= len(sections):  # SHT_DYNAMIC
            continue
        _, str_off, str_size, _, _ = sections[sh_link]
        strtab = data[str_off : str_off + str_size]
        step = sh_entsize if sh_entsize >= 16 else 16
        pos = sh_offset
        end = sh_offset + sh_size
        while pos + 16 <= end:
            d_tag, d_val = struct.unpack_from("<qQ", data, pos)
            pos += step
            if d_tag == 0:
                break
            if d_tag == 1:  # DT_NEEDED
                nul = strtab.find(b"\x00", d_val)
                if nul > d_val:
                    needed.append(strtab[d_val:nul].decode("utf-8", "replace"))
    return needed


def find_lib(src, soname):
    for d in LIB_SEARCH_DIRS:
        res = src.read_file(posixpath.join(d, soname))
        if res is not None:
            return res
    return None


src = DirSource(src_path) if src_mode == "dir" else TarSource(src_path)
try:
    loader_res = find_lib(src, LOADER_NAME)
    if loader_res is None:
        raise SystemExit(f"ERROR: Could not find {LOADER_NAME} in {src_path}")
    loader_real, loader_bytes = loader_res

    files = {}
    symlinks = {}
    files[f"lib/{LOADER_NAME}"] = loader_bytes
    real_to_staged = {loader_real: LOADER_NAME}

    queue = []
    seen_libs = {LOADER_NAME}

    for tool_name, candidates in TOOLS.items():
        found = None
        for rel in candidates:
            res = src.read_file(rel)
            if res is not None:
                found = res
                break
        if found is None:
            raise SystemExit(f"ERROR: Required rescue tool '{tool_name}' not found in {src_path}")
        _, bin_bytes = found
        files[f"libexec/{tool_name}"] = bin_bytes
        for dep in elf_dt_needed(bin_bytes, tool_name):
            if dep not in seen_libs:
                queue.append(dep)

    while queue:
        soname = queue.pop(0)
        if soname in seen_libs:
            continue
        lib_res = find_lib(src, soname)
        if lib_res is None:
            raise SystemExit(f"ERROR: Missing shared library dependency '{soname}' in {src_path}")
        lib_real, lib_bytes = lib_res
        seen_libs.add(soname)
        if lib_real in real_to_staged:
            symlinks[f"lib/{soname}"] = real_to_staged[lib_real]
        else:
            files[f"lib/{soname}"] = lib_bytes
            real_to_staged[lib_real] = soname
        for dep in elf_dt_needed(lib_bytes, soname):
            if dep not in seen_libs:
                queue.append(dep)

    for tool_name in TOOLS:
        wrapper = (
            "#!/bin/sh\n"
            'SELF_DIR="$(CDPATH=\'\' cd -- "$(dirname -- "$0")/.." && pwd)"\n'
            f'exec "${{SELF_DIR}}/lib/{LOADER_NAME}" --library-path "${{SELF_DIR}}/lib" "${{SELF_DIR}}/libexec/{tool_name}" "$@"\n'
        ).encode("utf-8")
        files[f"bin/{tool_name}"] = wrapper

    tmp_out = out_tar + ".tmp"
    with tarfile.open(tmp_out, "w:xz", preset=9) as tf:
        for d in ("bin", "lib", "libexec"):
            ti = tarfile.TarInfo(d)
            ti.type = tarfile.DIRTYPE
            ti.mode = 0o755
            ti.uid = 0
            ti.gid = 0
            ti.uname = "root"
            ti.gname = "root"
            ti.mtime = 0
            tf.addfile(ti)

        for name in sorted(files):
            payload = files[name]
            ti = tarfile.TarInfo(name)
            ti.type = tarfile.REGTYPE
            ti.size = len(payload)
            ti.mode = 0o755
            ti.uid = 0
            ti.gid = 0
            ti.uname = "root"
            ti.gname = "root"
            ti.mtime = 0
            tf.addfile(ti, io.BytesIO(payload))

        for name in sorted(symlinks):
            ti = tarfile.TarInfo(name)
            ti.type = tarfile.SYMTYPE
            ti.linkname = symlinks[name]
            ti.mode = 0o777
            ti.uid = 0
            ti.gid = 0
            ti.uname = "root"
            ti.gname = "root"
            ti.mtime = 0
            tf.addfile(ti)

    os.replace(tmp_out, out_tar)
    print(f"[rescue-tools] Staged {len(TOOLS)} tools and {len(seen_libs)} shared libraries ({len(symlinks)} deduped symlinks)")
finally:
    if hasattr(src, "close"):
        src.close()
PYEOF

printf '[rescue-tools] Built %s (%s bytes)\n' "$OUT_TAR" "$(wc -c < "$OUT_TAR" | tr -d '[:space:]')"
