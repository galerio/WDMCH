# Configuration Reference (`wdmch-install.conf`)

Place your edited `wdmch-install.conf` in the root of the FAT32 USB stick (start from `config/wdmch-install.conf.example`). Windows CRLF (`\r\n`) line endings are stripped automatically, and the file is parsed strictly as `KEY=VALUE` (never shell-executed).

## Distribution & Partitioning

| Key | Allowed Values | Default | Description |
|---|---|---|---|
| `DISTRO` | `debian13`, `alpine324` | `debian13` | Target OS rootfs deployed to `WDMCH_ROOT` |
| `DISK_TYPE` | `auto`, `ssd`, `hdd` | `auto` | Drive technology profile (`auto` probes Linux `rotational` flag: `0=ssd`, `1=hdd`) |
| `ROOT_SIZE_GB` | integer `>= 4` | `20` | Size in GiB of `WDMCH_ROOT` (`ext4`) |
| `SWAP_SIZE_GB` | integer `0..32` | `0` | Optional on-disk swap in GiB (`0` relies on ZRAM) |
| `DATA_SIZE_GB` | `auto` or integer `>= 1` | `auto` | Size in GiB of `WDMCH_DATA`, or `auto` to fill space up to OP reserve |
| `DATA_FS` | `ext4`, `btrfs`, `none` | `ext4` | Filesystem for `WDMCH_DATA` (`ext4` uses `-m 0` for full NAS space; `none` skips data partition) |
| `DATA_MOUNTPOINT` | absolute path | `/mnt/data` | Mount point written to `/etc/fstab` for `LABEL=WDMCH_DATA` |
| `OVERPROVISION_PCT` | `auto` or integer `0..80` | `auto` | Minimum % of total drive capacity left unpartitioned at tail (`auto` = `15%` on SSD, `0%` on HDD) |
| `OVERPROVISION_GB` | integer `>= 0` | `0` | Fixed GiB OP reserve; overrides `OVERPROVISION_PCT` when `> 0` |
| `SSD_BLKDISCARD` | `auto`, `yes`, `no` | `auto` | Run `blkdiscard` on whole drive before partitioning (`auto` = `yes` on SSD, `no` on HDD) |

## Identity, Network & Security

| Key | Allowed Values | Default | Description |
|---|---|---|---|
| `HOSTNAME` | RFC 1123 label | `wdmch` | System hostname |
| `TIMEZONE` | IANA TZ (e.g. `Europe/Rome`) | `UTC` | System timezone |
| `NET_MODE` | `dhcp`, `static` | `dhcp` | Network configuration mode for `eth0` |
| `STATIC_IP` | CIDR (e.g. `192.168.1.210/24`) | *(empty)* | Required when `NET_MODE="static"` |
| `STATIC_GW` | IPv4 gateway | *(empty)* | Required when `NET_MODE="static"` |
| `STATIC_DNS` | space-separated IPs | `1.1.1.1 9.9.9.9` | DNS servers for static mode |
| `SSH_KEYS_FILE` | relative USB path | `authorized_keys` | Public key(s) installed into `/root/.ssh/authorized_keys` |
| `SSH_ALLOW_PASSWORD` | `yes`, `no` | `no` | If `no`, installer refuses to run unless `SSH_KEYS_FILE` is non-empty |
| `INITIAL_ROOT_PASSWORD` | string | *(empty)* | Optional root password set during install (only if `SSH_ALLOW_PASSWORD="yes"`) |
| `ENABLE_FIREWALL` | `yes`, `no` | `yes` | Minimal `nftables` firewall (allows SSH `:22`, automatic SMB `:445` when `FILESHARING` is `ksmbd`/`samba`, loopback, established, container bridges) |

## Hardware Tuning & Software Bundles

> [!NOTE]
> The OS tarball flashed during installation is intentionally minimal (base OS + SSH + networking + disk tools). All optional software bundles below (`CONTAINER_RUNTIME`, `FILESHARING`, `INSTALL_KOPIA`, `INSTALL_SMARTMONTOOLS`, `hdparm`, `nftables`, etc.) are downloaded and installed over the Internet automatically on the WDMCH's **first boot** by `firstboot-runner.sh` (see `/var/log/wdmch-firstboot.log`).

| Key | Allowed Values | Default | Description |
|---|---|---|---|
| `ENABLE_ZRAM` | `yes`, `no` | `yes` | Enable compressed RAM swap |
| `ZRAM_SIZE_MB` | `64..2048` | `512` | ZRAM uncompressed target size in MiB |
| `ZRAM_ALGO` | `lzo-rle`, `zstd`, `lz4` | `lzo-rle` | ZRAM compression algorithm (`lzo-rle` is compiled in stock `v6.18.59`; `zstd`/`lz4` auto-fallback to `lzo-rle` at runtime if unsupported) |
| `CPU_GOVERNOR` | `schedutil`, `ondemand`, `powersave`, `performance` | `schedutil` | CPU frequency scaling governor (600–1400 MHz via G2227 PMIC) |
| `JOURNALD_VOLATILE` | `yes`, `no` | `yes` | Keep `systemd-journald` strictly in RAM (max 16 MiB; cuts SSD writes & HDD wakeups) |
| `ENABLE_FSTRIM_TIMER` | `auto`, `yes`, `no` | `auto` | Weekly periodic `fstrim` (`auto` = enabled on SSD, skipped on mechanical HDD at runtime) |
| `HDD_SPINDOWN_MINUTES` | integer `0..330` | `0` | Optional mechanical HDD standby timeout in minutes via `hdparm -S` (`0` = disabled; ignored on SSD) |
| `ENABLE_WATCHDOG` | `yes`, `no` | `yes` | Hardware watchdog (15 s timeout; native `systemd` on Debian, BusyBox OpenRC on Alpine) |
| `CONTAINER_RUNTIME` | `docker`, `podman`, `none` | `docker` | Container runtime installed on first boot |
| `FILESHARING` | `none`, `ksmbd`, `samba` | `none` | In-kernel SMB3 (`ksmbd`, ~5 MiB RAM) or native `samba` |
| `INSTALL_KOPIA` | `yes`, `no` | `no` | Install Kopia CLI (Debian official HTTPS repo; skipped with warning on Alpine) |
| `INSTALL_SMARTMONTOOLS` | `yes`, `no` | `yes` | Install `smartctl` for SSD/HDD SMART health & temperature monitoring |
| `INSTALL_WIREGUARD` | `yes`, `no` | `no` | Install `wireguard-tools` (kernel module built into 6.18) |
| `INSTALL_NUT_CLIENT` | `yes`, `no` | `no` | Install Network UPS Tools client |
| `UNATTENDED_UPGRADES` | `yes`, `no` | `yes` | Automatic security updates (Debian) |
| `ENABLE_USB_AUTOMOUNT` | `yes`, `no` | `no` | Auto-mount external USB flash drives/disks under `/mnt/usb/<label>` (`vfat`, `exfat`, `ntfs3`, `ext4`, `btrfs`) and install `wdmch-usb-eject` |
