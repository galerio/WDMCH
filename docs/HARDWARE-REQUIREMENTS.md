# Hardware Requirements & Compatibility Guide (Disks & USB Stick)

This guide defines the verified hardware specifications for the **internal SATA drive (SSD or mechanical NAS HDD)**, the **USB installer/rescue stick**, and **PC flashing adapters** used with the single-bay **WD My Cloud Home (RTD1295 "Monarch")**.

> [!IMPORTANT]
> **Single-Bay Monarch ONLY**: All specifications and scripts target the single-bay **WD My Cloud Home (RTD1295 / Monarch)**. Do **not** use on WD My Cloud Home Duo (RTD1296 / Pelican).

---

## 1. Internal SATA Disk Specifications (SSD & Mechanical HDD)

The WDMCH can be deployed either as a **compact, silent SSD micro-server** (using inexpensive new or used 2.5" SATA SSDs) **or as a high-capacity mechanical-HDD NAS** (reusing the original 3.5" WD drive or installing a 2 TB – 20 TB+ SATA NAS HDD).

| Specification | Requirement / Recommendation | Notes |
|---|---|---|
| **Interface** | **SATA II / SATA III** (3 Gbps / 6 Gbps) | Standard single-bay 22-pin SATA data + power backplane |
| **Logical Sector Size** | **512 bytes (`512n` or Advanced Format `512e`) — REQUIRED** | **Native `4Kn` (4096-byte logical sectors) is NOT supported** by Monarch's U-Boot `FW_TABLE` sector addressing. Our installer checks and blocks `4Kn` drives automatically. Virtually all consumer/NAS SATA SSDs and HDDs (WD Red/Plus/Blue/White, Seagate IronWolf, Toshiba N300) are `512e` and work out of the box. |
| **Partition Table** | **64-bit GPT** (created automatically) | Supports drives well beyond 2 TiB (**4 TB, 8 TB, 12 TB, 16 TB, 20 TB+**); all user partitions start at LBA `499,712` (**1 MiB / 4 KiB aligned**). |
| **Minimum Capacity** | **8 GiB** hard minimum (**>= 32 GiB** recommended) | `20 GiB` default `WDMCH_ROOT` + OS/Docker room + Over-Provisioning (on SSDs) |
| **Form Factor** | **3.5" SATA HDD** (native) or **2.5" SATA SSD** (with bracket) | 2.5" and 3.5" SATA use the exact same connector pinout. Secure a 2.5" SSD with a 2.5"-to-3.5" caddy or lightweight spacers so it does not stress the SATA connector. |
| **Over-Provisioning** | **Adaptive (`DISK_TYPE="auto"`, `OVERPROVISION_PCT="auto"`)** | Automatically reserves **15%** unallocated tail + `blkdiscard` + weekly `fstrim` on **SSDs**, and **0%** (full NAS capacity + `ext4 -m 0`) on **mechanical HDDs**. |

### Guidelines for SATA SSDs (Micro-Server / Docker / Low-Power Node)
- **New or Used 2.5" SATA SSDs** (32 GB – 4 TB): all work cleanly on the stock `12 V / 1.5 A` power supply (< 0.3 A typical draw) and run cool and completely silent inside the fanless enclosure.
- **Used / Budget / DRAM-less SSDs**: keep the defaults (`DISK_TYPE="auto"`, `OVERPROVISION_PCT="auto"`, `SSD_BLKDISCARD="auto"`, `ENABLE_ZRAM="yes"`, `JOURNALD_VOLATILE="yes"`). Pre-partition `blkdiscard` + 15% unpartitioned tail protects flash endurance dramatically. See [SSD-OVERPROVISIONING.md](SSD-OVERPROVISIONING.md).

### Guidelines for Mechanical 3.5" HDDs (High-Capacity NAS)
- **Prefer CMR over SMR**: choose **CMR** (Conventional Magnetic Recording) NAS drives such as **WD Red Plus / Pro**, **Seagate IronWolf**, or **Toshiba N300**. SMR (Shingled Magnetic Recording) drives work for sequential cold archives, but suffer severe slowdowns under Docker, Kopia deduplication, or `btrfs` random writes.
- **RPM & Thermals (Fanless Enclosure!)**: the single-bay WD My Cloud Home is **passively cooled (no fan)**.
  - **5400 RPM** NAS drives (or helium-filled low-power drives) typically stay around **35–42 °C** and remain quiet.
  - Hot **7200 RPM** desktop/enterprise drives can reach **50–55 °C+** under sustained load in the vertical plastic shell — monitor temperatures with `smartctl -A /dev/sda` (`INSTALL_SMARTMONTOOLS="yes"` is enabled by default).
- **Power Supply (PSU) Spin-Up Current**:
  - Stock WDMCH adapters are typically **12 V / 1.5 A (18 W)** (some kits ship `12 V / 2 A`).
  - Large **7200 RPM enterprise HDDs** can peak at **1.8–2.2 A** during cold spin-up. If you observe power brownouts or boot loops during spin-up, upgrade to a quality **12 V / 2.5 A – 3 A** (5.5 × 2.1 mm, center-positive) power supply.
- **SATA 3.3 V Power Disable (`PWDIS` / Pin 3)**:
  - Some shucked enterprise / WD white-label drives implement SATA 3.3 V `PWDIS` on power Pin 3. If a shucked drive refuses to spin up when connected to a PC dock or backplane supplying 3.3 V on Pin 3, masking Pin 3 with Kapton tape (or using a 4-pin Molex-to-SATA adapter without the 3.3 V wire) resolves it.
- **Optional HDD Spindown**:
  - For pure-NAS setups (`CONTAINER_RUNTIME="none"`, `FILESHARING="ksmbd"`), setting `HDD_SPINDOWN_MINUTES=30` lets the drive spin down during idle hours (effective because logs, `/tmp`, and ZRAM live in RAM). Leave `HDD_SPINDOWN_MINUTES=0` if running containers that write frequently (Pi-hole, Uptime Kuma, databases) to avoid excessive Load/Unload cycle wear.

---

## 2. USB Installer / Rescue Stick Specifications (Workflow B & Recovery)

A USB stick is required **only** for **Workflow B** (installing on the WDMCH itself) and emergency **USB Rescue**. It is **not** needed during normal SATA booting and is **not** needed at all if you use **Workflow A (Direct PC Flashing)**.

| Specification | Requirement / Recommendation | Why It Matters |
|---|---|---|
| **Partition Table** | **MBR (`msdos` / `dos`) with 1 primary partition (`#1`)** | **REQUIRED.** Monarch's 2015 U-Boot expects MBR partition `1` (`/dev/sdX1`). **Do NOT use GPT**, and **do NOT use partitionless "superfloppy"** formatting (FAT32 written straight to `/dev/sdX` without an MBR table). |
| **Filesystem** | **FAT32** (partition type `0x0c` W95 FAT32 LBA) | **REQUIRED.** U-Boot's `fatload` cannot read **exFAT**, **NTFS**, or **ext4**. |
| **Capacity** | **Minimum: 1 GiB** — **Recommended: 2 GiB – 32 GiB** | The full multi-distro USB kit (Debian 13 + Alpine 3.24 + kernel 6.18) is ~250–350 MiB. Keeping capacity `<= 32 GiB` avoids Windows' built-in FAT32 GUI limit and maximizes 2015 U-Boot compatibility. |
| **USB Interface** | **USB 2.0 recommended** (most USB 3.0 sticks also work) | Monarch's 2015 U-Boot USB stack is occasionally picky with cheap USB 3.x controllers or multi-slot microSD readers. If holding Reset never produces rescue LED blinking, switch to a simple name-brand **USB 2.0 stick (4–16 GiB)**. |
| **Port & Hubs** | Plug directly into the rear USB port | Avoid unpowered USB hubs during rescue boot. |
| **Root Layout Contract** | Fixed boot files in **stick root** (NO `boot/` folder) | U-Boot reads `/sata.uImage`, `/rescue.sata.dtb`, and `/rescue.root.sata.cpio.gz_pad.img` (exact **4,194,304 bytes**) directly from partition 1 root. Use `builder/prepare-usb.sh` or `builder/prepare-usb.ps1` to format/verify automatically. |

### Formatting Tips (If Preparing Manually or via CLI)
- **Linux**: `sudo bash builder/prepare-usb.sh --device /dev/sdX --tree dist/usb-tree` automatically writes a clean **MBR + single FAT32 (`0x0c`)** layout, copies files, and verifies `SHA256SUMS` + exact 4 MiB rescue size.
- **macOS**: `sudo bash builder/prepare-usb-macos.sh --device /dev/diskN --tree dist/usb-tree` formats external USB sticks as **MBR + FAT32 (`WDMCH_USB`)** via `diskutil` (blocking the macOS internal/APFS system disk), copies files, and verifies `SHA256SUMS` + exact 4 MiB rescue size.
- **Windows**:
  - Run `.\builder\prepare-usb.ps1 -DiskNumber N -Format` (as Administrator) to automatically clear/initialize **MBR**, create a FAT32 primary partition (automatically capped at **30 GiB** on drives `> 32 GiB` for Windows FAT32 & 2015 U-Boot compatibility), copy files, and verify checksums.
  - Or on an already MBR + FAT32 formatted drive (`<= 32 GiB`), run `.\builder\prepare-usb.ps1 -DriveLetter E -TreePath .\dist\usb-tree`.

---

## 3. USB-to-SATA Adapter Specifications (Workflow A: Direct PC Flashing)

If you use **Workflow A** (`builder/flash-disk-direct.sh` or `builder/flash-disk-direct.ps1`) to flash the drive directly on your PC:

- **For 2.5" SATA SSDs (or 2.5" HDDs)**: any standard bus-powered USB 3.0-to-SATA cable (e.g. ASMedia ASM1153E / JMicron JMS578 / Realtek RTL9210) works directly from a PC USB port.
- **For 3.5" Mechanical HDDs**: you **MUST** use a **USB-to-SATA adapter or dock with an external 12 V power supply** (or connect to a desktop PC's internal SATA port). A bus-powered 5 V USB-to-SATA cable **cannot** spin up a 3.5" HDD!
- **SAT / TRIM / Rotational Passthrough**:
  - Quality **UASP / SAT** bridges (e.g. ASMedia `ASM1153E`/`ASM235CM`) pass through both `rotational` status and SATA `TRIM` (`blkdiscard`).
  - Older/inexpensive bridges sometimes misreport `rotational` (`0` vs `1`) or block `blkdiscard`. Always check the **`Disk type`** line in `--dry-run`; if misreported, pass **`--disk-type ssd`** or **`--disk-type hdd`** (or `-DiskType hdd` on Windows, or set `DISK_TYPE="hdd"` in `wdmch-install.conf`).
