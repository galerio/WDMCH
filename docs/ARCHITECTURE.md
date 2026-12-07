# Architecture

## Hardware Target

- **Device**: Western Digital My Cloud Home (single-bay, codename **Monarch**)
- **SoC**: Realtek RTD1295 (4x ARM Cortex-A53 `aarch64`, ARMv8 AES/SHA/CRC32 crypto extensions)
- **RAM**: 1 GiB DDR (~960 MiB usable with `symops/monarch-6.18`, vs ~726 MiB on legacy 4.9 BSP kernels)
- **Storage**: 1x internal SATA III (6 Gbps) — supports **both 2.5" SATA SSDs and high-capacity 3.5" mechanical SATA HDDs** (`512n` / `512e` logical sectors, up to 20 TB+ via 64-bit GPT; see [HARDWARE-REQUIREMENTS.md](HARDWARE-REQUIREMENTS.md))
- **Network / IO**: Gigabit Ethernet (`r8169soc`, jumbo MTU up to 9200), USB 3.0 host (`dwc3`), G2227 I2C PMIC (600–1400 MHz DVFS & real 0 W power-off), SPI-NOR flash-backed RTC, PWM front LED, hardware watchdog

## Boot Chain

### 1. Temporary USB Rescue Boot (Installation / Recovery Only)

```text
SPI-NOR BootROM -> BL31 -> Vendor U-Boot (2015.07 / 4.2.2)
  └─ (Reset button held OR blank SATA disk) -> boot_rescue_from_usb
       ├─ /sata.uImage                     (Linux 6.18.59 LTS, patched raw ARM64 Image, gzip'd)
       ├─ /rescue.sata.dtb                 (RTD1295 Monarch Device Tree)
       └─ /rescue.root.sata.cpio.gz_pad.img (EXACTLY 4,194,304 bytes)
            └─ Rescue shell + install-wdmch.sh (reads /mnt/wdmch-install.conf & extracts /mnt/payload/rescue-tools.tar.xz on demand)
```

### 2. Autonomous Internal SATA Boot (Daily Operation, NO USB Stick!)

```text
SPI-NOR BootROM -> BL31 -> Vendor U-Boot
  └─ Reads p1 (FW_TABLE) checksums on internal SATA SSD
       ├─ KERNEL_A / KERNEL_B   (p2 / p8)  <- sata.uImage (Linux 6.18.59 LTS)
       ├─ ROOTFS_A / ROOTFS_B   (p3 / p4)  <- sataboot-rootfs.bin (clean initrd)
       └─ FDT_A    / FDT_B      (p5 / p6)  <- rescue.sata.dtb
            └─ sataboot-rootfs.bin /init:
                 1. insmod phy-rtk-sata.ko (USB storage deferred to root OS to avoid /dev/sda vs /dev/sdb races)
                 2. Poll /sys/bus/scsi/devices/{1,2}:0:0:0 until SATA links (~1-2s on SSD, up to 25s for 3.5" HDD spin-up)
                 3. Resolve LABEL=WDMCH_ROOT (no degraded mdadm, immune to sda/sdb order)
                 4. Enable rear USB 3.0 clock gate & 5 V VBUS GPIO right before switching root
                 5. exec switch_root /newroot /sbin/init  (Debian systemd OR Alpine OpenRC)
                 6. On any failure -> enable USB VBUS + automatic Network Rescue Mode fallback (DHCP / 192.168.1.222)
```

## Internal GPT Layout

Partitions `p1..p18` occupy **LBA 34 through 499,711** (exactly **244 MiB**, ending cleanly on a 1 MiB boundary). User partitions start at **LBA 499,712** (`p19`), aligned to 1 MiB (`2048` sectors):

| Part | Name | Start LBA | Size | Purpose |
|---:|---|---:|---:|---|
| 1 | `FW_TABLE` | 34 | 2,014 sec | VERONA firmware checksum table (updated via `verona-tool`) |
| 2, 8 | `KERNEL_A`, `KERNEL_B` | 2,048 / 210,944 | 32 MiB each | Linux 6.18.59 `sata.uImage` (both active & rescue slots) |
| 3, 4 | `ROOTFS_A`, `ROOTFS_B` | 67,584 / 133,120 | 32 MiB each | `sataboot-rootfs.bin` initramfs |
| 5, 6 | `FDT_A`, `FDT_B` | 198,656 / 200,704 | 1 MiB each | `rescue.sata.dtb` |
| 7, 9..18 | Vendor slots + `CONFIG` | 202,752..499,711 | ~112 MiB | AFW, GOLD placeholders, `CONFIG` (`GUID:63` attribute) |
| 19 | `WDMCH_ROOT` | 499,712 | `ROOT_SIZE_GB` | Target OS root filesystem (`ext4`, `LABEL=WDMCH_ROOT`) |
| 20 *(opt)* | `WDMCH_SWAP` | aligned | `SWAP_SIZE_GB` | Optional disk swap (`0` by default; ZRAM preferred) |
| 20/21 *(opt)* | `WDMCH_DATA` | aligned | `DATA_SIZE_GB` | Optional data volume (`ext4 -m 0`/`btrfs`, `LABEL=WDMCH_DATA`) |
| *(unallocated)* | Over-Provisioning tail | aligned | Adaptive (`auto`) | `15%` TRIMmed spare area on **SSD**; `0%` (full NAS capacity) on **HDD** |

## PMIC Modules & Real Power-Off Note

In `symops/monarch-6.18`, the four PMIC drivers (`pinctrl-single`, `i2c-rtk`, `g2227-i2c`, `g2227-regulator`) are intentionally compiled as **kernel modules** (building them in triggers an idle-loop layout regression on CPU0). Both our Debian (`systemd-modules-load`) and Alpine (`eudev` + `/etc/modules`) rootfs configurations load them automatically during boot so that:
- `cpufreq-dt` activates all 5 WD voltage/frequency OPPs (`600–1400 MHz`), and
- `poweroff` cuts all PMIC power rails cleanly (`0 W`).

## Static `verona-tool` Build (`CGO_ENABLED=0`)

`symops/verona-tool` upstream GitHub Release binaries are dynamically linked against `glibc >= 2.34`, which cannot execute on **Alpine Linux (`musl`)** or BusyBox rescue environments. Therefore, `builder/fetch-upstream.sh` compiles `verona-tool` with `CGO_ENABLED=0` from the pinned commit, and both `fetch-upstream.sh` and `builder/assemble-usb-tree.sh` verify static ELF linkage and block `glibc` fallbacks on Alpine kits unless `--allow-glibc-verona` is explicitly passed for Debian-only local builds.

## Watchdog, ZRAM & `pstore` Crash Resilience

- **Hardware watchdog (`ENABLE_WATCHDOG="yes"`)**: Debian 13 uses `systemd`'s native kernel watchdog integration (`/etc/systemd/system.conf.d/99-wdmch-watchdog.conf`, `RuntimeWatchdogSec=15s`, `RebootWatchdogSec=2min`) with zero extra daemon memory overhead; Alpine Linux configures BusyBox OpenRC `watchdog` (`/etc/conf.d/watchdog` with `WATCHDOG_OPTS="-T 15 -t 5"` and `WATCHDOG_DEV="/dev/watchdog"`).
- **ZRAM swap (`ZRAM_ALGO="lzo-rle"`)**: defaults to `lzo-rle` (compiled in `symops/monarch-6.18 v6.18.59`), while `base-tuning.sh` probes `/sys/block/zram0/comp_algorithm` at first boot and automatically falls back to `lzo-rle` if `zstd`/`lz4` is requested on a kernel without those backends. On Debian 13, a `zramswap.service.d/10-wdmch-builtin-zram.conf` drop-in resets `/sys/block/zram0/reset` instead of calling `modprobe -r zram` (which fails on `CONFIG_ZRAM=y` built-in) and restarts `zramswap.service` immediately during first boot; on Alpine, `zram-init` sets `load_on_start=no`, `unload_on_stop=no`, and `flag0=100` (priority above disk swap).
- **Debian 13 DNS (`systemd-resolved` without port-53 stub)**: Debian 13 installs `systemd-resolved` with `DNSStubListener=no` and `/etc/resolv.conf -> /run/systemd/resolve/resolv.conf` so `systemd-networkd` propagates DHCP and static DNS reliably while keeping port `53` completely free for Pi-hole/AdGuard containers.
- **`ramoops` / `pstore` crash archiving**: because `journald` stays volatile in RAM (`JOURNALD_VOLATILE="yes"`), `systemd-pstore.service` is masked on Debian and `wdmch-pstore-save.sh` checks `/sys/fs/pstore` at boot (writing nothing on cold boots when empty). Confirmed panics (`dmesg-ramoops-*`) are archived to `/var/log/wdmch-pstore/<timestamp>/` (retaining the latest 10), while warm-reboot or hardware-watchdog resets without `dmesg-ramoops-*` rotate into `/var/log/wdmch-pstore/last-console/` so routine reboots never evict older panic dumps.
