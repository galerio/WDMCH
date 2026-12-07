# Optional Legacy Vendor Firmware Blobs (Fallback Only)

> [!TIP]
> **You do NOT need any proprietary WD files to use this project!**
> By default, both `install-wdmch.sh` and `flash-disk-direct.sh` run in **100% blob-free clean-room mode** (see [BLOB-FREE-BOOT.md](BLOB-FREE-BOOT.md)), synthesizing `p1` (`FW_TABLE`), `p18` (`CONFIG` FAT32 + `bootConfig`), and safe open-source GOLD slots with zero proprietary binaries.

This document is kept only for users who explicitly opt into the legacy `--use-vendor-blobs` / `--vendor-blobs DIR` fallback (for example, to include `bluecore.audio` on an unusual U-Boot revision or to keep a personal backup of an original disk).

## Why Proprietary Blobs Are Never Included in Git

Western Digital and Realtek hold copyright over `bluecore.audio` (`7.img`/`11.img`/`17.img`) and the stock Android GOLD recovery images (`9.img`/`16.img`). No proprietary binary blobs are stored in this repository or published in GitHub Releases.

## How to Back Up or Extract Your Own Blobs (Optional)

### Option 1 — Dump Read-Only From Your Own Existing WDMCH Disk

Boot your existing WD My Cloud Home into the USB rescue shell (nothing on your internal disk is modified) and run:

```sh
backup-vendor-firmware.sh --out-dir /mnt/vendor-blobs
```
*(When saving onto `/mnt/...` from the read-only USB rescue initrd, `backup-vendor-firmware.sh` automatically remounts `/mnt` read-write for the duration of the backup and restores read-only mode on exit.)*

### Option 2 — Extract From a Local Backup Archive You Already Own

```bash
bash builder/extract-vendor-blobs.sh /path/to/your-local-archive.7z
```

Then pass `--use-vendor-blobs` to `install-wdmch.sh` or `--vendor-blobs vendor-blobs` to `flash-disk-direct.sh`.
