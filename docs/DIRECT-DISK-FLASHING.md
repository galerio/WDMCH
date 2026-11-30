# Direct PC-to-SSD Flashing (No WDMCH USB Stick Required!)

If you prefer to prepare a fresh or used SATA SSD directly on your PC (using a cheap USB-to-SATA adapter or an internal SATA port) and simply install the ready-to-boot SSD into your WD My Cloud Home — **skipping the WDMCH USB rescue boot and Reset button altogether** — use our direct flashing tools.

Both tools read the exact same `wdmch-install.conf` (including SSD Over-Provisioning, `blkdiscard`, distro choice, SSH keys, and first-boot modules) and flash the SATA boot slots with verified checksums via `verona-tool`.

---

## Option A — Linux Host (`builder/flash-disk-direct.sh`)

### Prerequisites
- Linux PC (`x86_64` or `arm64`) with `sfdisk`, `mkfs.ext4`, `tar`, `xz`, `openssl` (optional `btrfs-progs`, `blkdiscard`)
- Go (`golang-go`) to compile the host-native pure-Go `verona-tool` automatically (or an already compiled `build/verona-tool-host`)
- The assembled USB kit (`dist/usb-tree/`) + your locally extracted `vendor-blobs/` (see [VENDOR-BLOBS.md](VENDOR-BLOBS.md))

### Steps

1. Connect the blank/used SATA SSD to your Linux PC and identify its device path:
   ```bash
   lsblk -o NAME,SIZE,MODEL,TRAN
   ```
2. Run a **dry run** first (writes nothing; verifies config, Over-Provisioning math, and host disk guards):
   ```bash
   sudo bash builder/flash-disk-direct.sh \
       --device /dev/sdX \
       --config config/wdmch-install.conf \
       --tree dist/usb-tree \
       --vendor-blobs vendor-blobs \
       --ssh-keys ~/.ssh/id_ed25519.pub \
       --dry-run
   ```
3. Flash the SSD:
   ```bash
   sudo bash builder/flash-disk-direct.sh \
       --device /dev/sdX \
       --config config/wdmch-install.conf \
       --tree dist/usb-tree \
       --vendor-blobs vendor-blobs \
       --ssh-keys ~/.ssh/id_ed25519.pub
   ```
4. Safely disconnect the SSD, slide it into your WD My Cloud Home, connect Ethernet & power — it boots directly into Linux 6.18 LTS from SATA!

### Bonus: Creating a Ready-to-Flash Raw `.img` File

You can also generate a complete sparse raw disk image (for offline testing or cloning multiple identical WDMCH units):

```bash
sudo bash builder/flash-disk-direct.sh \
    --image dist/wdmch-64g.img \
    --image-size 64G \
    --config config/wdmch-install.conf \
    --tree dist/usb-tree \
    --vendor-blobs vendor-blobs \
    --ssh-keys ~/.ssh/id_ed25519.pub
```

---

## Option B — Windows 10/11 Host (`builder/flash-disk-direct.ps1`)

### Why WSL2 Passthrough?
Windows cannot natively format `ext4` filesystems or extract a Linux ARM64 rootfs while preserving POSIX permissions, ownership (`0:0`), symlinks, and special bits. However, **WSL2 supports raw physical disk passthrough (`wsl --mount --bare`)**.

Our PowerShell wrapper automates everything safely:
- Lists **only non-system / non-boot disks** (`-ListDisks`) and strictly refuses to touch your Windows OS drive.
- Attaches the selected external SSD raw into WSL2 (`wsl --mount \\.\PhysicalDriveN --bare`).
- Diffs `lsblk` before/after mount to target **only** the newly attached drive.
- Invokes `builder/flash-disk-direct.sh` inside WSL2 (full native `ext4`, `sfdisk`, `verona-tool`, Over-Provisioning).
- Always detaches the SSD cleanly (`wsl --unmount`) in a `finally` block, even on error.

### One-Time Prerequisites on Windows
1. Install WSL2 (if not already installed):
   ```powershell
   wsl --install -d Debian
   ```
2. Inside WSL2, install the required utilities once:
   ```bash
   sudo apt update && sudo apt install -y fdisk e2fsprogs btrfs-progs xz-utils util-linux golang-go openssl
   ```

### Steps (Run PowerShell as Administrator)

1. Connect the SATA SSD via USB-to-SATA adapter and list candidate non-system disks:
   ```powershell
   .\builder\flash-disk-direct.ps1 -ListDisks
   ```
2. Run a **dry run** first (e.g. for Disk `2`):
   ```powershell
   .\builder\flash-disk-direct.ps1 `
       -DiskNumber 2 `
       -ConfigPath .\config\wdmch-install.conf `
       -TreePath .\dist\usb-tree `
       -VendorBlobsPath .\vendor-blobs `
       -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub" `
       -DryRun
   ```
3. Flash the SSD (remove `-DryRun`):
   ```powershell
   .\builder\flash-disk-direct.ps1 `
       -DiskNumber 2 `
       -ConfigPath .\config\wdmch-install.conf `
       -TreePath .\dist\usb-tree `
       -VendorBlobsPath .\vendor-blobs `
       -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub"
   ```
4. Unplug the USB-to-SATA adapter, install the SSD inside your WD My Cloud Home, and power on!
