# External USB Storage & Non-Destructive Boot/Kernel Updates

This guide explains how the WD My Cloud Home's rear **USB 3.0** port works under Linux 6.18 LTS (`symops/monarch-6.18`), how to use external USB flash drives and HDDs safely as a NAS, and how to perform future kernel/initrd updates via GitHub Releases or USB without losing user files or configurations.

---

## 1. USB 3.0 Hardware & Supported Filesystems

Verified in the `symops/monarch-6.18` kernel and Device Tree (`rescue.sata.dtb`):

- **Controllers & PHYs**: Realtek RTD1295 `dwc3` / `xhci` host controllers (`dr_mode = "host"`), USB 2.0 + USB 3.0 PHYs, and G2227 / GPIO VBUS 5 V power switching (`wd,usb-vbus-gpios`) are active. `sataboot-rootfs.bin` enables the USB clock gate and VBUS GPIO right before `switch_root` (once `WDMCH_ROOT` is already mounted) so the rear USB port powers up cleanly on every SATA boot without interfering with early disk enumeration.
- **Storage drivers**: `usb-storage.ko` and **`uas.ko` (UASP)** are included and loaded automatically by `udev` once the root OS starts.
- **Supported filesystems**:
  - `ext4` (built-in) and `btrfs` (`btrfs.ko`) — recommended for permanent NAS expansion or backups.
  - `vfat` / FAT32 (built-in), **`exfat.ko`** (`exfatprogs`), and **`ntfs3.ko`** (in-kernel NTFS driver) — ideal for transferring files from Windows/macOS/Linux USB sticks.
- **Power supply guidance**:
  - **Externally powered 3.5" USB HDD enclosures**: safe with stock WDMCH PSU.
  - **Bus-powered 2.5" USB SSDs** (~2–3 W): generally safe.
  - **Bus-powered 2.5" mechanical HDDs** (0.8–1.1 A spin-up): if your WDMCH already houses a 3.5" internal HDD on a stock `12 V / 1.5 A` PSU, use a powered USB hub/enclosure or a `12 V / 2.5–3 A` PSU to avoid brownouts.

---

## 2. Using USB Sticks & External Disks in NAS Mode

### Option A: Automatic Hot-Plug Mount (`ENABLE_USB_AUTOMOUNT="yes"`)
When `ENABLE_USB_AUTOMOUNT="yes"` is set in `wdmch-install.conf`, first-boot provisioning installs a zero-daemon-overhead automounter:
- **Debian 13**: `udev` triggers `wdmch-usb-mount@%k.service` (avoids `systemd-udevd`'s private mount namespace).
- **Alpine 3.24**: `eudev` invokes `/usr/local/sbin/wdmch-usb-mount.sh`.
- Drives are mounted cleanly under `/mnt/usb/<sanitized-label>` (or `/mnt/usb/usb-<short-uuid>`).
- **Reserved labels blocked**: USB partitions labeled `WDMCH_ROOT`, `WDMCH_DATA`, or `WDMCH_SWAP` are never auto-mounted so they cannot shadow internal partitions.
- **Safe removal**: always flush and unmount before unplugging:
  ```sh
  wdmch-usb-eject                        # list mounted USB drives
  wdmch-usb-eject /mnt/usb/MY_STICK      # sync + umount one drive
  wdmch-usb-eject --all                  # sync + umount all /mnt/usb/* drives
  ```
- **Sharing via `ksmbd` or Samba**: you can export `/mnt/usb` as an SMB share (e.g. `[USB]` path `/mnt/usb`) so plugged-in sticks immediately appear on the LAN.

### Option B: Permanent External NAS Expansion (`/etc/fstab`)
For an external USB HDD permanently attached for NAS expansion or local Kopia/rsync backups:
1. Format the drive as `ext4` (not NTFS/exFAT) and find its `UUID`:
   ```sh
   blkid /dev/sdb1
   ```
2. Add an entry to `/etc/fstab` **with `nofail`** so the WDMCH still boots normally even if the external enclosure is powered off:
   ```text
   UUID=<your-uuid>  /mnt/usb-hdd  ext4  defaults,noatime,nofail,x-systemd.device-timeout=10  0  2
   ```
   *(Entries already listed in `/etc/fstab` are automatically skipped by `wdmch-usb-mount.sh`.)*

---

## 3. Non-Destructive Boot & Kernel Updates (`wdmch-update`)

Your WDMCH separates the OS root filesystem (`WDMCH_ROOT`, updated normally via `apt upgrade` or `apk upgrade`) from the raw SATA boot slots (`KERNEL_A/B`, `FDT_A/B`, `ROOTFS_A/B` managed via `verona-tool`).

> [!NOTE]
> The kit bundles a **statically linked (`CGO_ENABLED=0`) ARM64 `verona-tool`** so `wdmch-update` works identically on both Debian (`glibc`) and Alpine (`musl`). When building kits locally via `make build-usb`, Go (`golang-go`) is required to build the static binary (`--allow-glibc-verona` is blocked for Alpine kits).

Because `sataboot-rootfs.bin` embeds exact kernel-matching `phy-rtk-sata.ko` modules, always update the boot triplet together using **`/usr/local/sbin/wdmch-update`** (automatically pre-installed on every WDMCH):

```sh
# 1. Check GitHub Releases (galerio/WDMCH) for a newer boot/kernel release
wdmch-update --check

# 2. Simulate OTA update from GitHub Releases (wdmch-boot-update-*.tar.xz)
wdmch-update --online --dry-run

# 3. Apply OTA update (automatically backs up current slots + preserves running modules)
wdmch-update --online

# 4. Reboot cleanly (NOT reboot -f) so any mounted USB drives sync & unmount
reboot
```

### Offline Update via USB Stick
Copy `wdmch-boot-update-<tag>.tar.xz` (and optional `SHA256SUMS`) or an entire `wdmch-usb-kit-<tag>.zip` onto a USB stick, plug it in, and run:
```sh
wdmch-update --from-usb                          # auto-scans /mnt/usb/*, /media/*, /mnt
wdmch-update --from-usb /mnt/usb/MY_STICK        # explicit directory or .tar.xz path
wdmch-update --from-usb /dev/sdb1                # mounts read-only temporarily
```

### Rollback & Module Cleanup
- **Rollback**: if a new kernel misbehaves, restore the previous slots + `FW_TABLE` from `/var/backups/wdmch-boot/latest` (verifies `/lib/modules/<prev>` is still present before flashing):
  ```sh
  wdmch-update --list-backups
  wdmch-update --rollback
  ```
- **Prune old modules**: clean up obsolete `/lib/modules/*` directories while strictly keeping the running kernel, active `/etc/wdmch-release`, and latest backup kernel:
  ```sh
  wdmch-update --prune-modules --dry-run
  wdmch-update --prune-modules
  ```
- **GOLD emergency slots**: `wdmch-update` leaves on-disk GOLD rescue slots (`0, 1, 2`) untouched by default as a known-good safety net. Pass `--include-gold` only after verifying a new release boots cleanly.

---

## 4. Why Remote Updates Are Safe Even With USB Drives Mounted

Keeping a USB flash drive or external USB HDD mounted during `wdmch-update --online` is safe by design:

1. **Dynamic internal SATA target detection**: `wdmch-update` resolves the physical disk backing `/` via `findmnt`/`/proc/mounts` and `/sys/class/block`, explicitly refusing removable or `TRAN=usb` devices and validating a real Monarch `VERONA__` table before writing. It never hardcodes `/dev/sda`.
2. **Mounted USB drives are never touched or unmounted** during `--online` updates, and `/lib/modules/$(uname -r)` for the currently running kernel is never deleted.
3. **Hardened `sataboot-rootfs.bin` early boot**: during normal SATA boot, `sataboot-rootfs.bin` loads **only** `phy-rtk-sata.ko` (deferring `usb-storage.ko` / `uas.ko` to `udev` after root switch, or to `fallback_rescue`) and ignores any `/usb` device path — preventing `/dev/sda` vs `/dev/sdb` race conditions or USB spin-up delays.
4. **Duplicate label & `fstab` preflight guards**: `wdmch-update` checks `blkid` before flashing and aborts if an external drive also carries `LABEL="WDMCH_ROOT"` or `LABEL="WDMCH_DATA"` (unless `--force`), and warns if an `/etc/fstab` entry lacks `nofail`.
5. **Clean reboot**: always finish with standard `reboot` (never `reboot -f`) so systemd/OpenRC flushes and unmounts all USB filesystems cleanly before the kernel restarts.
