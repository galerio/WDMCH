# Supplying Proprietary WD Vendor Firmware Blobs

## Why Are These Files Not in This Repository?

The WD My Cloud Home U-Boot bootloader expects a specific GPT firmware table (`p1`, `FW_TABLE`) and auxiliary partitions (`p7`, `p9..p18`) on the internal SATA drive before it will hand off to our open-source Linux 6.18 kernel (`p2`/`p8`), initrd (`p3`/`p4`), and DTB (`p5`/`p6`).

Those auxiliary partitions contain proprietary binary blobs originally authored by Western Digital and Realtek. To respect copyright and keep this repository 100% clean open source, **no proprietary WD binary blobs are stored in Git or published in GitHub Releases**.

## Required Local Files (`vendor-blobs/`)

When installing onto a **blank/new SSD**, you must place these 12 files into `vendor-blobs/` (or into `payload/vendor-blobs/` on your FAT32 USB stick):

- `fwtable1.bin` (`p1` base table — slots `5, 6, 7, 8, 9, 12` are immediately updated and re-checksummed by `verona-tool`)
- `7.img` (`AFW_A`)
- `9.img` (`ROOTFS_GOLD`)
- `10.img` (`FDT_GOLD`)
- `11.img` (`AFW_B`)
- `12.img` (`BOOTCODE32`)
- `13.img` (`BOOTCODE64`)
- `14.img` (`BL31`)
- `15.img` (`BL32`)
- `16.img` (`KERNEL_GOLD`)
- `17.img` (`AFW_GOLD`)
- `18.img` (`CONFIG`)

## How to Obtain Them Legally

### Option 1 — Dump Read-Only From Your Own Existing WDMCH Disk

Boot your existing WD My Cloud Home into the USB rescue shell (nothing on your internal disk is modified) and run:

```sh
backup-vendor-firmware.sh --out-dir /mnt/vendor-blobs
```

This creates read-only copies of `p1`, `p7`, and `p9..p18` plus `SHA256SUMS` on your USB stick.

### Option 2 — Extract From a Local Backup Archive You Already Own

If you already have a local Monarch backup archive (e.g. `MyCloudHome_Debian12_v6.0.7z` containing `linux/7.img..18.img` and `linux/fwtable1.bin`), run:

```bash
bash builder/extract-vendor-blobs.sh /path/to/MyCloudHome_Debian12_v6.0.7z
```

The script extracts the 12 files into the gitignored `vendor-blobs/` directory and verifies their SHA-256 digests against the reference hashes in `config/sources.lock.env`.
