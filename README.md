# WDMCH — Config-Driven Linux 6.18 Installer for WD My Cloud Home

A reproducible, config-driven **USB installer, direct PC disk flasher, and OS builder** for the single-bay **Western Digital My Cloud Home** (*Realtek RTD1295 "Monarch"*, 4x Cortex-A53, 1 GiB RAM).

Designed for reviving **diskless or repurposed WDMCH units** — whether as a **silent 2.5" SATA SSD micro-server** or as a **high-capacity 3.5" mechanical HDD NAS** (reusing the stock drive or installing a 2 TB – 20 TB+ NAS HDD) — booting **directly from the internal SATA drive** (no permanent USB stick required) on a modern **Linux 6.18 LTS** kernel.

> [!NOTE]
> **Project Status**: Architecture, config parser, adaptive SSD/HDD over-provisioning partition engine, modular first-boot provisioning, and CI test suite (sparse disk images + `sfdisk` + `verona-tool` verification) are implemented. End-to-end flashing validation on dedicated test hardware is tracked before cutting `v1.0.0`.

---

## Why This Project?

Most legacy WDMCH Linux guides rely on EOL kernels (`4.1.x` / `4.9.x`, which waste ~234 MiB of RAM and hit Realtek thermal/cgroup v1 bugs), manual 18-partition `dd` commands from a second Linux PC, degraded fake RAID1 (`md0/md1/md2`) on single-bay hardware, or permanent USB-stick booting.

This project combines the modern **`symops/monarch-6.18` (Linux 6.18.59 LTS)** kernel and **`symops/verona-tool`** with a clean, declarative installer:

- **100% Blob-Free Open-Source Installation (Zero Proprietary WD Files Required!)**: clean-room generated VERONA `FW_TABLE` (`p1`) + clean-room FAT32 `CONFIG` (`p18`) + open-source 6.18 GOLD rescue slots (disarming WD's Android factory-reset wipe!). See [docs/BLOB-FREE-BOOT.md](docs/BLOB-FREE-BOOT.md).
- **Full ~960 MiB usable RAM** (vs ~726 MiB on stock 4.9 kernels — **+32% usable RAM**).
- **Direct internal SATA boot**: installs to a blank SSD or HDD (via direct PC flash OR temporary FAT32 USB stick), updates `FW_TABLE` with verified checksums via `verona-tool`, then boots autonomously from SATA with no USB stick required.
- **No degraded `mdadm` RAID1 overhead**: mounts root cleanly by filesystem label (`LABEL=WDMCH_ROOT`), immune to `/dev/sda` vs `/dev/sdb` renumbering.
- **Adaptive SSD & Mechanical NAS HDD Support**:
  - **SSDs (`rotational=0`)**: automatically reserves **15%** unallocated Over-Provisioning tail, runs pre-partition `blkdiscard` (essential on used SSDs!), and enables weekly `fstrim`.
  - **Mechanical HDDs (`rotational=1`)**: automatically sets **0% OP** (allocating **100% of multi-TB NAS capacity** up to 20 TB+ via 64-bit GPT, with `ext4 -m 0` on `WDMCH_DATA`), skips `blkdiscard`/`fstrim`, extends SATA initrd spin-up window to 25 s, and offers optional `HDD_SPINDOWN_MINUTES` standby control.
  - **1 MiB sector alignment** (`p19` at LBA `499,712`) benefits **both** SSD NAND erase blocks and 4 KiB Advanced Format (`512e`) HDDs.
- **Single declarative config file (`wdmch-install.conf`)**: edit directly on the FAT32 USB stick or PC from Windows, macOS, or Linux (CRLF-safe) to choose distro, storage layout, network, SSH keys, ZRAM, and modular software bundles.
- **Multi-distro on one kernel**:
  - **Debian 13 ("Trixie") minimal ARM64** *(recommended default — full security support through 2028, LTS through 2030, native `glibc`/Docker/Kopia/systemd)*
  - **Alpine Linux 3.24 ARM64** *(ultra-lightweight OpenRC option for single-purpose appliances or pure `ksmbd` NAS / Docker micro-nodes)*
- **Hardware features enabled on 6.18 LTS**: 600–1400 MHz DVFS via G2227 PMIC, real 0 W hardware power-off, ARMv8 AES Crypto Extensions, cgroups v2, `BPF_JIT`, WireGuard, `ksmbd` in-kernel SMB3, ZRAM (`zstd`).

---

## Hardware Requirements (Internal Disk & USB Stick)

Full compatibility notes, thermals, PSU spin-up ratings, and USB-SATA adapter advice are in [docs/HARDWARE-REQUIREMENTS.md](docs/HARDWARE-REQUIREMENTS.md).

### Internal SATA Drive (SSD or Mechanical NAS HDD)

| Parameter | Requirement / Recommendation |
|---|---|
| **Interface** | SATA II / SATA III (`3 Gbps` / `6 Gbps`) — single internal bay |
| **Logical Sector Size** | **512 bytes (`512n` or Advanced Format `512e`) — REQUIRED.** Native **`4Kn`** drives are incompatible with Monarch U-Boot (blocked automatically by installer). |
| **Capacity** | **Minimum 8 GiB** (`>= 32 GiB` recommended) up to **20 TB+** (64-bit GPT; no 2 TiB limit). |
| **Form Factor** | **3.5" SATA HDD** (fits stock rubber caddy) or **2.5" SATA SSD** (same SATA pinout; use a 2.5"-to-3.5" bracket/spacers). |
| **NAS HDD Recommendations** | Prefer **CMR** drives (WD Red Plus/Pro, Seagate IronWolf, Toshiba N300) over SMR. Because Monarch is **fanless**, **5400 RPM** / low-power helium HDDs run noticeably cooler than hot 7200 RPM enterprise drives. High-draw 7200 RPM drives may benefit from a **12 V / 2.5–3 A** PSU (stock is 12 V / 1.5–2 A). |
| **Direct PC Flashing Adapter** | 2.5" SSDs work with a bus-powered USB-to-SATA cable; **3.5" HDDs require a 12 V externally powered USB-to-SATA adapter/dock** (or an internal PC SATA port). |

### USB Installer / Rescue Stick *(Workflow B & Recovery Only)*

| Parameter | Requirement / Recommendation |
|---|---|
| **Partition Table** | **MBR (`msdos`) with a single primary partition (`#1`)** — **NO GPT**, **NO partitionless "superfloppy"** format. |
| **Filesystem** | **FAT32** (`0x0c` W95 FAT32 LBA) — **exFAT, NTFS, and ext4 are NOT supported by U-Boot.** |
| **Capacity** | **Minimum 1 GiB**, **Recommended 2–32 GiB** (full kit is ~250–350 MiB; `<= 32 GiB` avoids Windows FAT32 GUI limits and improves 2015 U-Boot compatibility). |
| **USB Type** | **USB 2.0 strongly recommended** (highest compatibility with Monarch's 2015 U-Boot; most USB 3.0 sticks work, avoid cheap microSD readers and unpowered hubs). |
| **Layout** | Boot files (`sata.uImage`, `rescue.sata.dtb`, `rescue.root.sata.cpio.gz_pad.img` = exact **4,194,304 bytes**) must sit in **partition 1 root** — **NO `boot/` directory**. |

---

## Repository Layout

```text
├── config/
│   ├── sources.lock.env             # Pinned upstream versions & SHA-256 checksums
│   └── wdmch-install.conf.example   # Declarative install configuration template (SSD & HDD)
├── builder/                         # Host-side tools (Linux/CI + Windows PowerShell)
│   ├── fetch-upstream.sh            # Downloads pinned 6.18.59 kernel/modules + builds static verona-tool
│   ├── gen-clean-fwtable.py         # Clean-room VERONA FW_TABLE (p1) generator (zero proprietary blobs!)
│   ├── build-clean-boot-parts.sh    # Generates clean-room FW_TABLE + p18 CONFIG FAT32 (bootConfig)
│   ├── build-sataboot-initrd.sh     # Builds clean SATA boot initrd (LABEL=WDMCH_ROOT + 25s HDD spin-up + rescue)
│   ├── build-rescue-initrd.sh       # Builds USB rescue installer initrd
│   ├── build-rootfs-debian13.sh     # Builds minimal Debian 13 (Trixie) ARM64 rootfs
│   ├── build-rootfs-alpine.sh       # Builds minimal Alpine 3.24 ARM64 rootfs (with PMIC module loading)
│   ├── extract-vendor-blobs.sh      # Extracts & verifies user-supplied WD firmware blobs (never in Git)
│   ├── assemble-usb-tree.sh         # Packages the complete FAT32 USB tree + manifest
│   ├── prepare-usb.sh               # Formats MBR+FAT32, writes & verifies the USB stick on Linux
│   ├── prepare-usb.ps1              # Writes & verifies the FAT32 USB stick on Windows (PowerShell)
│   ├── flash-disk-direct.sh         # Direct PC-to-Disk flasher on Linux (SSD/HDD + raw --image mode)
│   └── flash-disk-direct.ps1        # Direct PC-to-Disk flasher on Windows (via WSL2 --mount --bare)
├── installer/                       # Runs ON the WDMCH during USB rescue boot
│   ├── install-wdmch.sh             # Main installer (--dry-run, --disk-type, --config, confirmations)
│   ├── backup-vendor-firmware.sh    # Backs up p1..p18 from an existing WDMCH disk
│   └── lib/
│       ├── config-parser.sh         # CRLF-safe strict config parser & validator
│       ├── disk-layout.sh           # GPT p1..p18 + aligned root/swap/data + adaptive SSD/HDD OP math
│       └── safety-checks.sh         # Guards against USB stick, 4Kn drives, undersized disks, lockout
├── provisioning/                    # Idempotent first-boot provisioning modules
│   ├── firstboot-runner.sh          # One-shot first-boot orchestrator (/var/log/wdmch-firstboot.log)
│   ├── debian/                      # base-tuning (fstrim auto, HDD spindown), docker, podman, ksmbd, samba, kopia, firewall, extras
│   └── alpine/                      # base-tuning (OpenRC + PMIC + fstrim auto + HDD spindown), docker, ksmbd, firewall
├── docs/                            # Technical documentation & hardware compatibility specs
├── tests/                           # Automated CI tests (config, SSD/HDD partition math, sfdisk, guards)
└── .github/workflows/               # ShellCheck, automated tests, and reproducible release builds
```

---

## Two Installation Workflows

Choose whichever method is most convenient — **both use the exact same `wdmch-install.conf` and produce an autonomous SATA-booting SSD or NAS HDD**:

### Workflow A — Direct PC-to-Disk Flashing *(Fastest — No USB Stick Needed!)*

Attach your SATA SSD (USB-to-SATA cable) or 3.5" mechanical HDD (**12 V-powered** USB-to-SATA dock or internal SATA port) to a Linux or Windows PC, flash it directly, install it into the WDMCH, and power on:

- **Linux**:
  ```bash
  sudo bash builder/flash-disk-direct.sh --device /dev/sdX --config config/wdmch-install.conf --ssh-keys ~/.ssh/id_ed25519.pub --dry-run
  sudo bash builder/flash-disk-direct.sh --device /dev/sdX --config config/wdmch-install.conf --ssh-keys ~/.ssh/id_ed25519.pub
  # Tip: if a USB-SATA bridge misreports SSD vs HDD, add --disk-type ssd or --disk-type hdd
  ```
- **Windows (PowerShell as Administrator + WSL2)**:
  ```powershell
  .\builder\flash-disk-direct.ps1 -ListDisks
  .\builder\flash-disk-direct.ps1 -DiskNumber 2 -ConfigPath .\config\wdmch-install.conf -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub" -DryRun
  .\builder\flash-disk-direct.ps1 -DiskNumber 2 -ConfigPath .\config\wdmch-install.conf -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub"
  # Tip: MediaType (SSD/HDD) is auto-forwarded; override with -DiskType hdd or -DiskType ssd if needed
  ```

See [docs/DIRECT-DISK-FLASHING.md](docs/DIRECT-DISK-FLASHING.md) for full details (including `--image` raw disk image generation up to multi-TB).

### Workflow B — FAT32 USB Stick Installer *(No SATA Adapter Needed)*

1. **Build or download the self-contained open-source USB kit** *(no proprietary WD blobs required!)*:
   - **Option A (GitHub Releases)**: Download the latest `wdmch-usb-kit-*.zip` from Releases.
   - **Option B (Build locally on Linux)**:
     ```bash
     make build-usb
     ```

2. **Configure your installation**:
   Copy `config/wdmch-install.conf.example` to `wdmch-install.conf` on the FAT32 USB stick root, add your SSH public key to `authorized_keys`, and customize:
   - `DISTRO` (`debian13` or `alpine324`)
   - `DISK_TYPE` (`auto`, `ssd`, or `hdd`), `ROOT_SIZE_GB`, `SWAP_SIZE_GB`, `DATA_SIZE_GB`, `OVERPROVISION_PCT` (`auto` = 15% on SSD / 0% on HDD), `SSD_BLKDISCARD` (`auto`), `HDD_SPINDOWN_MINUTES`
   - `CONTAINER_RUNTIME` (`docker`, `podman`, or `none`), `FILESHARING` (`none`, `ksmbd`, or `samba`), `INSTALL_KOPIA`, etc.

3. **Prepare the MBR + FAT32 USB stick**:
   - Linux: `sudo bash builder/prepare-usb.sh --device /dev/sdX --tree dist/usb-tree`
   - Windows: `.\builder\prepare-usb.ps1 -DriveLetter E -TreePath .\dist\usb-tree`

4. **Install onto the WDMCH**:
   - Insert your SATA SSD or mechanical HDD into the WDMCH and plug the FAT32 USB stick into the rear USB port.
   - Hold the recessed **Reset** button while powering on (or just power on with a blank drive).
   - Connect to the rescue shell over the network and run:
     ```sh
     install-wdmch.sh --dry-run    # Inspect detected SSD/HDD type, partition layout & OP first!
     install-wdmch.sh              # Confirm and install to internal SATA drive
     reboot -f
     ```
   - Remove the USB stick: the WDMCH boots directly from the internal SATA drive and completes first-boot provisioning automatically.

---

## Documentation

- [docs/HARDWARE-REQUIREMENTS.md](docs/HARDWARE-REQUIREMENTS.md) — **Internal SATA disk (SSD & NAS HDD) and USB stick specifications**, 512e vs 4Kn, CMR vs SMR, thermals, PSU ratings, and adapters
- [docs/SSD-OVERPROVISIONING.md](docs/SSD-OVERPROVISIONING.md) — Adaptive SSD/HDD Over-Provisioning, `blkdiscard` on used SSDs, full-capacity multi-TB NAS sizing, and HDD spindown
- [docs/BLOB-FREE-BOOT.md](docs/BLOB-FREE-BOOT.md) — How 100% blob-free clean-room SATA booting works (with U-Boot source proof)
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — RTD1295 boot chain, GPT `p1..p18`, `FW_TABLE`, and `verona-tool`
- [docs/DIRECT-DISK-FLASHING.md](docs/DIRECT-DISK-FLASHING.md) — Direct PC-to-Disk flashing on Linux & Windows (SSD & HDD, no USB stick needed)
- [docs/CONFIG-REFERENCE.md](docs/CONFIG-REFERENCE.md) — Complete reference for `wdmch-install.conf`
- [docs/VENDOR-BLOBS.md](docs/VENDOR-BLOBS.md) — Optional legacy vendor-blob fallback
- [docs/RECOVERY.md](docs/RECOVERY.md) — USB rescue boot, SATA initrd rescue fallback, and U-Boot 4.2.2 upgrade

---

## Credits & Upstream Projects

This project stands on the shoulders of the WD My Cloud Home open-source community (full list in [CREDITS.md](CREDITS.md)):

- **[symops / symo](https://github.com/symops)** — [`symops/monarch-6.18`](https://github.com/symops/monarch-6.18) (Linux 6.18 LTS Monarch kernel), [`symops/verona-tool`](https://github.com/symops/verona-tool) (VERONA firmware table tool), and 4PDA Monarch work
- **[Fireblossom](https://github.com/Fireblossom)** — [`Fireblossom/wd-mch-kernel`](https://github.com/Fireblossom/wd-mch-kernel) (foundational 4.9 -> 6.18 RTD1295 porting groundwork)
- **[qzydustin](https://github.com/qzydustin)** — Hardware testing, G2227 PMIC DVFS, power-off, jumbo MTU, USB VBUS, and `BPF_JIT` contributions
- **[dominicusin](https://github.com/dominicusin)** — [`dominicusin/alpine-wdmch-builder`](https://github.com/dominicusin/alpine-wdmch-builder) (inspiration for CI validation, pinned provenance, and safety guards)
- **[sgissi](https://github.com/sgissi)** — [`sgissi/wdmch-tools`](https://github.com/sgissi/wdmch-tools) (`fwtablectl`), plus **Alex-N (Lötzimmer)**, **4PDA WD My Cloud pioneers**, and **Andreas Färber** (mainline RTD129x support)

---

## Warnings

- **Single-bay WD My Cloud Home (RTD1295 / Monarch) ONLY.** Do **not** use on WD My Cloud Home Duo (RTD1296 / Pelican).
- Installing onto an internal drive **destroys existing data** on that drive. Always verify the target device and run `--dry-run` first.
- This project is independent community software and is not affiliated with Western Digital. Use at your own risk.

## License

MIT License — see [LICENSE](LICENSE).
