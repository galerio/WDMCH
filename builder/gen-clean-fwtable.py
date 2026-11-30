#!/usr/bin/env python3
"""Generate a 100% clean-room, open-source VERONA FW_TABLE (p1) for the
single-bay WD My Cloud Home (RTD1295 Monarch).

Format verified against both:
  - symops/verona-tool SPEC.md & pkg/verona/types.go
  - WD Monarch GPL U-Boot cmd_boot.c (rtk_plat_prepare_fw_image_from_SATA)

Zero proprietary binary data is included. Audio co-processor slots (GoldAudio,
Audio, RescueAudio) are disabled cleanly with target_addr=0, length=0 so U-Boot
skips loading bluecore.audio (cmd_boot.c:2185) and keeps the ACPU powered off
(cmd_boot.c:4089). Kernel, DTB, RootFS, and GOLD rescue slots are initialized
with valid load addresses and GPT byte offsets, ready for verona-tool to flash
and checksum open-source Linux 6.18 images.
"""

import argparse
import os
import struct
import sys

SIGNATURE = b"VERONA__"
HEADER_SIZE = 32
PART_ENTRY_SIZE = 48
FW_ENTRY_SIZE = 32
TABLE_PADDINGS = 1024  # Exact size expected by U-Boot and verona-tool

# Standard Monarch GPT partition byte offsets (LBA * 512) matching installer/lib/disk-layout.sh:
#   p2  KERNEL_A    LBA   2048 -> 0x00100000
#   p3  ROOTFS_A    LBA  67584 -> 0x02100000
#   p4  ROOTFS_B    LBA 133120 -> 0x04100000
#   p5  FDT_A       LBA 198656 -> 0x06100000
#   p6  FDT_B       LBA 200704 -> 0x06200000
#   p7  AFW_A       LBA 202752 -> 0x06300000
#   p8  KERNEL_B    LBA 210944 -> 0x06700000
#   p9  ROOTFS_GOLD LBA 276480 -> 0x08700000
#   p10 FDT_GOLD    LBA 342016 -> 0x0a700000
#   p11 AFW_B       LBA 344064 -> 0x0a800000
#   p13 BOOTCODE64  LBA 354304 -> 0x0ad00000
#   p16 KERNEL_GOLD LBA 360448 -> 0x0b000000
#   p17 AFW_GOLD    LBA 425984 -> 0x0d000000

PART_ENTRIES = [
    # (type, options, length, fw_count, fw_type, emmc_part_id, mount_point)
    (1, 0x80, 428867584,  11, 0, 0, b""),
    (2, 0x00, 861929472,   1, 4, 0, b"/system"),
    (2, 0x00, 6236930048,  1, 4, 0, b"/data"),
    (2, 0x00, 796917760,   1, 4, 0, b"/cache"),
]


def build_fw_entries(enable_audio_addrs: bool = False):
    """Return the 13 standard Monarch VERONA FwEntry descriptors."""
    audio_addr = 0x01B00000 if enable_audio_addrs else 0x00000000
    # (fw_type, options, version, target_addr, byte_offset, length, paddings, checksum)
    return [
        (31, 0x80, 0, 0x03000000, 0x0B000000, 0, 0, 0),  # 0  GoldKernel (p16)
        (32, 0x80, 0, 0x01F00000, 0x0A700000, 0, 0, 0),  # 1  GoldRescueDeviceTree (p10)
        (33, 0x80, 0, 0x02200000, 0x08700000, 0, 0, 0),  # 2  GoldRescueRootfs (p9)
        (34, 0x80, 0, audio_addr, 0x0D000000, 0, 0, 0),  # 3  GoldAudio (p17)
        (37, 0x80, 0, 0x00000000, 0x0AD00000, 0, 0, 0),  # 4  uBoot (p13, unused on Monarch)
        (2,  0x80, 0, 0x03000000, 0x00100000, 0, 0, 0),  # 5  Kernel (p2)
        (3,  0x80, 0, 0x01F00000, 0x06200000, 0, 0, 0),  # 6  RescueDeviceTree (p6)
        (4,  0x80, 0, 0x01F00000, 0x06100000, 0, 0, 0),  # 7  KernelDeviceTree (p5)
        (5,  0x80, 0, 0x02200000, 0x04100000, 0, 0, 0),  # 8  RescueRootFS (p4)
        (6,  0x80, 0, 0x02200000, 0x02100000, 0, 0, 0),  # 9  KernelRootFS (p3)
        (7,  0x80, 0, audio_addr, 0x06300000, 0, 0, 0),  # 10 Audio (p7)
        (44, 0x80, 0, audio_addr, 0x0A800000, 0, 0, 0),  # 11 RescueAudio (p11)
        (43, 0x80, 0, 0x03000000, 0x06700000, 0, 0, 0),  # 12 RescueKernel (p8)
    ]


def serialize_table(enable_audio_addrs: bool = False) -> bytes:
    parts_blob = bytearray()
    for ptype, opts, length, fwcnt, fwtype, emmcid, mp in PART_ENTRIES:
        mp_padded = mp[:32].ljust(32, b"\x00")
        parts_blob += struct.pack(
            "<BBQBBB3s32s", ptype, opts, length, fwcnt, fwtype, emmcid, b"\x00\x00\x00", mp_padded
        )
    assert len(parts_blob) == len(PART_ENTRIES) * PART_ENTRY_SIZE

    fws = build_fw_entries(enable_audio_addrs=enable_audio_addrs)
    fws_blob = bytearray()
    for ftype, opts, ver, target, off, flen, fpad, fcsum in fws:
        fws_blob += struct.pack(
            "<BBIIIIII6s", ftype, opts, ver, target, off, flen, fpad, fcsum, b"\x00" * 6
        )
    assert len(fws_blob) == len(fws) * FW_ENTRY_SIZE

    header_tail = struct.pack(
        "<B7sIII",
        1,                 # Version = 1
        b"\x00" * 7,       # Reserved
        TABLE_PADDINGS,    # Paddings = 1024
        len(parts_blob),   # PartListLen = 192
        len(fws_blob),     # FwListLen = 416
    )
    assert len(header_tail) == HEADER_SIZE - 12

    checksum_body = header_tail + bytes(parts_blob) + bytes(fws_blob)
    checksum = sum(checksum_body) & 0xFFFFFFFF

    raw = SIGNATURE + struct.pack("<I", checksum) + checksum_body
    assert len(raw) == HEADER_SIZE + len(parts_blob) + len(fws_blob)
    assert len(raw) <= TABLE_PADDINGS

    return raw.ljust(TABLE_PADDINGS, b"\x00")


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Generate a clean-room VERONA FW_TABLE (p1) for WD My Cloud Home Monarch."
    )
    parser.add_argument("-o", "--output", required=True, help="Output file path (e.g. fwtable-clean.bin)")
    parser.add_argument(
        "--enable-audio-addrs",
        action="store_true",
        help="Set 0x01B00000 load address on Audio/RescueAudio/GoldAudio slots (only if flashing user-supplied bluecore.audio).",
    )
    args = parser.parse_args()

    table = serialize_table(enable_audio_addrs=args.enable_audio_addrs)
    out_dir = os.path.dirname(os.path.abspath(args.output))
    if out_dir:
        os.makedirs(out_dir, exist_ok=True)
    with open(args.output, "wb") as f:
        f.write(table)

    csum = struct.unpack_from("<I", table, 8)[0]
    print(f"[fwtable] Generated clean-room {args.output} ({len(table)} bytes, checksum=0x{csum:08x}, audio_addrs={args.enable_audio_addrs})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
