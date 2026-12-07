# Recovery & Maintenance Guide

## 1. Booting the USB Rescue Environment Anytime

The WDMCH U-Boot bootloader always supports USB rescue boot without touching your internal SATA drive:

1. Power off the WDMCH.
2. Insert the FAT32 USB installer stick into the rear USB port.
3. Press and hold the recessed **Reset** button with a paperclip while plugging in power.
4. Keep holding for ~5–10 seconds until the front LED starts blinking, then release.
5. Connect via `telnet <dhcp-ip>` (fallback IP `192.168.1.222` if DHCP is unavailable).

> [!NOTE]
> **`poweroff` vs `halt` in the minimal rescue shell**: Inside both the USB rescue initrd and the SATA fallback rescue shell, the four G2227 PMIC kernel modules are not loaded (keeping the rescue image under the 4 MiB limit) and blob-free boot leaves `AFW` disabled. Consequently, `poweroff` from the rescue shell performs a clean Linux **`halt`** (syncing disks and halting the CPU while the board stays powered until you unplug power). Use `reboot -f` to restart after finishing rescue tasks. Once booted into the full Debian 13 or Alpine 3.24 OS, `poweroff` cuts all PMIC rails cleanly to **0 W**.

## 2. Automatic SATA Initrd Network Rescue Fallback

Our `sataboot-rootfs.bin` flashed to SATA includes an automatic fallback: if `LABEL=WDMCH_ROOT` cannot be found or mounted (e.g. corrupted filesystem or broken `/sbin/init`), the initrd enables rear USB 5 V VBUS power, brings up `eth0` via DHCP (fallback `192.168.1.222`), and launches a rescue telnet shell — even with no USB stick attached. When running `backup-vendor-firmware.sh` from USB rescue to save partitions onto `/mnt`, it automatically remounts `/mnt` read-write for the duration of the backup and restores read-only mode on exit.

### Automatic `pstore` / `ramoops` Crash Logs (`/var/log/wdmch-pstore/`)

Because `journald` defaults to volatile RAM storage (`JOURNALD_VOLATILE="yes"`), Debian's default `systemd-pstore.service` is masked and `wdmch-pstore-save.sh` archives `ramoops` records uniformly on both Debian and Alpine at boot (writing nothing on cold boots when `/sys/fs/pstore` is empty). Confirmed kernel panics (`dmesg-ramoops-*` plus matching console/pmsg/ftrace files) are preserved under `/var/log/wdmch-pstore/<timestamp>/` (retaining the latest 10 crashes), while routine warm reboots or hardware-watchdog resets without `dmesg-ramoops-*` rotate into a dedicated `/var/log/wdmch-pstore/last-console/` slot so normal reboots never overwrite old panic logs. Note that `ramoops` does not survive a full DC power unplug before rebooting.

## 3. Updating Linux 6.18 Kernel & Boot Slots Later (OTA or USB, Non-Destructive!)

Both `/usr/local/sbin/wdmch-update` and `/usr/local/sbin/verona-tool` are pre-installed on every WDMCH. Updating the kernel, DTB, `sataboot-rootfs.bin`, and `/lib/modules/` leaves **all user files, Docker containers, and `/etc` configurations untouched**:

### Recommended: Unified `wdmch-update` (GitHub OTA or Offline USB)
```sh
# Check GitHub Releases for a newer boot/kernel update
wdmch-update --check

# Preview & apply OTA update (automatically backs up current slots to /var/backups/wdmch-boot/)
wdmch-update --online --dry-run
wdmch-update --online

# Or update offline from a USB stick / wdmch-boot-update-*.tar.xz
wdmch-update --from-usb

# Standard reboot (never `reboot -f` on a live system with mounted USB drives!)
reboot
```
If a new release ever causes issues, restore the previous kernel/DTB/initrd immediately:
```sh
wdmch-update --rollback
```
*(See [USB-STORAGE-AND-UPDATES.md](USB-STORAGE-AND-UPDATES.md) for details on `--include-gold`, `--prune-modules`, and USB mount safety.)*

### Non-Destructive Recovery Upgrade from USB Rescue Shell
If the internal SATA drive fails to boot after a manual experiment, boot the USB rescue stick (Section 1) and repair **only** the SATA boot slots + `/lib/modules/` without formatting `WDMCH_ROOT` or `WDMCH_DATA`:
```sh
install-wdmch.sh --upgrade-boot-only --dry-run
install-wdmch.sh --upgrade-boot-only
reboot -f
```

### Low-Level Manual Flashing with `verona-tool`
1. Detect your internal SATA disk first (`lsblk -dn -o NAME,TRAN` — never assume `/dev/sda` when a USB drive is attached!).
2. Extract the matching `modules.tar.xz` into `/lib/modules/`.
3. Back up the current firmware table and rehearse with `--dry-run`:
   ```sh
   verona-tool -p mch -d /dev/sdX -B /root/fwtable-backup.img -n -w -k=sata.uImage -w -t=rescue.sata.dtb -w -f=sataboot-rootfs.bin
   ```
4. Flash with automatic read-back verification and run `reboot`:
   ```sh
   verona-tool -p mch -d /dev/sdX -B /root/fwtable-backup.img -w -k=sata.uImage -w -t=rescue.sata.dtb -w -f=sataboot-rootfs.bin
   reboot
   ```

## 4. Optional: Upgrading Legacy U-Boot to 4.2.2

Some early WDMCH units shipped with older U-Boot revisions in SPI-NOR flash. If a freshly acquired used unit fails to boot larger rescue images from USB, updating its U-Boot to `4.2.2` (`wd_uboot.bin` on a FAT32 USB stick + holding Reset at power-on for ~10 seconds until rapid LED flashing completes) resolves legacy loader quirks.
