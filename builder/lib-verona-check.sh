#!/usr/bin/env bash
# Shared ELF static-linking inspection and kernel ZRAM config helpers
# for builder/fetch-upstream.sh and builder/assemble-usb-tree.sh.

_wdmch_find_python() {
    local cand
    for cand in python3 python; do
        if "$cand" --version >/dev/null 2>&1; then
            printf '%s' "$cand"
            return 0
        fi
    done
    return 1
}

# Print one of: static, dynamic, not-elf, missing
wdmch_verona_linking() {
    local bin="$1"
    if [ ! -f "$bin" ]; then
        printf 'missing'
        return 0
    fi

    if command -v readelf >/dev/null 2>&1; then
        if ! readelf -h "$bin" >/dev/null 2>&1; then
            printf 'not-elf'
            return 0
        fi
        local ph_out dyn_out
        ph_out="$(readelf -l "$bin" 2>/dev/null || true)"
        dyn_out="$(readelf -d "$bin" 2>/dev/null || true)"
        if printf '%s\n' "$ph_out" | grep -E '^[[:space:]]*INTERP[[:space:]]' >/dev/null 2>&1 ||
           printf '%s\n' "$dyn_out" | grep -F '(NEEDED)' >/dev/null 2>&1; then
            printf 'dynamic'
        else
            printf 'static'
        fi
        return 0
    fi

    if command -v file >/dev/null 2>&1; then
        local f_out
        f_out="$(file -b "$bin" 2>/dev/null || true)"
        case "$f_out" in
            *ELF*)
                case "$f_out" in
                    *dynamically\ linked*|*interpreter*)
                        printf 'dynamic'
                        return 0
                        ;;
                    *statically\ linked*|*static-pie\ linked*)
                        printf 'static'
                        return 0
                        ;;
                esac
                ;;
            *)
                printf 'not-elf'
                return 0
                ;;
        esac
    fi

    local py_bin
    py_bin="$(_wdmch_find_python || true)"
    if [ -n "$py_bin" ]; then
        "$py_bin" - "$bin" <<'PYEOF'
import struct
import sys

path = sys.argv[1]
try:
    with open(path, "rb") as f:
        ehdr = f.read(64)
        if len(ehdr) < 52 or ehdr[:4] != b"\x7fELF":
            print("not-elf", end="")
            sys.exit(0)
        ei_class = ehdr[4]
        ei_data = ehdr[5]
        endian = "<" if ei_data == 1 else ">" if ei_data == 2 else ""
        if not endian or ei_class not in (1, 2):
            print("not-elf", end="")
            sys.exit(0)
        if ei_class == 2:
            if len(ehdr) < 64:
                print("not-elf", end="")
                sys.exit(0)
            e_phoff = struct.unpack(endian + "Q", ehdr[32:40])[0]
            e_phentsize, e_phnum = struct.unpack(endian + "HH", ehdr[54:58])
        else:
            e_phoff = struct.unpack(endian + "I", ehdr[28:32])[0]
            e_phentsize, e_phnum = struct.unpack(endian + "HH", ehdr[42:46])
        if e_phnum == 0 or e_phentsize < 4:
            print("static", end="")
            sys.exit(0)
        f.seek(e_phoff)
        for _ in range(min(e_phnum, 128)):
            ph = f.read(e_phentsize)
            if len(ph) < 4:
                break
            p_type = struct.unpack(endian + "I", ph[:4])[0]
            if p_type == 3:  # PT_INTERP
                print("dynamic", end="")
                sys.exit(0)
        print("static", end="")
except OSError:
    print("missing", end="")
PYEOF
        return 0
    fi

    printf 'unknown'
}

# Print JSON array of ZRAM compression algorithms supported by a kernel .config
wdmch_detect_zram_algos_json() {
    local cfg="$1"
    local algos=()
    if [ -r "$cfg" ]; then
        if grep -qE '^CONFIG_ZRAM_BACKEND_LZO=y|^CONFIG_ZRAM_BACKEND_FORCE_LZO=y' "$cfg" 2>/dev/null; then
            algos+=('"lzo-rle"' '"lzo"')
        fi
        if grep -qE '^CONFIG_ZRAM_BACKEND_LZ4=y' "$cfg" 2>/dev/null; then
            algos+=('"lz4"')
        fi
        if grep -qE '^CONFIG_ZRAM_BACKEND_ZSTD=y' "$cfg" 2>/dev/null; then
            algos+=('"zstd"')
        fi
    fi
    if [ ${#algos[@]} -eq 0 ]; then
        printf '["lzo-rle", "lzo"]'
        return 0
    fi
    local joined="" a
    for a in "${algos[@]}"; do
        if [ -z "$joined" ]; then
            joined="$a"
        else
            joined="${joined}, ${a}"
        fi
    done
    printf '[%s]' "$joined"
}
