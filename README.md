# WDMCH — Config-Driven Linux 6.18 Installer for WD My Cloud Home

A reproducible, config-driven **USB installer and OS builder** for the single-bay **Western Digital My Cloud Home** (*Realtek RTD1295 "Monarch"*, 4x Cortex-A53, 1 GiB RAM).

Designed specifically for reviving **diskless / repurposed WDMCH units with fresh or used SATA SSDs**, booting **directly from the internal SATA drive** (no permanent USB stick required) on a modern **Linux 6.18 LTS** kernel.

> [!NOTE]
> **Project Status**: Architecture, config parser, SSD over-provisioning partition engine, modular first-boot provisioning, and CI test suite (sparse disk images + `sfdisk` verification) are implemented. End-to-end flashing validation on dedicated test hardware is tracked before cutting `v1.0.0`.

---

## Why This Project?

Most legacy WDMCH Linux guides rely on EOL kernels (`4.1.x` / `4.9.x`, which waste ~234 MiB of RAM and hit Realtek thermal/cgroup v1 bugs), manual 18-partition `dd` commands from a second Linux PC, degraded fake RAID1 (`md0/md1/md2`) on single-bay hardware, or permanent USB-stick booting.

This project combines the modern **`symops/monarch-6.18` (Linux 6.18.59 LTS)** kernel and **`symops/verona-tool`** with a clean, declarative installer:

- **100% Blob-Free Open-Source Installation (Zero Proprietary WD Files Required!)**: clean-room generated VERONA `FW_TABLE` (`p1`) + clean-room FAT32 `CONFIG` (`p18`) + open-source 6.18 GOLD rescue slots (disarming WD's Android factory-reset wipe!). See [docs/BLOB-FREE-BOOT.md](docs/BLOB-FREE-BOOT.md).
- **Full ~960 MiB usable RAM** (vs ~726 MiB on stock 4.9 kernels — **+32% usable RAM**).
- **Direct internal SATA boot**: installs to a blank SSD via a temporary FAT32 USB stick, updates `FW_TABLE` with verified checksums via `verona-tool`, then boots autonomously from SATA with the USB stick removed.
- **No degraded `mdadm` RAID1 overhead**: mounts root cleanly by filesystem label (`LABEL=WDMCH_ROOT`), immune to `/dev/sda` vs `/dev/sdb` renumbering.
- **First-class SSD Over-Provisioning**: configurable root/swap/data sizes, percentage or fixed-GB unallocated tail for bad-block sparing & wear-leveling, 1 MiB sector alignment, and optional `blkdiscard` (essential for used SSDs!).
- **Single declarative config file (`wdmch-install.conf`)**: edit directly on the FAT32 USB stick from Windows, macOS, or Linux (CRLF-safe) to choose distro, partition layout, network, SSH keys, ZRAM, and modular software bundles.
- **Multi-distro on one kernel**:
  - **Debian 13 ("Trixie") minimal ARM64** *(recommended default — full security support through 2028, LTS through 2030, native `glibc`/Docker/Kopia/systemd)*
  - **Alpine Linux 3.24 ARM64** *(ultra-lightweight OpenRC option for single-purpose appliances or Docker-only micro-nodes)*
- **Hardware features enabled on 6.18 LTS**: 600–1400 MHz DVFS via G2227 PMIC, real 0 W hardware power-off, ARMv8 AES Crypto Extensions, cgroups v2, `BPF_JIT`, WireGuard, `ksmbd` in-kernel SMB3, ZRAM (`zstd`).

---

## Repository Layout

```text
├── config/
│   ├── sources.lock.env             # Pinned upstream versions & SHA-256 checksums
│   └── wdmch-install.conf.example   # Declarative install configuration template
├── builder/                         # Host-side tools (Linux/CI + Windows PowerShell)
│   ├── fetch-upstream.sh            # Downloads pinned 6.18.59 kernel/modules + builds static verona-tool
│   ├── gen-clean-fwtable.py         # Clean-room VERONA FW_TABLE (p1) generator (zero proprietary blobs!)
│   ├── build-clean-boot-parts.sh    # Generates clean-room FW_TABLE + p18 CONFIG FAT32 (bootConfig)
│   ├── build-sataboot-initrd.sh     # Builds clean SATA boot initrd (LABEL=WDMCH_ROOT + rescue fallback)
│   ├── build-rescue-initrd.sh       # Builds USB rescue installer initrd
│   ├── build-rootfs-debian13.sh     # Builds minimal Debian 13 (Trixie) ARM64 rootfs
│   ├── build-rootfs-alpine.sh       # Builds minimal Alpine 3.24 ARM64 rootfs (with PMIC module loading)
│   ├── extract-vendor-blobs.sh      # Extracts & verifies user-supplied WD firmware blobs (never in Git)
│   ├── assemble-usb-tree.sh         # Packages the complete FAT32 USB tree + manifest
│   ├── prepare-usb.sh               # Writes & verifies the USB stick on Linux
│   ├── prepare-usb.ps1              # Writes & verifies the USB stick on Windows (PowerShell)
│   ├── flash-disk-direct.sh         # Direct PC-to-SSD flasher on Linux (+ raw --image mode)
│   └── flash-disk-direct.ps1        # Direct PC-to-SSD flasher on Windows (via WSL2 --mount --bare)
├── installer/                       # Runs ON the WDMCH during USB rescue boot
│   ├── install-wdmch.sh             # Main installer (--dry-run, --config, explicit confirmations)
│   ├── backup-vendor-firmware.sh    # Backs up p1..p18 from an existing WDMCH disk
│   └── lib/
│       ├── config-parser.sh         # CRLF-safe strict config parser & validator
│       ├── disk-layout.sh           # GPT p1..p18 + aligned root/swap/data + SSD over-provisioning math
│       └── safety-checks.sh         # Guards against targeting USB stick, undersized disks, corrupt blobs
├── provisioning/                    # Idempotent first-boot provisioning modules
│   ├── firstboot-runner.sh          # One-shot first-boot orchestrator (/var/log/wdmch-firstboot.log)
│   ├── debian/                      # base-tuning, docker, podman, ksmbd, samba, kopia, firewall, extras
│   └── alpine/                      # base-tuning (OpenRC + PMIC), docker, ksmbd, firewall
├── docs/                            # Technical documentation
├── tests/                           # Automated CI tests (config, partition math, sfdisk, guards)
└── .github/workflows/               # ShellCheck, automated tests, and reproducible release builds
```

---

## Two Installation Workflows

Choose whichever method is most convenient — **both use the exact same `wdmch-install.conf` and produce an autonomous SATA-booting SSD**:

### Workflow A — Direct PC-to-SSD Flashing *(Fastest — No USB Stick Needed!)*

Attach your blank/used SATA SSD to a Linux or Windows PC via a USB-to-SATA adapter, flash it directly, slide it into the WDMCH, and power on:

- **Linux**:
  ```bash
  sudo bash builder/flash-disk-direct.sh --device /dev/sdX --config config/wdmch-install.conf --ssh-keys ~/.ssh/id_ed25519.pub --dry-run
  sudo bash builder/flash-disk-direct.sh --device /dev/sdX --config config/wdmch-install.conf --ssh-keys ~/.ssh/id_ed25519.pub
  ```
- **Windows (PowerShell as Administrator + WSL2)**:
  ```powershell
  .\builder\flash-disk-direct.ps1 -ListDisks
  .\builder\flash-disk-direct.ps1 -DiskNumber 2 -ConfigPath .\config\wdmch-install.conf -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub" -DryRun
  .\builder\flash-disk-direct.ps1 -DiskNumber 2 -ConfigPath .\config\wdmch-install.conf -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub"
  ```

See [docs/DIRECT-DISK-FLASHING.md](docs/DIRECT-DISK-FLASHING.md) for full details (including `--image` raw disk image generation).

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
   - `ROOT_SIZE_GB`, `SWAP_SIZE_GB`, `DATA_SIZE_GB`, `OVERPROVISION_PCT` (e.g. `15` or `20`), `SSD_BLKDISCARD`
   - `CONTAINER_RUNTIME` (`docker`, `podman`, or `none`), `FILESHARING` (`none`, `ksmbd`, or `samba`), `INSTALL_KOPIA`, etc.

3. **Prepare the FAT32 USB stick**:
   - Linux: `sudo bash builder/prepare-usb.sh --device /dev/sdX --tree dist/usb-tree`
   - Windows: `.\builder\prepare-usb.ps1 -DriveLetter E -TreePath .\dist\usb-tree`

4. **Install onto the WDMCH**:
   - Insert the blank/used SATA SSD into the WDMCH and plug the FAT32 USB stick into the USB port.
   - Hold the recessed **Reset** button while powering on (or just power on with a blank SSD).
   - Connect to the rescue shell over the network and run:
     ```sh
     install-wdmch.sh --dry-run    # Inspect exact partition layout & over-provisioning first!
     install-wdmch.sh              # Confirm and install to internal SATA SSD
     reboot -f
     ```
   - Remove the USB stick: the WDMCH boots directly from the internal SSD and completes first-boot provisioning automatically.

---

## Documentation

- [docs/BLOB-FREE-BOOT.md](docs/BLOB-FREE-BOOT.md) — How 100% blob-free clean-room SATA booting works (with U-Boot source proof)
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — RTD1295 boot chain, GPT `p1..p18`, `FW_TABLE`, and `verona-tool`
- [docs/DIRECT-DISK-FLASHING.md](docs/DIRECT-DISK-FLASHING.md) — Direct PC-to-SSD flashing on Linux & Windows (no USB stick needed)
- [docs/CONFIG-REFERENCE.md](docs/CONFIG-REFERENCE.md) — Complete reference for `wdmch-install.conf`
- [docs/SSD-OVERPROVISIONING.md](docs/SSD-OVERPROVISIONING.md) — 1 MiB alignment, `blkdiscard` on used SSDs, and OP sizing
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
