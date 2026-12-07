# Direct PC-to-Disk Flashing (SSD & Mechanical HDD — No WDMCH USB Stick Required!)

If you prefer to prepare a fresh or used **SATA SSD** or **mechanical 3.5" NAS HDD** directly on your PC (using a USB-to-SATA adapter/dock or an internal SATA port) and simply install the ready-to-boot drive into your WD My Cloud Home — **skipping the WDMCH USB rescue boot and Reset button altogether** — use our direct flashing tools (or launch the **WDMCH Installer** Desktop GUI in `gui/`, which wraps these exact scripts with automatic drive detection and a mandatory Dry-Run verification gate).

Both tools read the exact same `wdmch-install.conf` (including adaptive SSD/HDD Over-Provisioning, `blkdiscard`, distro choice, SSH keys, and first-boot modules) and flash the SATA boot slots with verified checksums via `verona-tool`.

> [!IMPORTANT]
> **Powering a 3.5" Mechanical HDD on a PC**: a standard bus-powered 5 V USB-to-SATA cable works only for **2.5" SSDs/HDDs**. To flash a **3.5" mechanical HDD** on a PC, you **must** use a USB-to-SATA adapter/dock with an **external 12 V power supply** (or an internal desktop SATA port). Also verify the detected **`Disk type`** in `--dry-run`, since cheap USB-SATA bridges occasionally misreport `rotational` — override with `--disk-type hdd` / `--disk-type ssd` if needed. See [HARDWARE-REQUIREMENTS.md](HARDWARE-REQUIREMENTS.md).

---

## Option A — Linux Host (`builder/flash-disk-direct.sh`)

### Prerequisites
- Linux PC (`x86_64` or `arm64`) with `sfdisk`, `mkfs.ext4`, `tar`, `xz`, `openssl`, `curl`, `unzip`, `python3` (optional `btrfs-progs`, `blkdiscard`)
- Go (`golang-go`) to compile the host-native pure-Go `verona-tool` automatically (or an already compiled `build/verona-tool-host`)
- Internet access on first run to auto-download and SHA-256 verify the prebuilt OS kit into `dist/usb-tree/` from GitHub Releases (or pre-populate `dist/usb-tree/` locally via `make build-usb` and pass `--no-auto-fetch`). **Zero proprietary WD blobs required** by default (see [BLOB-FREE-BOOT.md](BLOB-FREE-BOOT.md)).

### Steps

1. Create your installation config (once):
   ```bash
   cp config/wdmch-install.conf.example config/wdmch-install.conf
   ```
   Edit `config/wdmch-install.conf` if desired (default: Debian 13 + Docker + adaptive SSD/HDD OP).
2. Connect the blank/used SATA SSD or 3.5" HDD to your Linux PC and identify its device path:
   ```bash
   lsblk -o NAME,SIZE,ROTA,MODEL,TRAN
   ```
   *(Check `ROTA`: `0` = SSD, `1` = mechanical HDD. If your USB-SATA bridge misreports `ROTA`, add `--disk-type ssd` or `--disk-type hdd` below.)*
3. Run a **dry run** first (writes nothing to the disk; auto-downloads `dist/usb-tree/` if missing, then verifies config, detected SSD/HDD type, Over-Provisioning math, 512-byte logical sector check, and host disk guards):
   ```bash
   sudo bash builder/flash-disk-direct.sh \
       --device /dev/sdX \
       --ssh-keys ~/.ssh/id_ed25519.pub \
       --dry-run
   ```
4. Flash the drive:
   ```bash
   sudo bash builder/flash-disk-direct.sh \
       --device /dev/sdX \
       --ssh-keys ~/.ssh/id_ed25519.pub
   ```
5. Safely disconnect the drive, install it into your WD My Cloud Home, connect Ethernet (Internet required on first boot for Docker/bundle packages) & power — it boots directly into Linux 6.18 LTS from SATA!

### Bonus: Creating a Ready-to-Flash Raw `.img` File

You can also generate a complete sparse raw disk image (for offline testing or cloning multiple identical WDMCH units; supports `M`, `G`, and `T` sizes):

```bash
# 64 GiB SSD image (auto defaults to 15% OP)
sudo bash builder/flash-disk-direct.sh \
    --image dist/wdmch-64g.img \
    --image-size 64G \
    --config config/wdmch-install.conf \
    --tree dist/usb-tree \
    --ssh-keys ~/.ssh/id_ed25519.pub

# 4 TiB NAS HDD image (0% OP = full NAS capacity)
sudo bash builder/flash-disk-direct.sh \
    --image dist/wdmch-4t-nas.img \
    --image-size 4T \
    --disk-type hdd \
    --config config/wdmch-install.conf \
    --tree dist/usb-tree \
    --ssh-keys ~/.ssh/id_ed25519.pub
```

---

## Option B — Windows 10/11 Host (`builder/flash-disk-direct.ps1`)

### Why WSL2 Passthrough?
Windows cannot natively format `ext4` filesystems or extract a Linux ARM64 rootfs while preserving POSIX permissions, ownership (`0:0`), symlinks, and special bits. However, **WSL2 supports raw physical disk passthrough (`wsl --mount --bare`)**.

Our PowerShell wrapper automates everything safely:
- Lists **only non-system / non-boot disks** (`-ListDisks`), displaying **`MediaType` (`SSD` / `HDD`)** and **`LogicalSectorSize`** (rejects incompatible native `4Kn` drives and Windows OS drives).
- Automatically forwards Windows' physical `SSD`/`HDD` `MediaType` as `--disk-type-hint` into WSL2 (working around Hyper-V virtual SCSI rotational masking!), or accepts an explicit `-DiskType ssd|hdd` override.
- Attaches the selected external drive raw into WSL2 (`wsl --mount \\.\PhysicalDriveN --bare`).
- Diffs `lsblk` before/after mount to target **only** the newly attached drive.
- Invokes `builder/flash-disk-direct.sh` inside WSL2 (full native `ext4`, `sfdisk`, `verona-tool`, adaptive SSD/HDD Over-Provisioning).
- Always detaches the drive cleanly (`wsl --unmount`) in a `finally` block, even on error.

### One-Time Prerequisites on Windows
1. Install WSL2 (if not already installed):
   ```powershell
   wsl --install -d Debian
   ```
2. Inside WSL2, install the required utilities once:
   ```bash
   sudo apt update && sudo apt install -y fdisk e2fsprogs btrfs-progs xz-utils util-linux golang-go openssl python3
   ```

### Steps (Run PowerShell as Administrator)

1. Create your installation config (once):
   ```powershell
   Copy-Item .\config\wdmch-install.conf.example .\config\wdmch-install.conf
   ```
2. Connect the SATA SSD (or 12 V-powered 3.5" HDD dock) via USB-to-SATA and list candidate non-system disks:
   ```powershell
   .\builder\flash-disk-direct.ps1 -ListDisks
   ```
3. Run a **dry run** first (e.g. for Disk `2`; auto-downloads & verifies `dist\usb-tree` on first run; optionally add `-DiskType hdd` or `-DiskType ssd` if `MediaType` shows `Unspecified`):
   ```powershell
   .\builder\flash-disk-direct.ps1 `
       -DiskNumber 2 `
       -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub" `
       -DryRun
   ```
4. Flash the drive (remove `-DryRun`):
   ```powershell
   .\builder\flash-disk-direct.ps1 `
       -DiskNumber 2 `
       -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub"
   ```
5. Unplug the USB-to-SATA adapter, install the drive inside your WD My Cloud Home, connect Ethernet (Internet required on first boot for Docker/bundle packages) and power on!
