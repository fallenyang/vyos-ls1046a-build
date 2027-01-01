# VyOS Frontier for Cambium Networks NSE 3000 (NXP LS1043A)

> [!IMPORTANT]
> **Fork of [mihakralj/vyos-ls1046a-build](https://github.com/mihakralj/vyos-ls1046a-build) — Independent Community Port**
>
> This repository forks **[mihakralj/vyos-ls1046a-build](https://github.com/mihakralj/vyos-ls1046a-build)** (VyOS Frontier ARM64) to add full hardware bring-up, SFP combo-PHY fixes, and pure Dual A/B VyOS support for the **Cambium Networks NSE 3000** (NXP QorIQ LS1043AE Rev1.1).
>
> * This project is **not** affiliated with, endorsed by, or supported by Cambium Networks, Mono (`we-are-mono`), NXP, or VyOS (`vyos.dev`).
> * Please report issues specific to the Cambium NSE 3000 port in [this fork's issue tracker](https://github.com/fallenyang/vyos-ls1046a-build/issues).
> * For the original Mono LS1046A build and FDO hardware offload R&D, see upstream **[mihakralj/vyos-ls1046a-build](https://github.com/mihakralj/vyos-ls1046a-build)**.

> [!CAUTION]
> **Critical Brick Warning — eMMC-Only Storage (No QSPI NOR, No NAND)**
>
> The Cambium NSE 3000 has **no QSPI NOR flash** and **no NAND flash** — the single `7.28 GiB` eMMC (`DG4008`) is the sole boot medium. **Never `dd` a hybrid VyOS ISO directly to `/dev/mmcblk0` starting at byte 0.** Keep raw bytes `0..64 MiB` strictly untouched (MBR, BL2/PBL, FIP/U-Boot 2018.09.3 at `0x100000`, U-Boot env at `0x500000`, stock FMan microcode `106.4.18` at `0x900000`, QE firmware at `0x940000`, and Cambium factory TLV at `0x3f00000` / 63 MiB).
>
> **Proprietary Firmware Notice:** This repository does **not** contain or distribute proprietary NXP FMan `210.10.1` microcode binaries or vendor firmware images. To enable FDO hardware offload on LS1043A, supply your own authorized `fsl_fman_ucode_210_10_1.bin` via a Debian usrmerge-safe early initramfs CPIO prepend — the raw eMMC firmware region stays untouched.

---

## Verified Hardware & Acceleration Status

All subsystems below are verified live on a **Cambium Networks NSE 3000** running **VyOS Frontier `2026.12.19-0114-rolling`** with kernel **`6.18.68-1-vyos-rtl`** (aarch64). See [`docs/CAMBIUM-NSE3000.md`](docs/CAMBIUM-NSE3000.md) for full measurements, MDIO dumps, FDO test results, and U-Boot reverse-engineering notes.

| Subsystem | Status | Verified Details |
| :--- | :--- | :--- |
| **SoC / CPU** | Verified | NXP **LS1043AE Rev1.1** (`SVR 0x87920011`), 4× Cortex-A53 @ 1.2 GHz (`qoriq_cpufreq` `conservative`, `500/600/1000/1200 MHz`), 5/5 on-die thermal zones `54–56 °C` idle |
| **Memory & Storage** | Verified | **4 GB DDR4** (`3.7 GiB` usable, 32-bit, ECC off); **8 GB eMMC** (`DG4008`, `7.28 GiB`, 8-bit **HS200 @ 200 MHz, 1.80 V**) |
| **Networking (6× 1G)** | Verified | 6× direct DPAA1 **FMan v3H** mEMACs (4× RJ45 `LAN0`–`LAN3` + 2× dual-mode RJ45/SFP `WAN1`/`WAN2`). **6/6 RJ45** verified at `1000Mb/s Full` (`0.173–0.208 ms` avg RTT, `0%` loss). **Both `WAN1` & `WAN2` SFP cages** cold-boot verified at `1000Mb/s Full`, `Port: FIBRE` (`734–920 Mbps` single-stream TCP, `0` errors/drops). |
| **FDO Hardware Offload** | Verified | **`fdo.ko 2.1.0`** on all 6 ports (`eth0`–`eth5` → FMan `0x08`–`0x0d`) with user-supplied FMan **`210.10.1`** loaded non-destructively via early initramfs CPIO (`FMan PCD caps = 0x17`, `84 KiB` MURAM reserved). **`0.0%` CPU SIRQ/IRQ** under IPv4, NAT44 masquerade, IPv6, and 802.1Q VLAN forwarding (`1.567 GB / 1,097,625 pkts` HW offloaded, `0` errors). |
| **QMan CEETM & Policers** | Verified | Hardware **CEETM HTB** egress shaping (`200mbit` → `188.1 Mbps`, `0` drops, `hw-tc-offload` auto-enabled & preserved) and **FMan HW ingress policer** (`150mbit` → `147.3 Mbps`, `0` SW pkts). |
| **Hardware Crypto** | Verified | **NXP CAAM SEC Era 8** (`1700000.crypto`, 3 job rings + `caam-qi` + PKC + RNG4 `/dev/hwrng` `rng-caam`, **`127` hardware algorithms** in `/proc/crypto`; `caam-check` generalized for LS1043A) + **ARMv8 CE** (`OPENSSL_armcap=0xbd`; **`439–454 MB/s` `AES-256-GCM`**, **`897 MB/s` `AES-128-CBC`**) |
| **Dataplane, Tuning & DMA** | Verified | **DPAA1 FMan/QMan/BMan** (4/4 portals, `0` error IRQs); default **`fq` + `bbr`**, `tuned` **`network-latency`**, `sg`/`gso`/`gro` via udev (`eth0`–`eth5`), FDO hardware flowtable `FT`; **`qDMA`** (8 ch) + **`eDMA`** (32 ch); **VPP** (`/usr/bin/vpp`, `vppctl`). |
| **Front-Panel LEDs** | Verified | Lightweight C daemon [`nse3000-ledd.c`](boards/ls1043a/scripts/nse3000-ledd.c) drives PCA9555 `0x20` (`OUT0` bit `0x40` Cloud LED + `OUT1` bit `0x02` System LED, strict RMW): **healthy + WAN (`eth2`) up** = System Green + Cloud steady ON; **WAN down** = System Amber + Cloud OFF; **system error** = System Amber + Cloud 5 Hz blink (thermals ≥ 80 °C, DPAA1 error IRQs, FDO faults, systemd `NFailedUnits` via raw D-Bus). |
| **Boot Health** | Verified | Pure Dual A/B VyOS cold-boot verified on **both Slot A and Slot B** — **`0` failed systemd units**, **`0` kernel errors** (`dmesg -l err,crit,alert,emerg` empty), `fdo-check` **`0 FAIL`**, `caam-check` **`[OK] CAAM healthy`** |

---

## Port Mapping & SFP Buses

In VyOS, **all 6 ports are equal, independent L3 Ethernet interfaces** — `WAN1`/`WAN2`/`LAN0`–`LAN3` refer only to chassis labels. Both `WAN1` and `WAN2` SFP cages speak `1000BASE-X` via the `RTL8211FS` combo PHY and support **both** optical fiber SFPs and 1000BASE-T RJ45 copper SFPs.

| Linux 6.18 Interface | FMan MAC Node | FMan RX Port ID | Mode | MDIO / PHY ID | SFP I2C Bus | Chassis Label | Verified Link & Throughput |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `eth0` | `ethernet@e0000` | `0x08` | `qsgmii` | `fd000:08` (`0x001cc942`) | — | `LAN0` (RJ45) | `1000Mb/s Full`, `0.208 ms` RTT, `0%` loss |
| `eth1` | `ethernet@e2000` | `0x09` | `qsgmii` | `fd000:09` (`0x001cc942`) | — | `LAN1` (RJ45) | `1000Mb/s Full`, `0.182 ms` RTT, `0%` loss |
| `eth2` | `ethernet@e4000` | `0x0a` | `rgmii-id` (`phy-mode`) | `fc000:06` (`0x001cc916`) | `i2c-3` (`0x50`/`0x56`) | `WAN1` (RJ45 / SFP) | Copper `1000Mb/s Full` (`0.198 ms`) + RJ45 SFP `1000Mb/s Full FIBRE` (`0.312–0.348 ms`, `733.7` RX / `816.7` TX Mbps) |
| `eth3` | `ethernet@e6000` | `0x0b` | `rgmii-id` (`phy-mode`) | `fc000:04` (`0x001cc916`) | `i2c-1` (`0x50`/`0x56`) | `WAN2` (RJ45 / SFP) | Copper `1000Mb/s Full` (`0.199 ms`) + RJ45 SFP `1000Mb/s Full FIBRE` (`0.331 ms`, `858.2` RX / `920.1` TX Mbps) |
| `eth4` | `ethernet@e8000` | `0x0c` | `qsgmii` | `fd000:0a` (`0x001cc942`) | — | `LAN2` (RJ45) | `1000Mb/s Full`, `0.203 ms` RTT, `0%` loss |
| `eth5` | `ethernet@ea000` | `0x0d` | `qsgmii` | `fd000:0b` (`0x001cc942`) | — | `LAN3` (RJ45) | `1000Mb/s Full`, `0.173 ms` RTT, `0%` loss |

---

## Pure Dual A/B eMMC Partition Layout

Stock U-Boot 2018.09.3 remains intact in `0..64 MiB` and selects the active slot via `mmc_active_root` (`1` = Slot A, `2` = Slot B) with automatic `bootlimit=3` rollback. Unified [`boards/ls1043a/boot/boot.cmd`](boards/ls1043a/boot/boot.cmd) passes distinct `persistence-label=` values so `live-boot` overlays never collide between slots.

| Region / Partition | Start Sector (Offset) | Size | Label / Role |
| :--- | :--- | :--- | :--- |
| Raw firmware | `0` (`0x0..0x3ffffff`) | `64 MiB` | **UNTOUCHED** — MBR, BL2/PBL, FIP/U-Boot (`0x100000`), env (`0x500000`), FMan (`0x900000`), QE (`0x940000`), factory TLV (`0x3f00000`) |
| `mmcblk0p1` | `131072` (`64 MiB`) | `2.0 GiB` | **VyOS Slot A** (`vyos-slot-a`) — backup/rollback slot (`bootlimit=3` auto-rolls back here) |
| `mmcblk0p2` | `4325376` (`2112 MiB`) | `2.0 GiB` | **VyOS Slot B** (`persistence`) — primary active slot |
| `mmcblk0p3` | `8519680` (`4160 MiB`) | `3.22 GiB` | **VyOS Data** (`vyos-data`) — auto-mounted at `/mnt/data` on both slots via `mnt-data.mount` |

---

## What Was Added / Fixed in This Fork

| Path | Description |
| :--- | :--- |
| [`docs/CAMBIUM-NSE3000.md`](docs/CAMBIUM-NSE3000.md) | Complete bring-up report, U-Boot 2018.09.3 disassembly notes, MDIO dumps, SFP root causes, acceleration audit, and Dual A/B verification |
| [`boards/ls1043a/README.md`](boards/ls1043a/README.md) | Board layer overview, build commands, and key LS1043A vs. LS1046A differences |
| [`boards/ls1043a/board.env`](boards/ls1043a/board.env) | Board manifest following the Frontier multi-board contract |
| [`boards/ls1043a/dtb/fsl-ls1043a-nse3000.dts`](boards/ls1043a/dtb/fsl-ls1043a-nse3000.dts) | Mainline Linux 6.18 DTS: sets `phy-mode = "rgmii-id"` to override stock U-Boot rewriting `phy-connection-type` to `rgmii-txid`, enables 8-bit HS200 eMMC (`big-endian`, `dma-coherent`), and disables unused `port@86000` (`fman0_oh_0x6`) for 0 kernel errors |
| [`boards/ls1043a/boot/boot.cmd`](boards/ls1043a/boot/boot.cmd) | Unified Dual A/B U-Boot boot script selecting `vyos-slot-a` (slot 1) or `persistence` (slot 2) via `mmc_active_root` and `persistence-label=` |
| [`boards/ls1043a/boot/fw_env.config`](boards/ls1043a/boot/fw_env.config) | `fw_printenv`/`fw_setenv` target for raw eMMC `/dev/mmcblk0 0x500000 0x2000` |
| [`boards/ls1043a/scripts/vyos-boot-confirm-ls1043a`](boards/ls1043a/scripts/vyos-boot-confirm-ls1043a) | Disarms U-Boot `upgrade_available=0` / `bootcount=0` after a healthy boot |
| [`boards/ls1043a/scripts/nse3000-ledd.c`](boards/ls1043a/scripts/nse3000-ledd.c) | Front-panel LED C daemon (`i2c-0` PCA9555 `0x20` strict RMW: `OUT0` bit `0x40` Cloud LED + `OUT1` bit `0x02` System LED): WAN link status, raw D-Bus systemd health check, and 5 Hz error strobe |
| [`boards/ls1043a/systemd/nse3000-ledd.service`](boards/ls1043a/systemd/nse3000-ledd.service) | Systemd service unit for `nse3000-ledd` |
| [`boards/ls1043a/patches/vyos-1x-ls1043a-nse3000-port-order.patch`](boards/ls1043a/patches/vyos-1x-ls1043a-nse3000-port-order.patch) | Extends `ifname_store.py` for NSE 3000 front-panel port order |
| [`boards/ls1043a/patches/vyos-1x-ls1043a-fdo-port-map.patch`](boards/ls1043a/patches/vyos-1x-ls1043a-fdo-port-map.patch) | Maps NSE 3000 `eth0`–`eth5` to FMan RX port IDs `0x08`–`0x0d` for VyOS FDO offload |
| [`boards/ls1043a/patches/vyos-1x-ceetm-hw-tc-offload.patch`](boards/ls1043a/patches/vyos-1x-ceetm-hw-tc-offload.patch) | Enables `hw-tc-offload on` in `trafficshaper.py` (`_update_offload`) and preserves it in `ethernet.py` (`set_ingress_policer`) for CEETM HTB offload |
| [`kernel/common/patches/fixes/187-realtek-rtl8211fs-1000basex-combo.patch`](kernel/common/patches/fixes/187-realtek-rtl8211fs-1000basex-combo.patch) | Fixes `RTL8211FS` (`0x001cc916`) 1000BASE-X SFP combo-PHY detection, media advertisement, and Clause 37 link/aneg handling (staged in [`bin/ci-setup-kernel.sh`](bin/ci-setup-kernel.sh)) |
| [`kernel/common/patches/fixes/186-fman-ucode-initramfs-override.patch`](kernel/common/patches/fixes/186-fman-ucode-initramfs-override.patch) | Loads user-supplied FMan microcode (`fsl_fman_ucode_210_10_1.bin`) via `firmware_request_nowarn()` with DT fallback and exposes `fman_get_loaded_ucode_id()` (staged in [`bin/ci-setup-kernel.sh`](bin/ci-setup-kernel.sh)) |
| [`kernel/fdo/oot-modules/fdo/fdo_hw.c`](kernel/fdo/oot-modules/fdo/fdo_hw.c) | Prefers `fman_get_loaded_ucode_id()` and guards the LS1046A mgmt port `0x0c` exclusion (on NSE 3000, `0x0c` is `eth4`/`LAN2`) |
| [`board/scripts/vyos-offload-fdo`](board/scripts/vyos-offload-fdo) | Accepts `fsl,ls1043a` alongside `fsl,ls1046a` and exits `0` gracefully for `disengage` / `family 0` when `fdo` is absent |
| [`board/scripts/fdo-check`](board/scripts/fdo-check) | Adds `fsl,ls1043a` 6-port map (`eth0`–`eth5` → `0x08`–`0x0d`) and combines `dmesg` + `journalctl` for early-boot PCD capability detection |
| [`board/scripts/pcd-snapshot`](board/scripts/pcd-snapshot) | Adds `fsl,ls1043a` support and `RX_PORT_IDS = [0x08..0x0D]` |
| [`board/scripts/caam-check`](board/scripts/caam-check) | Removes LS1046A-only board guard, guards `SCFG`/`CCI-400` decode (LS1046A-only), and checks `dmesg` + `journalctl` + `ynl get-info` for FMan microcode |
| [`board/scripts/99-dpaa1-offloads.rules`](board/scripts/99-dpaa1-offloads.rules) | Enables `sg`/`gso`/`gro` on `eth[0-5]` (previously `eth[0-4]`, missing `eth5`) |

---

## Quick Build Reference

Compile the NSE 3000 Device Tree and unified Dual A/B `boot.scr` (requires `device-tree-compiler`, `u-boot-tools`, and Linux 6.18 DTS/include headers):

```bash
cpp -nostdinc -I "$LINUX_DTS" -I "$LINUX_INCLUDE" -undef -x assembler-with-cpp \
  boards/ls1043a/dtb/fsl-ls1043a-nse3000.dts \
  | dtc -I dts -O dtb -o fsl-ls1043a-nse3000.dtb

mkimage -C none -A arm64 -T script -n "NSE3000 VyOS persistent" \
  -d boards/ls1043a/boot/boot.cmd boot.scr
```

For full kernel patching, U-Boot `Image`/`uInitrd` formatting (`gunzip` + `mkimage`), safe eMMC deployment, and recovery details, follow [`docs/CAMBIUM-NSE3000.md`](docs/CAMBIUM-NSE3000.md).

---

## Upstream LS1046A Project & Documentation

This repository builds on **[mihakralj/vyos-ls1046a-build](https://github.com/mihakralj/vyos-ls1046a-build)** (community chat: **[VyOS Frontier Discord](https://discord.gg/QvbbwX3a6Y)**). All upstream LS1046A build scripts, architecture specs, and documentation remain in the repo:

- [`INSTALL.md`](INSTALL.md) — Installing VyOS Frontier on the Mono LS1046A board
- [`HARDWARE.md`](HARDWARE.md) — LS1046A physical hardware, boot-chain, and known quirks
- [`CLI-AND-TOOLS.md`](CLI-AND-TOOLS.md) — Added CLI commands, `*-check` scripts, and bundled tools
- [`HW-OFFLOADING.md`](HW-OFFLOADING.md) — DPAA1 / FDO hardware offload overview
- [`benchmarks.md`](benchmarks.md) — LS1046A FDO, CAAM IPsec, and WireGuard fast-path benchmarks
- [`specs/README.md`](specs/README.md) — Complete design specifications index
- [`plans/README.md`](plans/README.md) — Active plans, porting postmortem, and changelog index
- [`SECURITY.md`](SECURITY.md) — Upstream security policy

---

## License & Disclaimer

This repository contains material under multiple licenses. The existing [Apache License 2.0](LICENSE) grant remains in place; individual files and imported material may have different or additional terms. See [`LICENSING.md`](LICENSING.md) for the component map and provenance, and [`LICENSES/`](LICENSES/) for identified SPDX license texts.

**Disclaimer:** This project is provided *"as is"*, without warranty of any kind, to the extent permitted by law. No affiliation with or endorsement by Cambium Networks, Mono, NXP, or VyOS is claimed.
