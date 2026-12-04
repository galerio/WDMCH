# Storage Over-Provisioning & Disk Tuning Guide (SSD & Mechanical HDD)

WDMCH supports **both** SATA SSDs (compact, silent micro-servers) and high-capacity **mechanical SATA HDDs** (multi-TB NAS setups, including reusing the stock 3.5" WD drive). Because SSDs and mechanical HDDs have opposite storage characteristics, **Over-Provisioning (OP) and TRIM are managed adaptively by default**.

---

## 1. Adaptive Default Policy (`DISK_TYPE="auto"`, `OVERPROVISION_PCT="auto"`)

Out of the box, `wdmch-install.conf` ships with:

```ini
DISK_TYPE="auto"
OVERPROVISION_PCT="auto"
OVERPROVISION_GB=0
SSD_BLKDISCARD="auto"
ENABLE_FSTRIM_TIMER="auto"
HDD_SPINDOWN_MINUTES=0
```

| Storage Setting | Detected **SSD** (`rotational=0`) | Detected **Mechanical HDD** (`rotational=1`) |
|---|---|---|
| **Unpartitioned Tail (`OVERPROVISION_PCT="auto"`)** | **15%** of total capacity (NAND wear-leveling, GC headroom, bad-block sparing) | **0%** — allocates **100% of usable space** to `WDMCH_DATA` for NAS storage |
| **Pre-Partition `blkdiscard` (`SSD_BLKDISCARD="auto"`)** | **Enabled** (clears stale FTL mappings on used SSDs before writing GPT) | **Skipped** (avoids unnecessary TRIM commands on spinning platters) |
| **Weekly `fstrim` (`ENABLE_FSTRIM_TIMER="auto"`)** | **Enabled** (`fstrim.timer` / weekly cron) | **Skipped** (verified live on WDMCH's native SATA controller at first boot!) |
| **1 MiB Partition Alignment (`p19` at LBA `499,712`)** | **Yes** (aligns to SSD NAND erase blocks) | **Yes** (aligns to 4 KiB physical sectors on Advanced Format `512e` HDDs) |
| **`WDMCH_DATA` (`ext4`) Reserved Blocks** | **`-m 0`** (0% root reserve; `/` keeps 5%) | **`-m 0`** (reclaims ~200 GB on a 4 TB HDD / ~400 GB on an 8 TB HDD!) |
| **ZRAM (`lzo-rle`) + Volatile `journald` + `tmpfs /tmp`** | **Enabled** (drastically cuts flash write amplification) | **Enabled** (keeps RAM snappy and prevents constant HDD head seeks/wakeups) |
| **Optional HDD Standby (`HDD_SPINDOWN_MINUTES`)** | Automatically ignored on SSDs | Disabled (`0`) by default; set `15..30` min for quiet pure-NAS setups |

> [!TIP]
> **Flashing over a USB-to-SATA bridge or building a raw `--image`?**
> On the WDMCH's native internal SATA controller (`install-wdmch.sh`), `/sys/block/sda/queue/rotational` is 100% accurate. However, some cheap USB-to-SATA bridges (in `flash-disk-direct.sh`) misreport `rotational`, and raw `--image` files default to `ssd`. Always inspect the **`Disk type`** line in `--dry-run`, and override explicitly with `DISK_TYPE="hdd"` / `DISK_TYPE="ssd"` (or `--disk-type hdd` / `-DiskType hdd`) whenever needed.

---

## 2. Why SSDs Need Over-Provisioning + `blkdiscard` (and Why HDDs Don't)

### On Used or Budget SATA SSDs
An SSD Flash Translation Layer (FTL) does not understand partition tables — it only knows which Logical Block Addresses (LBAs) have been written or explicitly discarded via SATA `TRIM` / `DSM`.

If you buy a used 240 GB SSD that was previously full and simply create 150 GB of partitions leaving 90 GB unpartitioned, **the SSD controller still treats those 90 GB as valid user data** unless the drive is discarded first!

When `SSD_BLKDISCARD` resolves to `yes`, the installer runs `blkdiscard -f /dev/sdX` before writing GPT, marking every LBA free. Thereafter, the unpartitioned tail at the end of the drive is **never written to by the OS**, permanently acting as extra spare NAND pool for:
- **Bad-block replacement** on aging budget/used SSDs
- **Lower write amplification** and better wear-leveling
- **Higher sustained random write speed** (more garbage-collection headroom)

### On Mechanical HDDs (NAS Use)
Mechanical hard drives have **no NAND FTL and no erase-block write amplification**. Bad-sector reallocation on an HDD uses dedicated factory-reserved spare tracks outside the LBA space — leaving 15% of a 4 TB or 8 TB HDD unpartitioned would waste **600 GB – 1.2 TB** of NAS capacity for zero longevity gain.

- With `OVERPROVISION_PCT="auto"`, an HDD gets **0% OP** automatically (full capacity allocated to `WDMCH_DATA`).
- If you copy an old config with an explicit `OVERPROVISION_PCT=15` (or `OVERPROVISION_GB > 0`) onto an HDD, the installer **honors your explicit number** (e.g. if you intentionally want short-stroking or unallocated room for future partitions) **and prints a prominent `WARN`** showing exactly how many GiB are left unpartitioned.

---

## 3. Sizing Examples (SSDs & High-Capacity NAS HDDs)

| Drive Type & Size | `DISK_TYPE` | `ROOT_SIZE_GB` | `SWAP_SIZE_GB` | `DATA_SIZE_GB` | `OVERPROVISION_PCT` / `_GB` | Resulting `WDMCH_DATA` | Resulting Unallocated Tail |
|---|---|---:|---:|---:|---|---:|---|
| **64 GiB SSD** (~60 GiB) | `auto` (`ssd`) | `16` | `0` (ZRAM) | `auto` | `auto` (15%) | ~35 GiB | ~9 GiB (15.0% SSD OP) |
| **128 GiB SSD** (~119 GiB) | `auto` (`ssd`) | `20` | `0` (ZRAM) | `auto` | `auto` (15%) | ~81 GiB | ~18 GiB (15.0% SSD OP) |
| **250 GB SSD** (~233 GiB) | `auto` (`ssd`) | `25` | `0` (ZRAM) | `100` (fixed) | `auto` (15% floor) | 100 GiB | **~108 GiB (~46.3% SSD OP)** |
| **1 TB SSD** (~931 GiB) | `auto` (`ssd`) | `20` | `0` (ZRAM) | `auto` | `auto` (15%) | ~771 GiB | ~140 GiB (15.0% SSD OP) |
| **2 TB SSD** (~1,863 GiB) | `auto` (`ssd`) | `20` | `0` (ZRAM) | `auto` | `OVERPROVISION_GB=128` | ~1,715 GiB | ~128 GiB (6.9% capped OP) |
| **2 TB NAS HDD** (~1,863 GiB) | `auto` (`hdd`) | `20` | `0` (ZRAM) | `auto` | `auto` (0%) | **~1,843 GiB** | **< 1 MiB (0.0% — full NAS)** |
| **4 TB NAS HDD** (~3,726 GiB) | `auto` (`hdd`) | `20` | `0` (ZRAM) | `auto` | `auto` (0%) | **~3,706 GiB** | **< 1 MiB (0.0% — full NAS)** |
| **8 TB NAS HDD** (~7,452 GiB) | `auto` (`hdd`) | `20` | `0` (ZRAM) | `auto` | `auto` (0%) | **~7,432 GiB** | **< 1 MiB (0.0% — full NAS)** |
| **16 TB NAS HDD** (~14,901 GiB) | `auto` (`hdd`) | `20` | `0` (ZRAM) | `auto` | `auto` (0%) | **~14,881 GiB** | **< 1 MiB (0.0% — full NAS)** |

Notice how combining a fixed `DATA_SIZE_GB` with `OVERPROVISION_PCT` still works as a **minimum safety floor**: if your fixed partitions leave even more unallocated space than requested, the installer preserves that headroom and reports the exact resulting percentage in `--dry-run`.

---

## 4. Practical Notes for Multi-TB Mechanical NAS HDDs

1. **Instant `mkfs.ext4` + Background `ext4lazyinit`**: formatting an 8 TB or 16 TB `WDMCH_DATA` partition finishes in just a few seconds thanks to `ext4` lazy inode-table initialization. After the first boot, the kernel thread `ext4lazyinit` completes table initialization gently in the background for several minutes — brief disk activity right after first boot is completely normal.
2. **Full NAS Space (`-m 0` on `WDMCH_DATA`)**: `WDMCH_ROOT` keeps the standard 5% root block reservation (protecting OS boot/SSH if `/` fills up), while `WDMCH_DATA` is formatted with `mkfs.ext4 -m 0` so non-root NAS shares (`ksmbd`/`samba`) can use 100% of the drive.
3. **HDD Spindown (`HDD_SPINDOWN_MINUTES`)**:
   - **Recommended (`15`–`30` min)** for pure-NAS profiles (`CONTAINER_RUNTIME="none"`, `FILESHARING="ksmbd"`) to reduce heat and noise in the fanless WDMCH shell.
   - **Keep `0` (disabled)** if you run Docker containers that write logs or SQLite metrics every minute (e.g. Pi-hole, Uptime Kuma) on the same single HDD — otherwise frequent spin-down/spin-up cycles accelerate mechanical wear (`Load_Cycle_Count` / `Start_Stop_Count`).
4. **Longer SATA Spin-Up Window in `sataboot-rootfs.bin`**: our SATA boot initrd polls dynamically up to **25 seconds** for slow-spinning 3.5" enterprise/NAS HDDs while breaking immediately (~1–2 seconds) on SSDs.
