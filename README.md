# WDMCH — Config-Driven Linux 6.18 Installer for WD My Cloud Home

A reproducible, config-driven **USB installer, direct PC disk flasher, and OS builder** for the single-bay **Western Digital My Cloud Home** (*Realtek RTD1295 "Monarch"*, 4x Cortex-A53, 1 GiB RAM).

Designed for reviving **diskless or repurposed WDMCH units** — whether as a **silent 2.5" SATA SSD micro-server** or as a **high-capacity 3.5" mechanical HDD NAS** (reusing the stock drive or installing a 2 TB – 20 TB+ NAS HDD) — booting **directly from the internal SATA drive** (no permanent USB stick required) on a modern **Linux 6.18 LTS** kernel.

> [!NOTE]
> **Project Status (`v0.1.0-alpha.5` Pre-release)**: Architecture, config parser, adaptive SSD/HDD over-provisioning partition engine, modular first-boot provisioning, cross-platform Desktop GUI installer (`gui/`), and automated CI tests (sparse disk images + `sfdisk` + live `verona-tool` clean-room `FW_TABLE` + GUI unit tests) are implemented and verified in CI. **End-to-end testing on physical Monarch hardware is still pending** before cutting `v1.0.0` — always run `--dry-run` first!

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
- **Hardware features enabled on 6.18 LTS**: 600–1400 MHz DVFS via G2227 PMIC, real 0 W hardware power-off, ARMv8 AES Crypto Extensions, cgroups v2, `BPF_JIT`, WireGuard, `ksmbd` in-kernel SMB3, USB 3.0 + UASP (`exfat`/`ntfs3`/`ext4`), ZRAM (`lzo-rle` default, `zstd`/`lz4` supported on custom kernels).
- **Non-destructive Boot & Kernel Updates (`wdmch-update`)**: update `sata.uImage`, `rescue.sata.dtb`, `sataboot-rootfs.bin`, and `/lib/modules/` later over SSH from GitHub Releases (`wdmch-update --online`), offline from a USB stick (`wdmch-update --from-usb`), or via USB rescue (`install-wdmch.sh --upgrade-boot-only`) with automatic backups, `--rollback`, and zero loss of user data. See [docs/USB-STORAGE-AND-UPDATES.md](docs/USB-STORAGE-AND-UPDATES.md).

---

## How It Works & When Internet Is Required

This Git repository is intentionally tiny (**~200 KB**) because it stores **only scripts, configuration templates, tests, and pinned SHA-256 checksums** — zero binary blobs, kernel images, or OS tarballs are tracked in Git.

Instead, the process works in **3 clear stages**:

| Stage | What Happens | Internet Needed? | Notes |
|---|---|---|---|
| **1. Obtain OS Kit** (`dist/usb-tree/`) | Downloads & SHA-256 verifies the prebuilt `wdmch-usb-kit-*.zip` (Linux 6.18.59 kernel, modules, initrds, `verona-tool`, clean-boot metadata, and minimal Debian 13 + Alpine 3.24 ARM64 rootfs tarballs) | **Yes (once)** | **Automatic!** Running `flash-disk-direct.*` or `prepare-usb.*` downloads and verifies the kit into `dist/usb-tree/` on first run (or run `make fetch-kit` / `make build-usb` on Linux/WSL2). |
| **2. Flash USB Stick or SATA Disk** | Writes `p1..p18` + `WDMCH_ROOT`/`WDMCH_DATA` and extracts the local rootfs `.tar.xz` onto the drive | **No** *(offline OS/kernel)* | Extracts directly from `dist/usb-tree/` or the USB stick. *(Exception: on a Linux/WSL2 PC in Workflow A, the first run may compile host `verona-tool` via Go if not cached yet.)* |
| **3. First Boot on WDMCH** | `wdmch-firstboot` (`firstboot-runner.sh`) installs optional software bundles from `wdmch-install.conf` (Docker/Podman, `ksmbd`/Samba, Kopia, `smartmontools`, `nftables`, `hdparm`, etc.) | **Yes (on the WDMCH)** | Keeps the OS kit compact and up-to-date. If the WDMCH is offline at first boot, base Linux + SSH still start normally and provisioning retries automatically on future boots. |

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
│   ├── fetch-kit.sh                 # Auto-downloads & SHA-256 verifies prebuilt kit from GitHub Releases
│   ├── fetch-upstream.sh            # (Advanced) Downloads pinned 6.18.59 kernel/modules + builds static verona-tool
│   ├── lib-verona-check.sh          # Verifies static ELF linking (Alpine musl guard) & kernel ZRAM config
│   ├── gen-clean-fwtable.py         # Clean-room VERONA FW_TABLE (p1) generator (zero proprietary blobs!)
│   ├── build-clean-boot-parts.sh    # Generates clean-room FW_TABLE + p18 CONFIG FAT32 (bootConfig)
│   ├── build-sataboot-initrd.sh     # Builds clean SATA boot initrd (LABEL=WDMCH_ROOT + 25s HDD spin-up + USB VBUS + rescue)
│   ├── build-rescue-initrd.sh       # Builds USB rescue installer initrd (4 MiB U-Boot contract)
│   ├── build-rescue-tools.sh        # Packages ARM64 sfdisk/lsblk/mkfs into payload/rescue-tools.tar.xz
│   ├── build-rootfs-debian13.sh     # Builds minimal Debian 13 (Trixie) ARM64 rootfs (systemd-resolved nostub)
│   ├── build-rootfs-alpine.sh       # Builds minimal Alpine 3.24 ARM64 rootfs (with PMIC module loading)
│   ├── extract-vendor-blobs.sh      # Extracts & verifies user-supplied WD firmware blobs (never in Git)
│   ├── assemble-usb-tree.sh         # Packages the complete FAT32 USB tree + manifest
│   ├── build-boot-update.sh         # Packages compact OTA/USB wdmch-boot-update-*.tar.xz bundle
│   ├── prepare-usb.sh               # Formats MBR+FAT32, writes & verifies the USB stick on Linux
│   ├── prepare-usb.ps1              # Formats (-Format) or writes & verifies the FAT32 USB stick on Windows
│   ├── prepare-usb-macos.sh         # Formats MBR+FAT32, writes & verifies the USB stick on macOS
│   ├── flash-disk-direct.sh         # Direct PC-to-Disk flasher on Linux (SSD/HDD + raw --image mode)
│   └── flash-disk-direct.ps1        # Direct PC-to-Disk flasher on Windows (via WSL2 --mount --bare)
├── gui/                             # Cross-platform Desktop GUI Installer (Electron: Windows, Linux, macOS)
│   ├── locales/                     # Community-translatable JSON locales (en.json, it.json)
│   ├── src/core/                    # Config validator, GPT/OP math, disk detector, kit fetcher, executor
│   ├── src/renderer/                # 4-step wizard UI with live partition bar & mandatory dry-run gate
│   └── test/                        # Automated Node.js unit tests (config, disk layout, probes, i18n)
├── installer/                       # Runs ON the WDMCH during USB rescue boot
│   ├── install-wdmch.sh             # Main installer (--dry-run, --upgrade-boot-only, --disk-type, --config)
│   ├── wdmch-update.sh              # Unified OTA (GitHub) & offline USB boot/kernel updater + rollback
│   ├── backup-vendor-firmware.sh    # Backs up p1..p18 from an existing WDMCH disk
│   └── lib/
│       ├── config-parser.sh         # CRLF-safe strict config parser & validator
│       ├── disk-layout.sh           # GPT p1..p18 + aligned root/swap/data + adaptive SSD/HDD OP math
│       └── safety-checks.sh         # Guards against USB stick, 4Kn drives, undersized disks, lockout
├── provisioning/                    # Idempotent first-boot provisioning modules
│   ├── firstboot-runner.sh          # One-shot first-boot orchestrator (/var/log/wdmch-firstboot.log)
│   ├── pstore-save-common.sh        # Archives ramoops panic dumps & last-console (/var/log/wdmch-pstore/) on boot
│   ├── usb-automount-common.sh      # Installs /mnt/usb/<label> hot-plug automounter & wdmch-usb-eject
│   ├── debian/                      # base-tuning (ZRAM fallback, fstrim auto, HDD spindown, pstore), native systemd watchdog, docker, podman, ksmbd, samba, kopia, firewall, usb-automount
│   └── alpine/                      # base-tuning (OpenRC + PMIC + ZRAM fallback + fstrim + HDD spindown + pstore), BusyBox watchdog, docker, ksmbd, firewall, usb-automount
├── docs/                            # Technical documentation & hardware compatibility specs
├── tests/                           # Automated CI tests (config, SSD/HDD partition math, sfdisk, guards, Phase 1 & audit regressions)
└── .github/workflows/               # ShellCheck, automated tests, and reproducible release builds
```

---

## Desktop GUI Application (Windows, Linux, macOS)

Prefer a guided visual interface alongside the CLI? Use **WDMCH Installer** (`gui/`), a cross-platform desktop app with:

- **Two clear workflows side by side**: **USB Installer Stick** or **Direct Disk Formatting (SSD / HDD)**, each with a concise everyday summary and collapsible expert details.
- **Optional automatic OS & Kernel kit**: automatically downloads and SHA-256 verifies the prebuilt release kit when needed, inspects `manifest.json` & `verona-tool` ELF static linking inside the `?` kit popover, and supports local folder selection for offline/custom builds.
- **Safe drive detection & system-disk lock**: scans connected USB sticks and non-system SSD/HDD drives on demand (with manual Refresh), blocks incompatible native `4Kn` drives, and **permanently locks** your computer's OS disk.
- **Interactive partition layout & safe guardrails**: live stacked partition bar, adaptive SSD (15% OP + TRIM) vs HDD (0% OP full NAS capacity) defaults or clamped manual controls, stock-safe `lzo-rle` ZRAM defaults (with fallback warnings for `zstd`/`lz4`), Alpine dynamic `verona-tool` guard, and anti-lockout SSH validation.
- **Mandatory Dry-Run verification & danger lock**: requires passing a zero-write simulation (validating config, kit checksums, and GPT math) before unlocking formatting/writing, followed by a `FORMAT` confirmation prompt.
- **Multilingual & community-translatable**: ships with **English** and **Italiano**, live custom JSON locale loading, and built-in template export — see [docs/TRANSLATIONS.md](docs/TRANSLATIONS.md).

Run from source (requires Node.js):
```bash
cd gui
npm install
npm start
```
Prebuilt packages (`.exe` / `.AppImage` / `.dmg`) are attached to GitHub Releases.

---

## Two Installation Workflows

Choose whichever method is most convenient — **both use the exact same `wdmch-install.conf`, automatically download & verify the prebuilt OS kit from GitHub Releases on first run, and produce an autonomous SATA-booting SSD or NAS HDD**.

### Workflow A — Direct PC-to-Disk Flashing *(Fastest — No USB Stick Needed!)*

Attach your SATA SSD (USB-to-SATA cable) or 3.5" mechanical HDD (**12 V-powered** USB-to-SATA dock or internal SATA port) to a Linux or Windows PC, flash it directly, install it into the WDMCH, and power on:

1. **Create & edit your configuration** *(once)*:
   - Linux: `cp config/wdmch-install.conf.example config/wdmch-install.conf`
   - Windows: `Copy-Item .\config\wdmch-install.conf.example .\config\wdmch-install.conf`
   - Edit `config/wdmch-install.conf` (choose `DISTRO`, `CONTAINER_RUNTIME`, `FILESHARING`, etc.).
2. **Dry-run, then flash** *(automatically downloads & verifies `dist/usb-tree/` on first run!)*:
   - **Linux**:
     ```bash
     sudo bash builder/flash-disk-direct.sh --device /dev/sdX --ssh-keys ~/.ssh/id_ed25519.pub --dry-run
     sudo bash builder/flash-disk-direct.sh --device /dev/sdX --ssh-keys ~/.ssh/id_ed25519.pub
     # Tip: if a USB-SATA bridge misreports SSD vs HDD, add --disk-type ssd or --disk-type hdd
     ```
   - **Windows (PowerShell as Administrator + WSL2)**:
     ```powershell
     .\builder\flash-disk-direct.ps1 -ListDisks
     .\builder\flash-disk-direct.ps1 -DiskNumber 2 -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub" -DryRun
     .\builder\flash-disk-direct.ps1 -DiskNumber 2 -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub"
     # Tip: MediaType (SSD/HDD) is auto-forwarded; override with -DiskType hdd or -DiskType ssd if needed
     ```
3. **Install the drive into the WDMCH** with Ethernet connected and power on — wait ~2–5 minutes (needs Internet on first boot to install Docker/Samba/extras), then SSH in: `ssh root@<wdmch-ip>`.

See [docs/DIRECT-DISK-FLASHING.md](docs/DIRECT-DISK-FLASHING.md) for full details (including `--image` raw disk image generation up to multi-TB, `--no-auto-fetch`, and WSL2 setup).

### Workflow B — FAT32 USB Stick Installer *(No SATA Adapter Needed)*

1. **Create & edit your configuration**:
   Copy `config/wdmch-install.conf.example` to `config/wdmch-install.conf` and customize:
   - `DISTRO` (`debian13` or `alpine324`)
   - `DISK_TYPE` (`auto`, `ssd`, or `hdd`), `ROOT_SIZE_GB`, `SWAP_SIZE_GB`, `DATA_SIZE_GB`, `OVERPROVISION_PCT` (`auto` = 15% on SSD / 0% on HDD), `SSD_BLKDISCARD` (`auto`), `HDD_SPINDOWN_MINUTES`
   - `CONTAINER_RUNTIME` (`docker`, `podman`, or `none`), `FILESHARING` (`none`, `ksmbd`, or `samba`), `INSTALL_KOPIA`, etc.

2. **Prepare the MBR + FAT32 USB stick** *(automatically downloads & verifies `dist/usb-tree/` from GitHub Releases on first run!)*:
   - **Linux**: `sudo bash builder/prepare-usb.sh --device /dev/sdX --config config/wdmch-install.conf --ssh-keys ~/.ssh/id_ed25519.pub`
   - **Windows** *(existing MBR+FAT32 stick)*: `.\builder\prepare-usb.ps1 -DriveLetter E -ConfigPath .\config\wdmch-install.conf -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub"`
   - **Windows** *(clean format MBR+FAT32 as Administrator)*: `.\builder\prepare-usb.ps1 -DiskNumber 2 -Format -ConfigPath .\config\wdmch-install.conf -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub"`
   - **macOS**: `sudo bash builder/prepare-usb-macos.sh --device /dev/diskN --config config/wdmch-install.conf --ssh-keys ~/.ssh/id_ed25519.pub`
   *(Optional advanced build from scratch on Linux/WSL2 instead of downloading the release kit: run `make build-usb` first.)*

3. **Install onto the WDMCH**:
   - Insert your SATA SSD or mechanical HDD into the WDMCH and plug the FAT32 USB stick into the rear USB port.
   - Hold the recessed **Reset** button while powering on (or just power on with a blank drive).
   - Connect to the rescue shell over the network (`telnet <ip>`) and run:
     ```sh
     install-wdmch.sh --dry-run    # Inspect detected SSD/HDD type, partition layout & OP first!
     install-wdmch.sh              # Confirm and install to internal SATA drive
     reboot -f
     ```
   - Remove the USB stick: the WDMCH boots directly from the internal SATA drive and completes first-boot provisioning automatically over Internet.

---

## Documentation

- [docs/HARDWARE-REQUIREMENTS.md](docs/HARDWARE-REQUIREMENTS.md) — **Internal SATA disk (SSD & NAS HDD) and USB stick specifications**, 512e vs 4Kn, CMR vs SMR, thermals, PSU ratings, and adapters
- [docs/SSD-OVERPROVISIONING.md](docs/SSD-OVERPROVISIONING.md) — Adaptive SSD/HDD Over-Provisioning, `blkdiscard` on used SSDs, full-capacity multi-TB NAS sizing, and HDD spindown
- [docs/BLOB-FREE-BOOT.md](docs/BLOB-FREE-BOOT.md) — How 100% blob-free clean-room SATA booting works (with U-Boot source proof)
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — RTD1295 boot chain, GPT `p1..p18`, `FW_TABLE`, and `verona-tool`
- [docs/DIRECT-DISK-FLASHING.md](docs/DIRECT-DISK-FLASHING.md) — Direct PC-to-Disk flashing on Linux & Windows (SSD & HDD, no USB stick needed)
- [docs/CONFIG-REFERENCE.md](docs/CONFIG-REFERENCE.md) — Complete reference for `wdmch-install.conf`
- [docs/VENDOR-BLOBS.md](docs/VENDOR-BLOBS.md) — Optional legacy vendor-blob fallback
- [docs/RECOVERY.md](docs/RECOVERY.md) — USB rescue boot, SATA initrd rescue fallback, `wdmch-update`, and U-Boot 4.2.2 upgrade
- [docs/USB-STORAGE-AND-UPDATES.md](docs/USB-STORAGE-AND-UPDATES.md) — External USB 3.0 NAS storage (`ENABLE_USB_AUTOMOUNT`), safe eject, and OTA/USB kernel updates
- [docs/TRANSLATIONS.md](docs/TRANSLATIONS.md) — How to translate the Desktop GUI app into new languages via JSON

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
