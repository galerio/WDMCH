# Recovery & Maintenance Guide

## 1. Booting the USB Rescue Environment Anytime

The WDMCH U-Boot bootloader always supports USB rescue boot without touching your internal SATA drive:

1. Power off the WDMCH.
2. Insert the FAT32 USB installer stick into the rear USB port.
3. Press and hold the recessed **Reset** button with a paperclip while plugging in power.
4. Keep holding for ~5–10 seconds until the front LED starts blinking, then release.
5. Connect via `telnet <dhcp-ip>` (fallback IP `192.168.1.222` if DHCP is unavailable).

## 2. Automatic SATA Initrd Network Rescue Fallback

Our `sataboot-rootfs.bin` flashed to SATA includes an automatic fallback: if `LABEL=WDMCH_ROOT` cannot be found or mounted (e.g. corrupted filesystem or broken `/sbin/init`), the initrd automatically brings up `eth0` via DHCP (fallback `192.168.1.222`) and launches a rescue telnet shell — even with no USB stick attached.

## 3. Updating Linux 6.18 Kernel Later (Directly Over SSH, No USB Stick!)

Because `verona-tool` is installed into `/usr/local/sbin/verona-tool` on your WDMCH, future kernel updates (e.g. `6.18.59` -> `6.18.65`) require no physical access:

1. Test the new `sata.uImage` via USB rescue first (recommended).
2. Extract the new `modules.tar.xz` into `/lib/modules/`.
3. Back up the current firmware table and rehearse with `--dry-run`:
   ```sh
   verona-tool -p mch -d /dev/sda -B /root/fwtable-backup.img -n -w -k=sata.uImage -w -t=rescue.sata.dtb
   ```
4. Flash with automatic read-back verification:
   ```sh
   verona-tool -p mch -d /dev/sda -B /root/fwtable-backup.img -w -k=sata.uImage -w -t=rescue.sata.dtb
   ```
5. Reboot (`reboot`).

## 4. Optional: Upgrading Legacy U-Boot to 4.2.2

Some early WDMCH units shipped with older U-Boot revisions in SPI-NOR flash. If a freshly acquired used unit fails to boot larger rescue images from USB, updating its U-Boot to `4.2.2` (`wd_uboot.bin` on a FAT32 USB stick + holding Reset at power-on for ~10 seconds until rapid LED flashing completes) resolves legacy loader quirks.
