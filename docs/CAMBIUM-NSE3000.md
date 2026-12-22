# Cambium Networks NSE 3000 (NXP LS1043A) Porting Findings

This document records all hardware, bootloader, Device Tree, kernel, and VyOS runtime findings verified on a live **Cambium Networks NSE 3000** running **VyOS Frontier `2026.12.19-0114-rolling` (`6.18.68-1-vyos`, aarch64)**.

Board layer artifacts live under [`boards/ls1043a/`](../boards/ls1043a/).

> **CRITICAL BRICK WARNING — eMMC-Only Storage:**
> The NSE 3000 has **NO QSPI NOR flash** (`spi-nor spi0.0: unrecognized JEDEC id bytes: ff ff ff ff ff ff`) and **NO NAND flash** (`NAND: 0 MiB`). The single `7.28 GiB` eMMC (`DG4008`) is the sole boot medium. **Never `dd` a hybrid VyOS ISO to `/dev/mmcblk0` starting at byte 0** — keep bytes `0..64 MiB` strictly untouched and keep stock Cambium OS on `mmcblk0p1` as a permanent rescue slot.

---

## 1. Hardware Inventory (Verified Live)

| Subsystem | Cambium NSE 3000 | Mono LS1046A (Reference) |
| :--- | :--- | :--- |
| **SoC / CPU** | NXP **LS1043AE Rev1.1** (`SVR 0x87920011`), 4× Cortex-A53 @ 1.2 GHz | NXP LS1046A (`SVR 0x87070010`), 4× Cortex-A72 @ 1.6 GHz |
| **RAM** | **4 GB DDR4** (32-bit, CL=11, ECC off; `3.7 GiB` usable in Linux 6.18) | 8 GB ECC DDR4 |
| **FMan / Microcode** | FMan **v3L** @ 500 MHz, ucode **`106.4.18`** (eMMC `0x900000`) | FMan v3H @ 700 MHz, ucode `210.10.1` |
| **QE Firmware** | `0.0.1 for LS1021a r1.0` (eMMC `0x940000`) | — |
| **Storage** | **8 GB eMMC** (`DG4008`, `7.28 GiB`, 8-bit HS200, `big-endian`, `dma-coherent`) | 64 MiB QSPI NOR + 32 GB eMMC |
| **Ethernet** | **6× 1G direct FMan mEMACs** (no switch, no 10G SFP+): 2× dual-mode RJ45/SFP combo (`WAN1`/`WAN2`, `RTL8211F`) + 4× single RJ45 (`LAN0`–`LAN3`, QSGMII `0x001cc942`) | 3× 1G SGMII (GPY115C) + 2× 10G SFP+ |
| **CAAM Crypto** | Era 8, 3 job rings, QI=1, RNG4 SH0/SH1 + PKC + `caam-qi` | CAAM SEC 5.4 |
| **Thermal Zones** | 5× on-die zones (`ddr`, `serdes`, `fman`, `cluster`, `sec`; ~54–55 °C idle) | On-die + EMC2305/INA234 |
| **Console** | `ttyS0` @ `0x21c0500` (`115200 8N1`) | `ttyS0` @ `0x21c0500` (`115200 8N1`) |
| **USB** | 2× USB 3.0 DWC3 xHCI host (`0x2f00000`, `0x3000000`) | 1× USB-C 3.1 DWC3 |
| **Peripherals** | GPIO reset button, 4× `imx-i2c`, no `/dev/tpm*` present | EMC2305 fan, LP5812 LED, PCF2131 RTC |

### eMMC Layout (`mmcblk0`, 512-byte sectors)

| Region / Partition | Offset / Start Sector | Size | Role |
| :--- | :--- | :--- | :--- |
| Raw firmware | `0x0..0x3ffffff` (0..64 MiB) | `64 MiB` | MBR, BL2/PBL, FIP (`0x100000`), env (`0x500000`), FMan (`0x900000`), QE (`0x940000`), factory TLV (`0x3f00000` / 63 MiB) |
| `mmcblk0p1` | `131072` (64 MiB) | `2.0 GiB` | Stock Cambium OS Root A (`1.0-r35`, kept untouched as permanent rescue) |
| `mmcblk0p2` | `4325376` (2112 MiB) | `2.0 GiB` | **VyOS Frontier persistent root** (labeled `persistence`, stock ext4 kept) |
| `mmcblk0p3` | `8519680` (4160 MiB) | `3.22 GiB` | Stock Cambium `/mnt/flash` (kept untouched) |
| `mmcblk0boot0` / `boot1` | — | `4 MiB` each | All zeros (blank) |

---

## 2. Stock U-Boot 2018.09.3 Reverse-Engineering Findings

Disassembling BL33 from the FIP image (`uboot_r35.bin`, BL31 @ `0x88` size `0xb631`, BL33 @ `0xb6b9` size `0xba430`, confirmed **`CONFIG_SYS_TEXT_BASE = 0x82000000`**):

1. **Real U-Boot env location is `/dev/mmcblk0` @ `0x500000` (`0x2000` bytes):**
   - `env_mmc_load` (`0x82057ee0`) → `mmc_get_env_addr` (`0x82057cc8` / `0x82057da4`) defaults to `0x500000`, matching stock `/etc/init.d/S01Createfwenvfile`.
2. **Why `bootcmd` changes via `fw_setenv` are ignored:**
   - `board_late_init` (`0x82003990`) checks whether `gd->env_addr + gd->reloc_off == default_environment`. Because `env_mmc_load` imports into the hash table without updating `gd->env_addr`, that check is **always true**, so `0x820038f4` unconditionally overwrites `bootcmd` in RAM to `run sd_bootcmd; env exists secureboot && esbc_halt;`.
   - All other variables (`sd_bootcmd`, `mmcboot`, `mmc_active_root`, `upgrade_available`, `bootcount`, `bootlimit`) **are** consumed from `0x500000`.
3. **Why `bootdelay` shows no prompt/countdown (Factory TLV lock):**
   - `0x82010d6c` reads a 1 KiB Cambium factory TLV block at **eMMC LBA `0x1f800` (`0x3f00000` = 63 MiB)**:
     - Magic: `0x05ca`
     - Tag `0x0001` (len 12): MAC address ASCII (e.g., `30CBC7701148`)
     - Tag `0x0002` (len 12): Serial number ASCII (e.g., `GHYK0082S928`)
     - Tag `0x0003` (len 8): Model string (`NSE 3000`)
     - Tag `0x0004` (len 0): **Factory lock flag**
   - `0x82011220` reads tag `1` (explaining why Linux MACs `30:cb:c7:...` override `ethaddr` in `0x500000`).
   - `0x82011170` (called by `autoboot_command` @ `0x8201e674`) checks tag `4`. When tag `4` is present, U-Boot jumps directly to `run_command_list(bootcmd)` (`0x8201e67c`), **completely bypassing `bootdelay` and `"Hit any key to stop autoboot"`**.
4. **Built-in A/B failsafe rollback:**
   - `bootdelay_process` (`0x8201e4c0`) + `bootcount_load`/`bootcount_store` (`0x8203299c`): when `upgrade_available=1` and `bootlimit=3`, each boot increments `bootcount` and calls `saveenv`. Exceeding `bootlimit` prints `Warning: Bootlimit (3) exceeded. Using altbootcmd.`, **flips `mmc_active_root` (`2 → 1`), saves env, and boots stock Cambium OS on `mmcblk0p1`**.
5. **Unsigned `boot/boot.scr`:**
   - Plain legacy `mkimage` script (`27 05 19 56`), no signature verification. Switch OSes cleanly with `fw_setenv mmc_active_root 1` (stock) or `2` (VyOS).
6. **Note on `uboot_r35.bin` dump:**
   - A console-captured 1 MiB dump SHA-256 (`618aa953...`) differed from live eMMC `0x100000` (`79e4ef78...`), likely trailing/repair bytes. Critical metadata backups (`mbr_0.bin`, `uboot_env_5m.bin`, `factory_tlv_63m.bin`) were independently SHA-256 verified byte-for-byte.

---

## 3. Ethernet PHYs & FMan MAC Mapping

| Linux 6.18 Probe Name | FMan MAC Node | Mode | MDIO / PHY Addr | PHY ID | Bound Driver | Stock `S21rename_eth` / Chassis | Live Physical Test |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `eth0` | `ethernet@e0000` | `qsgmii` | `fd000:08` | `0x001cc942` | `RTL8365MB-VC Gigabit Ethernet` | `eth2` (`LAN0`, single RJ45) | **VERIFIED** (`1000Mb/s Full`, ping `0.208 ms`, 0% loss) |
| `eth1` | `ethernet@e2000` | `qsgmii` | `fd000:09` | `0x001cc942` | `RTL8365MB-VC Gigabit Ethernet` | `eth3` (`LAN1`, single RJ45) | **VERIFIED** (`1000Mb/s Full`, ping `0.182 ms`, SSH OK) |
| `eth2` | `ethernet@e4000` | `rgmii-id` | `fc000:06` | `0x001cc916` | `RTL8211F Gigabit Ethernet` | `eth0` (`WAN1`, dual RJ45/SFP) | **VERIFIED** (`1000Mb/s Full`, ping `0.198 ms`, 0% loss) |
| `eth3` | `ethernet@e6000` | `rgmii-id` | `fc000:04` | `0x001cc916` | `RTL8211F Gigabit Ethernet` | `eth1` (`WAN2`, dual RJ45/SFP) | **VERIFIED** (`1000Mb/s Full`, ping `0.199 ms`, 0% loss) |
| `eth4` | `ethernet@e8000` | `qsgmii` | `fd000:0a` | `0x001cc942` | `RTL8365MB-VC Gigabit Ethernet` | `eth4` (`LAN2`, single RJ45) | **VERIFIED** (`1000Mb/s Full`, ping `0.203 ms`, 0% loss) |
| `eth5` | `ethernet@ea000` | `qsgmii` | `fd000:0b` | `0x001cc942` | `RTL8365MB-VC Gigabit Ethernet` | `eth5` (`LAN3`, single RJ45) | **VERIFIED** (`1000Mb/s Full`, ping `0.173 ms`, 0% loss) |

*(Note: All 6 ports are equal, independent L3 Ethernet interfaces in VyOS — `WAN1`/`WAN2`/`LAN0`–`LAN3` refer only to chassis labels. SFP fiber mode on `WAN1`/`WAN2` has not yet been tested with an SFP transceiver.)*

- Internal PCS PHY `0x01ae1000:00` reports `0x0083e400` (`fsl,lynx-pcs`).
- `ethernet@f0000` (10GEC1 on LS1043A-RDB) does not exist on NSE 3000 and is `status = "disabled"` in `fsl-ls1043a-nse3000.dts`.
- **Note on `0x001cc942`:** Matched in Linux 6.18 `drivers/net/phy/realtek/realtek_main.c` as `RTL8365MB-VC Gigabit Ethernet`; works cleanly over QSGMII.

---

## 4. Kernel `6.18.68-1-vyos` Compatibility & Bugs Found

### What Worked Out of the Box (Zero Kernel Rebuild Needed!)
All required drivers are already built-in (`=y`) in the published `vyos-2026.12.19-0114-rolling-arm64.iso` kernel:
- `CONFIG_REALTEK_PHY=y` (`RTL8211F` + `RTL8365MB-VC`)
- `CONFIG_FSL_FMAN=y`, `CONFIG_FSL_DPAA=y`, `CONFIG_FSL_DPAA_ETH=y`, `CONFIG_FSL_XGMAC_MDIO=y`, `pcs-lynx.ko`
- `CONFIG_MMC_SDHCI_OF_ESDHC=y` (override upstream `bus-width = <4>` to `<8>` + `mmc-hs200-1_8v` + `big-endian` + `dma-coherent` in DTB)
- `CONFIG_USB_DWC3=y` (`dwc3`, `dwc3-of-simple`, `xhci-plat-hcd`)
- `CONFIG_ARM64_ERRATUM_845719=y`, `CONFIG_FSL_ERRATUM_A008585=y`, `CONFIG_PSTORE_RAM=y`, `CONFIG_RD_ZSTD=y`
- `caam` Era 8 + `caam-qi` crypto API + PRNG + PKC
- `vpp` / `vppctl` installed in rootfs

### Required Adaptations & Bugs Discovered

1. **U-Boot 2018.09.3 `booti` format:**
   - `live/vmlinuz` in the ISO is **gzip-compressed** (`40,528,384` B uncompressed) — must `gunzip` to raw ARM64 `Image` (verified `ARMd` magic at `0x38`).
   - `live/initrd.img` (Zstandard-compressed) must be wrapped with `mkimage -A arm64 -O linux -T ramdisk -C none` into `uInitrd`.
2. **`fdo.ko` / FMan v3L microcode `106.4.18`:**
   - Kernel reports `fsl_dpa dpaa-ethernet.0: FMan PCD caps = 0x00 (ucode <210 or DT probe failed; no PCD offload)`.
   - Pass `module_blacklist=fdo` in bootargs and clear `/etc/modules-load.d/fdo.conf` so `systemd-modules-load.service` does not fail.
3. **BUG FOUND & FIXED — `board/scripts/vyos-offload-fdo` blocks all Ethernet commits on non-LS1046A boards:**
   - `vyos-1x-031-offload-fdo-cli.patch` invokes `vyos-offload-fdo --port <p> family 0` on every `interfaces ethernet` commit (even with no offload enabled).
   - Previously, the script ran `die "not an LS1046A board — refusing to operate"` **before** checking `disengage` / `family 0` or `if [ ! -d /sys/module/fdo ]`, causing every Ethernet commit to fail with `rc=1`.
   - **Fix applied in this branch** (`board/scripts/vyos-offload-fdo`): exit `0` gracefully for `disengage` / `family 0` on non-LS1046A boards.
4. **DWC3 quirk log message (cosmetic / to guard):**
   - Kernel patch `4006` logs `dwc3 2f00000.usb: LS1046A DWC3 quirks applied (AVOID_BEI|TRUST_TX_LENGTH)` unconditionally on LS1043A too (no adverse effects observed during host controller probe).
5. **Ext4 journal checkpointing:**
   - Keep Cambium's stock ext4 filesystem on `mmcblk0p2` (do not `mkfs.ext4` with newer defaults U-Boot 2018.09 may reject).
   - Run `EXT4_IOC_CHECKPOINT` (`0x4004662b`) on the underlying `/run/live/persistence` ext4 mount (not on overlayfs `/config/config.boot`) after updating `boot.scr` or `vyos.env`.
6. **Note on `show version`:**
   - Displays `Hardware vendor: Mono` (hardcoded in `vyos-1x-029-arm64-hw-info.patch`) alongside `Hardware model: Cambium NSE 3000 (LS1043A)` and `Hardware UUID: 30cbc7701148`.

---

## 5. Live Verification Results (Boot #1–#3)

- **Boot #1 (live smoke test from `mmc 0:2`):** Reached `vyos login:` first try; 4/4 Cortex-A53 cores, `3.7 GiB` RAM, HS200 eMMC, 6/6 DPAA1 Ethernet ports probed, `eth1` ping `0.181 ms` avg (`0%` loss vs. `0.634 ms` stock 5.10).
- **Boot #2 (persistent VyOS layout on `mmc 0:2`):** Booted from `/boot/vyos.env` + `/boot/2026.12.19-0114-rolling/` with `persistence.conf` (`/ union`); **`0` failed systemd units**; `fw_printenv`/`fw_setenv` working natively against `/dev/mmcblk0 0x500000 0x2000`; `572 MiB / 2.0 GiB` used (`1.3 GiB` free); 5/5 thermal zones at 54–55 °C.
- **Boot #3 (post `commit`/`save` persistence test):**
  - Prompt: **`nse3000 login:`**
  - `eth1` (`192.168.200.1/24`) came up automatically on boot — host ping **4/4, `0%` loss, `0.182 ms` avg RTT**
  - SSH banner: **`SSH-2.0-OpenSSH_10.0p2 Debian-7+deb13u4`**
  - **`systemctl --failed --no-pager`:** **`0 loaded units listed.`**
  - Qdisc on `eth1`: 4-queue `mq` + `fq_codel`
  - Trial counter disarmed (`upgrade_available=0`, `bootcount=0`, `mmc_active_root=2`).

---

## 6. Open Items / Next Steps

- [x] **6-port physical cable sweep:** All 6/6 RJ45 ports (`WAN1` `e4000`, `WAN2` `e6000`, `LAN0` `e0000`, `LAN1` `e2000`, `LAN2` `e8000`, `LAN3` `ea000`) physically verified at `1000Mb/s Full`, `0%` packet loss (`0.173–0.208 ms` avg RTT).
- [ ] **SFP fiber test:** Verify `WAN1`/`WAN2` dual-mode combo SFP cages with an SFP module.
- [ ] **Guard `vyos-1x-029-arm64-hw-info.patch`** so non-Mono boards don't display `Hardware vendor: Mono`.
- [ ] **Guard DWC3 patch `4006`** on `of_machine_is_compatible("fsl,ls1046a")` (or confirm quirks benefit LS1043A too).
- [ ] **CI integration:** Wire `BOARD=ls1043a` into `bin/ci-*.sh` to produce native NSE 3000 artifacts (without `fdo.ko`, with `fsl-ls1043a-nse3000.dtb`, `fw_env.config`, `vyos-boot-confirm-ls1043a`).
- [ ] **Optional research:** Evaluate whether LS1043A FMan v3L can load a newer microcode or support subset of FDO / PCD offload, and benchmark CEETM QoS + CAAM IPsec + VPP throughput.
- [ ] **Optional OpenWrt dual-boot:** `boards/ls1043a/dtb/fsl-ls1043a-nse3000.dts` is mainline Linux 6.18 and directly reusable for OpenWrt `layerscape/armv8_64b`.
