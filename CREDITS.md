# Credits & Acknowledgements

This project exists thanks to years of reverse-engineering, kernel porting, hardware debugging, and tooling published by the **WD My Cloud Home** open-source community. Every major layer we build upon is credited below.

---

## Core Kernel & Boot Tooling

- **[symops / symo](https://github.com/symops)** (also active on 4PDA)
  - **[`symops/monarch-6.18`](https://github.com/symops/monarch-6.18)** — Authoritative Linux 6.18 LTS kernel port for the single-bay WD My Cloud Home (*Realtek RTD1295 "Monarch"*): board DTS, SATA glue & PHY calibration, SCPU clock driver, SPI-NOR flash-backed RTC, PWM front LED, `wdmc-poweroff` (PMIC 0 W rail cut), `BPF_JIT`, `ksmbd`, and hardware-verified releases.
  - **[`symops/verona-tool`](https://github.com/symops/verona-tool)** — Unified, pure-Go read/write/verify tool for the VERONA firmware checksum table (`FW_TABLE`), replacing legacy vendor binaries.
  - **4PDA Debian/Gentoo Monarch packages** — Pioneering reference for single-bay GPT `p1..p18` partition restoration, RAM memory-map unlock (~960 MiB usable), and U-Boot `4.2.2` upgrades.

- **[Fireblossom](https://github.com/Fireblossom)**
  - **[`Fireblossom/wd-mch-kernel`](https://github.com/Fireblossom/wd-mch-kernel)** — Foundational community 4.9 -> 6.18 RTD1295 porting groundwork (SMP spin-table bring-up, `r8169soc` Gigabit Ethernet, USB `dwc3`/PHY, RTD129x IRQ mux, thermal, watchdog, I2C/PMIC groundwork, and detailed `PORTING_GUIDE_4.9_to_6.18.md`).

- **[qzydustin](https://github.com/qzydustin)**
  - Hardware testing and key contributions to `symops/monarch-6.18`: G2227 PMIC DVFS (600–1400 MHz voltage/frequency scaling), power-off research, Ethernet jumbo MTU, MISC GPIO, USB VBUS fix, and `BPF_JIT`/CUBIC kernel config improvements.

---

## Engineering Inspiration & Earlier WDMCH Tooling

- **[dominicusin](https://github.com/dominicusin)**
  - **[`dominicusin/alpine-wdmch-builder`](https://github.com/dominicusin/alpine-wdmch-builder)** — Inspired our reproducible CI/CD discipline, pinned `sources.lock.env` provenance model, strict U-Boot 4,194,304-byte rescue initrd contract verification, fail-closed safety guards, and Alpine Linux exploration on WDMCH.

- **[sgissi](https://github.com/sgissi)**
  - **[`sgissi/wdmch-tools`](https://github.com/sgissi/wdmch-tools)** — Early open-source `fwtablectl` utility that documented the WDMCH firmware table structure for the community.

- **Alex-N (Lötzimmer) & the 4PDA WD My Cloud community (`ip_runner`, `Fox_exe`, and early contributors)**
  - Early reverse-engineering of the RTD1295/WDMCH Android firmware, GPT boot slots, serial recovery, and the original Debian/OMV installations that first freed these NAS boxes from Western Digital's cloud-only firmware.

- **Andreas Färber & Linux Kernel Contributors**
  - Upstream mainline Realtek RTD1295 / RTD129x SoC support in the Linux kernel.

- **Upstream Distributions & Software**
  - [Debian Project](https://www.debian.org/) (Debian 13 "Trixie" ARM64)
  - [Alpine Linux](https://alpinelinux.org/) (Alpine 3.24 ARM64)
