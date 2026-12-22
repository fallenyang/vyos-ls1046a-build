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
> The Cambium NSE 3000 has **no QSPI NOR flash** and **no NAND flash** — the single `7.28 GiB` eMMC (`DG4008`) is the sole boot medium. **Never `dd` a hybrid VyOS ISO directly to `/dev/mmcblk0` starting at byte 0.** Keep raw bytes `0..64 MiB` strictly untouched (MBR, BL2/PBL, FIP/U-Boot 2018.09.3 at `0x100000`, U-Boot env at `0x500000`, FMan microcode `106.4.18` at `0x900000`, QE firmware at `0x940000`, and Cambium factory TLV at `0x3f00000` / 63 MiB).

---

## Verified Hardware & Acceleration Status

All subsystems below are verified live on a **Cambium Networks NSE 3000** running **VyOS Frontier `2026.12.19-0114-rolling`** with kernel **`6.18.68-1-vyos-rtl`** (aarch64). See [`docs/CAMBIUM-NSE3000.md`](docs/CAMBIUM-NSE3000.md) for full measurements, MDIO dumps, and U-Boot reverse-engineering notes.

| Subsystem | Status | Verified Details |
| :--- | :--- | :--- |
| **SoC / CPU** | Verified | NXP **LS1043AE Rev1.1** (`SVR 0x87920011`), 4× Cortex-A53 @ 1.2 GHz (`qoriq_cpufreq` `conservative`, `500/600/1000/1200 MHz`), 5/5 on-die thermal zones `54–56 °C` idle |
| **Memory & Storage** | Verified | **4 GB DDR4** (`3.7 GiB` usable, 32-bit, ECC off); **8 GB eMMC** (`DG4008`, `7.28 GiB`, 8-bit **HS200 @ 200 MHz, 1.80 V**) |
| **Networking (6× 1G)** | Verified | 6× direct DPAA1 **FMan v3L** mEMACs (4× RJ45 `LAN0`–`LAN3` + 2× dual-mode RJ45/SFP `WAN1`/`WAN2`). **6/6 RJ45** verified at `1000Mb/s Full` (`0.173–0.208 ms` avg RTT, `0%` loss). **Both `WAN1` & `WAN2` SFP cages** cold-boot verified at `1000Mb/s Full`, `Port: FIBRE` (`734–920 Mbps` single-stream TCP, `0` errors/drops). |
| **Hardware Crypto** | Verified | **NXP CAAM SEC Era 8** (`1700000.crypto`, 3 job rings + `caam-qi` + PKC + RNG4 `/dev/hwrng` `rng-caam`, **`127` hardware algorithms** in `/proc/crypto`) + **ARMv8 CE** (`OPENSSL_armcap=0xbd`; single-core @ 1.0 GHz: **`439 MB/s` `AES-256-GCM`**, **`897 MB/s` `AES-128-CBC`**) |
| **Dataplane & DMA** | Verified | **DPAA1 FMan/QMan/BMan** (4/4 portals, balanced per-CPU QMan IRQs, `0` error IRQs, `fman_pcd: ready (84 KiB MURAM)`, 4-queue `mq` + `fq_codel`, RX/TX checksums on); **`qDMA`** (8 ch) + **`eDMA`** (32 ch); **VPP** (`/usr/bin/vpp`, `vppctl`) installed. *(FMan v3L ucode `106.4.18` does not run LS1046A `fdo.ko`; blacklisted via `module_blacklist=fdo`.)* |
| **Boot Health** | Verified | Pure Dual A/B VyOS cold-boot verified on **both Slot A and Slot B** — **`0` failed systemd units** (`systemctl --failed`), **`0` kernel errors** (`dmesg -l err,crit,alert,emerg` empty) |

---

## Port Mapping & SFP Buses

In VyOS, **all 6 ports are equal, independent L3 Ethernet interfaces** — `WAN1`/`WAN2`/`LAN0`–`LAN3` refer only to chassis labels. Both `WAN1` and `WAN2` SFP cages speak `1000BASE-X` via the `RTL8211FS` combo PHY and support **both** optical fiber SFPs and 1000BASE-T RJ45 copper SFPs.

| Linux 6.18 Interface | FMan MAC Node | Mode | MDIO / PHY ID | SFP I2C Bus | Chassis Label | Verified Link & Throughput |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `eth0` | `ethernet@e0000` | `qsgmii` | `fd000:08` (`0x001cc942`) | — | `LAN0` (RJ45) | `1000Mb/s Full`, `0.208 ms` RTT, `0%` loss |
| `eth1` | `ethernet@e2000` | `qsgmii` | `fd000:09` (`0x001cc942`) | — | `LAN1` (RJ45) | `1000Mb/s Full`, `0.182 ms` RTT, `0%` loss |
| `eth2` | `ethernet@e4000` | `rgmii-id` (`phy-mode`) | `fc000:06` (`0x001cc916`) | `i2c-3` (`0x50`/`0x56`) | `WAN1` (RJ45 / SFP) | Copper `1000Mb/s Full` (`0.198 ms`) + RJ45 SFP `1000Mb/s Full FIBRE` (`0.312–0.348 ms`, `733.7` RX / `816.7` TX Mbps) |
| `eth3` | `ethernet@e6000` | `rgmii-id` (`phy-mode`) | `fc000:04` (`0x001cc916`) | `i2c-1` (`0x50`/`0x56`) | `WAN2` (RJ45 / SFP) | Copper `1000Mb/s Full` (`0.199 ms`) + RJ45 SFP `1000Mb/s Full FIBRE` (`0.331 ms`, `858.2` RX / `920.1` TX Mbps) |
| `eth4` | `ethernet@e8000` | `qsgmii` | `fd000:0a` (`0x001cc942`) | — | `LAN2` (RJ45) | `1000Mb/s Full`, `0.203 ms` RTT, `0%` loss |
| `eth5` | `ethernet@ea000` | `qsgmii` | `fd000:0b` (`0x001cc942`) | — | `LAN3` (RJ45) | `1000Mb/s Full`, `0.173 ms` RTT, `0%` loss |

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
| [`boards/ls1043a/patches/vyos-1x-ls1043a-nse3000-port-order.patch`](boards/ls1043a/patches/vyos-1x-ls1043a-nse3000-port-order.patch) | Extends `ifname_store.py` for NSE 3000 front-panel port order |
| [`kernel/common/patches/fixes/185-realtek-rtl8211fs-1000basex-combo.patch`](kernel/common/patches/fixes/185-realtek-rtl8211fs-1000basex-combo.patch) | Fixes `RTL8211FS` (`0x001cc916`) 1000BASE-X SFP combo-PHY detection, media advertisement, and Clause 37 link/aneg handling (staged in [`bin/ci-setup-kernel.sh`](bin/ci-setup-kernel.sh)) |
| [`board/scripts/vyos-offload-fdo`](board/scripts/vyos-offload-fdo) | Exits `0` gracefully for `disengage` / `family 0` on non-LS1046A boards so Ethernet commits do not fail |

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
