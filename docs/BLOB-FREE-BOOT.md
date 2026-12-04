# 100% Blob-Free Clean-Room Boot Architecture

Traditional WD My Cloud Home Linux guides ask users to hunt down proprietary Western Digital binary dumps (`fwtable1.bin`, `7.img`, `9.img..18.img`) from third-party archives in order to initialize a blank SATA SSD.

By auditing WD's GPL U-Boot source code (`cmd_boot.c`, `rtk_plat_prepare_fw_image_from_SATA`, `rtk_plat_read_fw_image_from_SATA`, `wd_read_boot_config`) and `symops/verona-tool`'s specification (`SPEC.md`), **this project eliminates every single proprietary WD blob by default**.

---

## Partition-by-Partition Clean-Room Replacement

| Partition(s) | Legacy WD Blob | Clean-Room Open-Source Replacement | Source-Level Verification |
|---|---|---|---|
| `p1` (`FW_TABLE`) | `fwtable1.bin` | Synthesized by [`builder/gen-clean-fwtable.py`](../builder/gen-clean-fwtable.py) (1,024 bytes: `"VERONA__"` header + 4 `PartEntry` + 13 `FwEntry` + 32-bit additive checksum) | Verified against `cmd_boot.c:3364-3467` and tested live in CI against `symops/verona-tool` |
| `p2`, `p8` (`KERNEL_A/B`) | Stock kernel | Open-source **Linux 6.18.59 LTS** (`sata.uImage` from `symops/monarch-6.18`), flashed via `verona-tool` | Both Slot A and Slot B hold identical 6.18.59 |
| `p3`, `p4` (`ROOTFS_A/B`) | Stock Android ramdisk | Open-source `sataboot-rootfs.bin` (mounts `LABEL=WDMCH_ROOT` + Network Rescue fallback), flashed via `verona-tool` | Both Slot A and Slot B hold identical initrd |
| `p5`, `p6` (`FDT_A/B`) | Stock DTB | Open-source `rescue.sata.dtb` (from `symops/monarch-6.18`, unlocks ~960 MiB RAM), flashed via `verona-tool` | Both Slot A and Slot B hold identical DTB |
| `p7`, `p11`, `p17` (`AFW_A/B/GOLD`) | Proprietary `bluecore.audio` | **Disabled cleanly (`target_addr = 0`, `length = 0`)** in `FW_TABLE` — identical to WD's own unused `uBoot` slot `4` | In `cmd_boot.c:2185` (`if (this_entry->target_addr)`), U-Boot skips any entry with `target_addr == 0`; in `cmd_boot.c:4089` (`if (ipc_shm.audio_fw_entry_pt != 0)`), U-Boot leaves the Audio co-processor powered off. Linux `6.18.59` cuts power at `0 W` via the G2227 I2C PMIC directly, without the Audio CPU. |
| `p9`, `p10`, `p16` (`GOLD` slots) | Stock Android factory-reset wipe (`do_reset.sh` + `mke2fs -E discard`!) | **Replaced with our open-source 6.18.59 kernel + DTB + rescue initrd** via `verona-tool -w 0:... -w 1:... -w 2:...` | **Safer than stock!** Permanently disarms WD's destructive factory-reset bomb and provides an on-disk open-source rescue environment. |
| `p12..p15` (`BOOTCODE/BL31/BL32`) | Zero-filled placeholders | Zero-filled partitions (100% identical to stock — on Monarch, bootcode/BL31 live in SPI-NOR flash, not SATA) | Verified 0 non-zero bytes in vendor SATA dumps |
| `p18` (`CONFIG`, `GUID:63`) | `18.img` (32 MiB FAT32) | Generated cleanly by [`builder/build-clean-boot-parts.sh`](../builder/build-clean-boot-parts.sh) (`mkfs.vfat -F 32 -n CONFIG` + 16-byte `bootConfig` containing `0:F:0:;\0...`, compressed to ~4 KiB as `config-part.img.xz`) | Verified against `cmd_boot.c:4257` (`fatload sata 0:12 0x4000000 bootConfig 10`) |

---

## Hardware Validation Status & Optional Fallback

- **Verified by code & CI**: Clean-room `FW_TABLE` signature, GPT alignment, LBA boundary checks, 9-slot flashing (`5, 6, 7, 8, 9, 12` + GOLD `0, 1, 2`), read-back verification, checksum recalculation via real `symops/verona-tool`, and `p18` FAT32 `bootConfig` extraction are all tested end-to-end on every push in GitHub Actions CI.
- **Pending real-hardware sign-off**: While U-Boot's `target_addr == 0` skip path for `Audio`/`RescueAudio` is confirmed in GPL `cmd_boot.c`, cold-booting a completely blob-free SSD on a physical Monarch board without `bluecore.audio` will be confirmed during our first dedicated test-unit hardware session.
- **Optional fallback**: If any specific U-Boot revision ever requires `bluecore.audio`, both `install-wdmch.sh --use-vendor-blobs` and `flash-disk-direct.sh --vendor-blobs DIR` remain available (see [VENDOR-BLOBS.md](VENDOR-BLOBS.md)).

## `poweroff` vs `halt` in Minimal Rescue Environments

- **Installed OS (Debian 13 / Alpine 3.24)**: `udev`/`eudev` automatically loads the four G2227 PMIC kernel modules (`pinctrl-single`, `i2c-rtk`, `g2227-mfd`, `g2227-regulator`), enabling `wdmc-poweroff` to cut all power rails cleanly to **0 W** without proprietary `bluecore.audio` (`AFW`).
- **Minimal Rescue Initrd (USB Rescue & SATA Fallback `sataboot-rootfs.bin`)**: To keep `rescue.root.sata.cpio.gz_pad.img` strictly within the bootloader's 4 MiB ceiling, the four PMIC modules are not loaded inside the minimal rescue initrd. Without AFW or the PMIC modules loaded, running `poweroff` from a blob-free rescue shell performs a clean Linux **`halt`** (filesystems are synced and the CPU halts, while the board remains powered until you unplug the barrel jack or run `reboot -f`). Optional inclusion of those four PMIC modules in the rescue initrd is tracked separately as a future enhancement.
