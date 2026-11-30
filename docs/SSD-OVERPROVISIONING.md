# SSD Over-Provisioning & Longevity Guide

Repurposed WD My Cloud Home units paired with inexpensive or used SATA SSDs benefit dramatically from proper SSD Over-Provisioning (OP) and write-amplification control.

## Why Leaving Space Unpartitioned Alone Is Not Enough on Used SSDs

An SSD Flash Translation Layer (FTL) does not understand partition tables — it only knows which Logical Block Addresses (LBAs) have been written or explicitly discarded via SATA `TRIM` / `DSM`.

If you buy a used 240 GB SSD that was previously full and simply create 150 GB of partitions leaving 90 GB unpartitioned, **the SSD controller still treats those 90 GB as valid user data** unless the drive is discarded first!

That is why `wdmch-install.conf` defaults to:

```ini
SSD_BLKDISCARD="yes"
OVERPROVISION_PCT=15
```

Before writing the new GPT table, `install-wdmch.sh` executes `blkdiscard -f /dev/sdX`, marking every LBA on the drive as free. Thereafter, the unpartitioned tail at the end of the drive is **never written to by the OS**, permanently acting as extra spare NAND pool for:
- **Bad-block replacement** on aging budget/used SSDs
- **Lower write amplification** and better wear-leveling
- **Higher sustained random write speed** (more garbage-collection headroom)

## Sizing Examples

| Used SSD Size | `ROOT_SIZE_GB` | `SWAP_SIZE_GB` | `DATA_SIZE_GB` | `OVERPROVISION_PCT` | Resulting Unallocated OP |
|---|---:|---:|---:|---:|---|
| 64 GiB (~60 GiB) | `16` | `0` (ZRAM) | `auto` | `15` | ~9 GiB (15.0%) |
| 128 GiB (~119 GiB) | `20` | `0` (ZRAM) | `auto` | `15` | ~18 GiB (15.0%) |
| 250 GB (~233 GiB) | `25` | `0` (ZRAM) | `100` (fixed) | `15` (floor) | **~108 GiB (~46.3%)** |
| 250 GB (~233 GiB) | `20` | `0` (ZRAM) | `auto` | `20` | ~47 GiB (20.0%) |

Notice how combining a fixed `DATA_SIZE_GB` with `OVERPROVISION_PCT` works as a **minimum safety floor**: if your fixed partitions leave even more unallocated space than `OVERPROVISION_PCT`, the installer keeps that extra headroom unpartitioned and reports the exact resulting percentage in `--dry-run`.

## Additional SSD Protections Enabled by Default

1. **1 MiB (2048-sector) alignment**: `p1..p18` end cleanly at LBA `499,712` (`244 MiB`), so `p19` (`WDMCH_ROOT`) and all subsequent partitions align cleanly to 1 MiB erase-block boundaries.
2. **ZRAM (`zstd`, 512 MiB) instead of disk swap**: eliminates routine swap writes to flash while staying orders of magnitude faster on 1 GiB RAM.
3. **Volatile `journald` in RAM + `tmpfs /tmp` + `noatime,commit=60`**: cuts background metadata/log writes dramatically.
4. **Periodic weekly `fstrim.timer`**: preferred over continuous synchronous `discard` mount options, which can degrade performance on older SATA SSD controllers.
