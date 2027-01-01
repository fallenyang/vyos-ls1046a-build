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
| **FMan / Microcode** | FMan **v3H** @ 500 MHz (`384 KiB` MURAM, `64 KiB` IRAM, `128` BMI tasks, `84` open DMAs); stock eMMC ucode **`106.4.18`** (`0x900000`), non-destructively overridable at boot to user-supplied **`210.10.1`** via early initramfs CPIO | FMan v3H @ 700 MHz, ucode `210.10.1` |
| **QE Firmware** | `0.0.1 for LS1021a r1.0` (eMMC `0x940000`) | — |
| **Storage** | **8 GB eMMC** (`DG4008`, `7.28 GiB`, 8-bit HS200, `big-endian`, `dma-coherent`) | 64 MiB QSPI NOR + 32 GB eMMC |
| **Ethernet** | **6× 1G direct FMan mEMACs** (no switch, no 10G SFP+): 2× dual-mode RJ45/SFP combo (`WAN1`/`WAN2`, `RTL8211F`) + 4× single RJ45 (`LAN0`–`LAN3`, QSGMII `0x001cc942`) | 3× 1G SGMII (GPY115C) + 2× 10G SFP+ |
| **CAAM Crypto** | Era 8, 3 job rings, QI=1, RNG4 SH0/SH1 + PKC + `caam-qi` | CAAM SEC 5.4 |
| **Thermal Zones** | 5× on-die zones (`ddr`, `serdes`, `fman`, `cluster`, `sec`; ~54–55 °C idle) | On-die + EMC2305/INA234 |
| **Console** | `ttyS0` @ `0x21c0500` (`115200 8N1`) | `ttyS0` @ `0x21c0500` (`115200 8N1`) |
| **USB** | 2× USB 3.0 DWC3 xHCI host (`0x2f00000`, `0x3000000`) | 1× USB-C 3.1 DWC3 |
| **Peripherals** | GPIO reset button, 4× `imx-i2c`, PCA9555 Cloud LED (`i2c-0` `0x20` reg `2` bit `0x40`, active-low, driven by `nse3000-ledd`), no `/dev/tpm*` present | EMC2305 fan, LP5812 LED, PCF2131 RTC |

### eMMC Layout (`mmcblk0`, 512-byte sectors)

| Region / Partition | Offset / Start Sector | Size | Role |
| :--- | :--- | :--- | :--- |
| Raw firmware | `0x0..0x3ffffff` (0..64 MiB) | `64 MiB` | MBR, BL2/PBL, FIP (`0x100000`), env (`0x500000`), FMan (`0x900000`), QE (`0x940000`), factory TLV (`0x3f00000` / 63 MiB) |
| `mmcblk0p1` | `131072` (64 MiB) | `2.0 GiB` | **VyOS Slot A** (`vyos-slot-a`, backup/rollback slot; U-Boot `bootlimit=3` auto-rolls back here) |
| `mmcblk0p2` | `4325376` (2112 MiB) | `2.0 GiB` | **VyOS Slot B** (`persistence`, primary active slot) |
| `mmcblk0p3` | `8519680` (4160 MiB) | `3.22 GiB` | **VyOS Data** (`vyos-data`, auto-mounted at `/mnt/data` on both slots via `mnt-data.mount`) |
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
| `eth2` | `ethernet@e4000` | `rgmii-id` (`phy-mode`) | `fc000:06` | `0x001cc916` | `RTL8211F Gigabit Ethernet` | `eth0` (`WAN1`, dual RJ45/SFP) | **VERIFIED** copper (`1000Mb/s Full`, `0.198 ms`) + **RJ45 SFP** (`1000Mb/s Full`, `Port: FIBRE`, `0.312–0.348 ms`, `734–817 Mbps` TCP, `0%` loss) |
| `eth3` | `ethernet@e6000` | `rgmii-id` (`phy-mode`) | `fc000:04` | `0x001cc916` | `RTL8211F Gigabit Ethernet` | `eth1` (`WAN2`, dual RJ45/SFP) | **VERIFIED** copper (`1000Mb/s Full`, `0.199 ms`) + **RJ45 SFP** (`1000Mb/s Full`, `Port: FIBRE`, `0.331 ms`, `858–920 Mbps` TCP, `0%` loss) |
| `eth4` | `ethernet@e8000` | `qsgmii` | `fd000:0a` | `0x001cc942` | `RTL8365MB-VC Gigabit Ethernet` | `eth4` (`LAN2`, single RJ45) | **VERIFIED** (`1000Mb/s Full`, ping `0.203 ms`, 0% loss) |
| `eth5` | `ethernet@ea000` | `qsgmii` | `fd000:0b` | `0x001cc942` | `RTL8365MB-VC Gigabit Ethernet` | `eth5` (`LAN3`, single RJ45) | **VERIFIED** (`1000Mb/s Full`, ping `0.173 ms`, 0% loss) |

*(Note: All 6 ports are equal, independent L3 Ethernet interfaces in VyOS — `WAN1`/`WAN2`/`LAN0`–`LAN3` refer only to chassis labels. Both WAN1/WAN2 SFP cages speak `1000BASE-X` via `RTL8211FS` and support **both** optical fiber SFPs and 1000BASE-T RJ45 copper SFPs.)*

### I2C Bus Map (Verified Live)

| Bus | Devices Found | Role |
| :--- | :--- | :--- |
| `i2c-0` | `0x20`, `0x21` | `PCA9555` GPIO expanders (`0x20` `OUT0`/reg 2 bit `0x40` = Cloud LED active-low; `OUT1`/reg 3 bit `0x02` = System LED Amber active-low (`1` = Green); **`OUT1` bit `0x10` = WAN1 SFP `TX_DISABLE` active-high, bit `0x40` = WAN2 SFP `TX_DISABLE`** — never touch non-LED bits; `0x21` likely secondary SFP/board control) |
| `i2c-1` | `0x50`, `0x56` | **WAN2 SFP cage** (`0x50` EEPROM: `CIENA-XGI XCVR-B00CRJ`; `0x56` copper SFP internal PHY MDIO-over-I2C) |
| `i2c-2` | (empty) | Unused / unpopulated |
| `i2c-3` | `0x50`, `0x56` | **WAN1 SFP cage** (`0x50` EEPROM: `CIENA-XGI XCVR-B00CRJ`; `0x56` copper SFP internal PHY MDIO-over-I2C) |

### WAN1 SFP / `RTL8211FS` Combo-PHY Root Causes & Fixes (Verified Live)

Testing two `CIENA-XGI XCVR-B00CRJ` 1000BASE-T RJ45 SFPs in **WAN1** (`eth2`, `fc000:06`, `RTL8211FS` `0x001cc916`) reproduced two independent issues on unpatched VyOS `6.18.68-1-vyos`:

1. **`RTL8211FS` 1000BASE-X combo-PHY driver bug** — fixed by [`kernel/common/patches/fixes/187-realtek-rtl8211fs-1000basex-combo.patch`](../kernel/common/patches/fixes/187-realtek-rtl8211fs-1000basex-combo.patch) (staged in `bin/ci-setup-kernel.sh`):
   - Live MDIO dump comparing `eth2` (SFP active, Fiber) vs. `eth3` (no SFP, UTP idle):
     ```text
     === eth2 PHY 6 (SFP / Fiber mode) ===
     pg 0000: 00=1140 01=61ad 04=0020 05=40a0 09=0000 0a=0000 0f=8000 1a=5000
     pg 0a43: 12=5000 18=2118 19=4843 1a=5000 1d=0000
     pg 0d08: 11=0111 15=0011 16=0000 18=2118
     pg 0d40: 10=05a2 11=0001 12=4505 16=0000
     pg 0dc0: 00=1140 01=61ad 04=0020 05=40a0 0f=8000 10=1140 11=61ad 12=001c 13=c916

     === eth3 PHY 4 (UTP copper idle, no SFP) ===
     pg 0000: 00=1040 01=7989 04=0d41 05=0000 09=0200 0a=0000 0f=2000 1a=5000
     pg 0a43: 12=5000 18=2118 19=0843 1a=5000 1d=0000
     pg 0d08: 11=0101 15=0011 16=0000 18=2118
     pg 0d40: 10=0522 11=0001 12=4105 16=0000
     pg 0dc0: 00=1040 01=7989 04=0d41 05=0000 0f=2000 10=1140 11=6189 12=001c 13=c916
     ```
   - Standard regs `0x00..0x0f` (mirrored on pages `0x0a40` and `0x0dc0:0x00..0x0f`) follow the currently active media (`MII_ESTATUS = 0x8000` in Fiber vs. `0x2000` in UTP idle), while `page 0x0dc0` regs `0x10..0x13` are always the Fiber registers (`0x12:0x13 = 0x001c:0xc916`).
   - **Bug 1a:** `rtlgen_read_status()` called copper `genphy_read_status()` and read UTP-only `PHYSR` (`page 0xa43, reg 0x12 = 0x5000`), misreporting `10Mbps/Half` and misprogramming the FMan MAC while RGMII ran at 1000M/Full, causing `Err FD status = 0x00040000`.
   - **Bug 1b:** Copper `genphy_config_aneg()` clobbered Fiber `MII_ADVERTISE` (`0x04`) from `0x0020` (`ADVERTISE_1000XFULL`) to `0x0140`, dropping the SFP link on `ethtool`/aneg changes.
   - **Fix:** `187-realtek-rtl8211fs-1000basex-combo.patch` detects active `1000BASE-X` via `MII_ESTATUS`, detects combo `RTL8211FS` via `0xdc0:0x12/0x13` (advertising both `1000baseT/Full` and `1000baseX/Full` regardless of boot media), and routes `config_aneg`/`read_status` to Clause 37 helpers (`genphy_c37_config_aneg`, `genphy_c37_read_status`) in Fiber mode.

2. **Stock U-Boot `fdt_fixup_phy_connection()` clearing `RTL8211F_RX_DELAY`** — fixed in [`boards/ls1043a/dtb/fsl-ls1043a-nse3000.dts`](../boards/ls1043a/dtb/fsl-ls1043a-nse3000.dts):
   - Even though both stock `fsl-ls1043a-rdb-sdk.dtb` and `fsl-ls1043a-nse3000.dts` specify `phy-connection-type = "rgmii-id"`, stock U-Boot 2018.09.3 `drivers/net/fm/init.c:255` (`fdt_fixup_phy_connection()`) overwrites `phy-connection-type` on `ethernet@e4000` and `ethernet@e6000` to `"rgmii-txid"` in RAM at `booti` time.
   - Stock kernel 5.10 used `Generic PHY` and U-Boot's Realtek driver only touches TX delay (`0x11`), so neither cleared RX delay. Linux 6.18's `rtl8211f_config_init()` sees `rgmii-txid` and explicitly clears `RTL8211F_RX_DELAY` (`BIT(3)`) in `page 0xd08, reg 0x15` (`0x0019 -> 0x0011`), dropping 100% of Gigabit RX frames (`bmi_rx_frames = 0` while TX ARPs reached the host).
   - **Fix:** Linux `net/core/of_net.c:34` `of_get_phy_mode()` checks `"phy-mode"` **before** `"phy-connection-type"`. Setting `phy-mode = "rgmii-id";` on `ethernet@e4000` and `ethernet@e6000` ensures Linux 6.18 configures `rgmii-id` automatically on cold boot without touching U-Boot.

3. **Before/After Live Verification on WAN1 (`eth2`, `CIENA-XGI XCVR-B00CRJ` RJ45 SFP):**
   - **Before (unpatched `6.18.68-1-vyos`):** `10Mbps/Half`, `Port: Twisted Pair`, repeated `Err FD status = 0x00040000`, `ethtool -s eth2 autoneg on` dropped link (`0x04 -> 0x0140`).
   - **After (patched `6.18.68-1-vyos-rtl` + `phy-mode = "rgmii-id"` DTB):**
     - Cold-boot `dmesg`: `configuring for phy/rgmii-id link mode`, `Link is Up - 1Gbps/Full - flow control rx/tx`, **`0` `Err FD status`**.
     - `ethtool eth2`: `Supported ports: [ TP MII FIBRE ]`, `1000baseT/Full` + `1000baseX/Full`, `Link partner advertised: 1000baseX/Full`, **`Speed: 1000Mb/s`, `Duplex: Full`, `Auto-negotiation: on`, `Port: FIBRE`, `Link detected: yes`**.
     - `ethtool -r eth2`: Preserved `04=0020`, cleanly relinked at `1Gbps/Full - flow control rx/tx`.
     - Ping (50 pkts warm / 20 pkts cold boot, zero manual MDIO writes): **`0%` packet loss**, `0.312 ms` avg RTT (warm) / `0.348 ms` avg RTT (cold).
     - Single-stream Python TCP (100 MiB): **`733.7 Mbps` RX** (`751.6 Mbps` host TX, `1.143s`), **`816.7 Mbps` TX** (`798.6 Mbps` host RX, `1.027s`).
     - `ip -s link show eth2`: RX `102,958` pkts (`0` err / `0` drop / `0` missed), TX `92,114` pkts (`0` err / `0` drop).
   - **WAN2 (`eth3`, `fc000:04`, `CIENA-XGI XCVR-B00CRJ` RJ45 SFP, cold boot, zero manual tweaks):**
     - `dmesg`: `configuring for phy/rgmii-id link mode`, `Link is Up - 1Gbps/Full - flow control rx/tx`, **`0` `Err FD status`**.
     - `ethtool eth3`: `Supported ports: [ TP MII FIBRE ]`, `1000baseT/Full` + `1000baseX/Full`, `Link partner advertised: 1000baseX/Full`, **`Speed: 1000Mb/s`, `Duplex: Full`, `Auto-negotiation: on`, `Port: FIBRE`, `Link detected: yes`**.
     - Ping (30 pkts): **`0%` packet loss**, **`0.331 ms` avg RTT** (`0.275–0.777 ms`).
     - Single-stream Python TCP (100 MiB): **`858.2 Mbps` RX** (`876.8 Mbps` host TX, `0.977s`), **`920.1 Mbps` TX** (`0.912s`, near wire speed).
     - `ip -s link show eth3`: RX `88,971` pkts (`0` err / `0` drop / `0` missed), TX `86,245` pkts (`0` err / `0` drop).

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
2. **`fdo.ko` / FMan microcode `106.4.18` vs. `210.10.1`:**
   - With stock eMMC microcode `106.4.18`, the kernel reports `FMan PCD caps = 0x00 (ucode <210 or DT probe failed; no PCD offload)`.
   - Live boot logs (`fman_pcd: ready (84 KiB MURAM reserved at offset 0x4ac00)`) proved the NSE 3000 actually carries **FMan v3H** — the same FMan IP core as LS1046A (500 MHz vs. 700 MHz).
   - Fixed by [`kernel/common/patches/fixes/186-fman-ucode-initramfs-override.patch`](../kernel/common/patches/fixes/186-fman-ucode-initramfs-override.patch) (loads user-supplied `fsl_fman_ucode_210_10_1.bin` via `firmware_request_nowarn()` with DT fallback and exposes `fman_get_loaded_ucode_id()`), `kernel/fdo/oot-modules/fdo/fdo_hw.c` (guards LS1046A mgmt port `0x0c` exclusion so NSE 3000 `eth4`/`LAN2` supports full NAT/VLAN offload), [`boards/ls1043a/patches/vyos-1x-ls1043a-fdo-port-map.patch`](../boards/ls1043a/patches/vyos-1x-ls1043a-fdo-port-map.patch), and [`boards/ls1043a/patches/vyos-1x-ceetm-hw-tc-offload.patch`](../boards/ls1043a/patches/vyos-1x-ceetm-hw-tc-offload.patch).
   - **No proprietary NXP firmware binary is stored in this repository.** Pass `module_blacklist=fdo` only when booting without a user-supplied `210.10.1` early initramfs override; [`boards/ls1043a/boot/boot.cmd`](../boards/ls1043a/boot/boot.cmd) now leaves `fdo` enabled.
3. **BUG FOUND & FIXED — `board/scripts/vyos-offload-fdo` blocks all Ethernet commits on non-LS1046A boards:**
   - `vyos-1x-031-offload-fdo-cli.patch` invokes `vyos-offload-fdo --port <p> family 0` on every `interfaces ethernet` commit (even with no offload enabled).
   - Previously, the script ran `die "not an LS1046A board — refusing to operate"` **before** checking `disengage` / `family 0` or `if [ ! -d /sys/module/fdo ]`, causing every Ethernet commit to fail with `rc=1`.
   - **Fix applied:** `board/scripts/vyos-offload-fdo` now accepts `fsl,ls1043a` alongside `fsl,ls1046a` and exits `0` gracefully for `disengage` / `family 0` when `fdo` is absent.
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

## 6. Hardware Acceleration & Log Audit (Verified Live on `6.18.68-1-vyos-rtl`)

| Engine / Feature | Status | Measured Evidence |
| :--- | :--- | :--- |
| **Systemd health** | **PASS** | `0 loaded units listed.` (`systemctl --failed`) |
| **Kernel error log** | **PASS (0 errors)** | `dmesg -l err,crit,alert,emerg` is **empty** on both Slot A and Slot B after disabling unused offline port `port@86000` (`fman0_oh_0x6`) in `fsl-ls1043a-nse3000.dts` |
| **NXP CAAM SEC Era 8** | **PASS** | `1700000.crypto`: 3 job rings + `caam-qi` + PKC + RNG4 SH0/SH1; **`127` hardware algorithms** in `/proc/crypto`; `1710000.jr` IRQ fired (`22`); `/dev/hwrng` active (`rng-caam`) *(note: `AF_ALG` socket API is disabled in VyOS kernel config; kernel IPsec/XFRM uses CAAM directly)* |
| **ARMv8 Crypto Extensions** | **PASS** | `OPENSSL_armcap=0xbd` (`aes pmull sha1 sha2 crc32`); single-core @ 1.0 GHz: **`AES-256-GCM` = `439 MB/s` (`3.5 Gbps`)**, **`AES-128-CBC` = `897 MB/s` (`7.2 Gbps`)** |
| **DPAA1 FMan/QMan/BMan** | **PASS** | 4/4 BMan & QMan portals active; balanced per-CPU QMan IRQs (`11500 / 8919 / 16826 / 9428`); **`0` `bman-err`/`qman-err`/`fman-err` IRQs**; `fman_pcd: ready (84 KiB MURAM)` with ucode `106.4.18` |
| **NIC Offloads** | **PASS** | `rx-checksumming: on [fixed]`, `tx-checksumming: on` (IPv4+IPv6); `scatter-gather` + `GRO` toggle ON via `ethtool -K` (default off at boot); 4-queue `mq` + `fq_codel` on all 6 ports |
| **DMA Engines** | **PASS** | `qDMA` (`8380000.dma-controller`, 8 ch, IRQ 71/72) + `eDMA` (`2c00000.dma-controller`, 32 ch, IRQ 18) |
| **eMMC Storage** | **PASS** | `DG4008` 8-bit **HS200 @ 200 MHz, 1.80 V** |
| **CPUfreq & Thermals** | **PASS** | `qoriq_cpufreq` (`conservative`, `500/600/1000/1200 MHz`); 5/5 zones `54–56 °C` idle |
| **VPP** | **Installed** | `/usr/bin/vpp` and `/usr/bin/vppctl` present |

### Post-Polish Production Verification (Both Slot A & Slot B)

- **Full kernel module set (`6.18.68-1-vyos-rtl`):** Built and installed all **`1,389` stripped `.ko.xz` modules** (`26 MiB` uncompressed, exact `vermagic: 6.18.68-1-vyos-rtl SMP preempt mod_unload modversions aarch64`, `CONFIG_MODULE_SIG_ALL=` since `CONFIG_MODULE_SIG_FORCE` is off) on both slots with `depmod` metadata synced. Verified live `modprobe` for `nft_nat`, `nft_masq`, `nft_reject`, `nft_log`, `nft_limit`, `nft_flow_offload`, `xfrm_user`, `esp4`, `esp6`, `tun`, `ppp_generic`, `pppoe`, `vrf`, `bonding`, `vxlan`, `veth`, `sch_htb`, `sch_cake`, and `ifb`. Added `/etc/modules-load.d/vyos-nse3000.conf` (`vrf`) so `systemd-sysctl` sets `net/vrf/strict_mode=1` with zero warning.
- **Masked LS1046A-only & unused benchmark units:** Disabled and symlinked to `/dev/null` on both slots: `monoledd.service` (previously crash-looping every 35 s), `vyos-led-reconcile.{timer,path,service}`, `vyos-fan-reconcile.service`, `fan-pid.service`, `fastnetmon.service`, `netperf.service`, `vmtouch.service`, `atop.service`, and `atopacct.service`. Switched `tuned` profile to `network-throughput`.
  - Cold boot time dropped from **`1m 36.2s` → `50.7s`** (`16.280s` kernel + `34.442s` userspace).
  - Disk usage dropped from **`713M (39%)` → `645M (35%)`** on `mmcblk0p2` even with all `1,389` modules installed.
  - `journalctl -b -p warning` is completely free of `monoledd`, `Fan reconciliation`, and `net/vrf/strict_mode` warnings; `dmesg -l err,crit,alert,emerg` is empty; `systemctl --failed` = `0 loaded units listed.`
- **Boot confirm, security & longevity:**
  - Installed [`boards/ls1043a/scripts/vyos-boot-confirm-ls1043a`](../boards/ls1043a/scripts/vyos-boot-confirm-ls1043a) (with `--shutdown` guard) to `/usr/local/bin/vyos-boot-confirm` on both slots so U-Boot `bootlimit=3` auto-disarms after healthy boots.
  - Removed upstream's publicly published `vanityssh@vyos` SSH key from `/config/config.boot` while preserving the default `vyos` password, and pointed `system update-check url` at `fallenyang/vyos-ls1046a-build/refs/heads/main/version.json`.
  - Reformatted `/dev/mmcblk0p3` (`/mnt/data`) with `mkfs.ext4 -I 256 -L vyos-data` (`Inode size: 256`, clearing the Year-2038 warning).
  - Added `/etc/systemd/journald.conf.d/99-emmc.conf` (`SystemMaxUse=64M`, `RuntimeMaxUse=32M`, `MaxRetentionSec=2week`) to protect the 8 GB eMMC.
  - Updated `/usr/share/vyos/templates/login/default_motd.j2` and `/etc/motd` on both slots to display `Cambium Networks NSE 3000 — NXP LS1043A`.

### Full Live Feature Validation Suite (T1–T10, Zero Crashes)

All tests ran in-memory (`commit` only, never `save`) over `eth3` (WAN2 `CIENA-XGI XCVR-B00CRJ` RJ45 SFP) against a Linux host at `192.168.200.50/24`, followed by a clean reboot to the pristine saved config:

| Suite | Feature | Result | Verified Evidence |
| :--- | :--- | :--- | :--- |
| **T1** | Hardware core (DPAA1, SFP I2C, HWRNG, PTP, DMA, eMMC, thermals, CPUfreq) | **PASS** | `i2c-1 0x50` EEPROM (`CIENA-XGI XCVR-B00CRJ`, `XGIGTW2007281171`, `200821`); `rng-caam` `256 B` in `0.301 s` (`0.8 kB/s`, `unique=164/256`, `mean=120.86`); `/dev/ptp0` `dt=100.10 ms`; 5/5 thermals `55–57 °C`; `cpufreq` `performance` @ `1.2 GHz`; eMMC `HS200 8-bit @ 200 MHz, 1.80 V`; `0` DPAA1 err IRQs |
| **T2** | DPAA1 wire-speed TCP + 4-CPU QMan spread + `sg`/`gro` offload | **PASS** | Ping `20/20` (`0.340 ms` avg, `0%` loss); 1-stream `100 MiB`: **`899.4` RX / `914.5` TX Mbps**; 4-stream `4×50 MiB`: **`896.5` RX / `909.1` TX Mbps**; QMan IRQs spread across CPUs 0–3 (`47034 / 67257 / 49780 / 48183`); `0` RX/TX errors/drops; `ZERO Err FD status`; `sg+gro on` ping `0.306 ms` (`860.2` RX, `937.4` TX Mbps in T8) |
| **T3** | 802.1Q VLAN tagging (`eth3.100`) | **PASS** | Ping `20/20` (`0.324 ms` avg, `0%` loss), `20 MiB` TCP **`840.9 Mbps` RX** |
| **T4** | NAT (SNAT masquerade + DNAT) + stateful `nftables` FW + conntrack | **PASS** | DNAT `18080→10.250.0.1:18081` echoed cleanly; SNAT masqueraded `10.250.0.1→192.168.200.2`; FW rule `40` dropped & logged `DPT=18082` (`2.00 s` timeout, `2 pkts / 120 B`, `[ipv4-INP-filter-40-D]`); `[ASSURED]` conntrack entries |
| **T5** | Live eBGP (FRRouting) peering & kernel FIB install | **PASS** | Peered with RFC 4271 host speaker (`AS 65002`) → **`Established`** (`State/PfxRcd = 1`, `PfxSnt = 2`); host received `10.250.0.0/24`; Linux FIB installed `10.252.0.0/24 nhid 20 via 192.168.200.50 dev eth3 proto bgp metric 20` |
| **T6** | VRF isolation (`vrf blue`, table `100`) | **PASS** | `10.253.99.0/24` isolated in `vrf blue`, absent from main table, `net.vrf.strict_mode = 1` |
| **T7** | WireGuard + live CAAM Era 8 IPsec/XFRM ESP + ARMv8 CE | **PASS** | `wg0` UP (`UDP 51820`); live `rfc4106(gcm(aes))` ESP pushed `20 MiB` (`0` failed, `151.0 Mbps` loopback enc+dec) firing **all 3 CAAM Job Rings** (`1710000.jr`: `4381→11361`, `1720000.jr`: `0→10728`, `1730000.jr`: `0→496`); ARMv8 CE `AES-256-GCM` = **`452.2 MB/s` (`3.62 Gbps`)** |
| **T8** | QoS traffic shaping (`CAKE` @ `100mbit`) | **PASS** | Shaped `50 MiB` egress to **`95.6 Mbps`** (`4.387 s`, `tc cake` verified); after removal returned to **`937.4 Mbps`** (`0.447 s`) |
| **T9** | VPP `v25.10.0` `AF_XDP ZERO-COPY` (direct daemon, `256×2M` hugepages) | **PASS** | Attached `eth3` in **`zero-copy`** mode (`af_xdp_pool: RX port on XSK bpid 6`, `buffer 2048, offset 256, max frame 1792`); with `eth3` promisc + matched MAC: VPP→host `4/5` (seq 1 ARP), host→VPP **`10/10` (`0%` loss, `0.485 ms` avg RTT)**; zero crash/oops on attach or detach *(note: VyOS `set vpp` CLI requires `isolcpus=` on kernel cmdline via `set system option kernel cpu isolate-cpus ...`)* |
| **T10** | Clean reboot to pristine saved config & final audit | **PASS** | MOTD persisted (`Cambium Networks NSE 3000 — NXP LS1043A`); `0` failed systemd units; `0` `dmesg` errors; `modprobe -a` (19 router modules) `OK` with `0` unknown params; boot time `51.472s`; `mmcblk0p2` `653M/2.0G (35%)`; `eth3` `1000Mb/s Full FIBRE`; `fw_printenv`: `2/0/0/3`; thermals `56–58 °C` |

---

## 7. FDO (`fdo.ko 2.1.0`) Hardware Offload, QMan CEETM, Default Tuning & Cloud LED Daemon

> **Proprietary Firmware Notice:** This repository does **not** include NXP `fsl_fman_ucode_210_10_1.bin` or any vendor firmware dump. All FDO tests below used a user-supplied, authorized `210.10.1` microcode binary (`Microcode version 210.10.1 for LS1043 r1.0`) loaded non-destructively from a Debian usrmerge-safe early initramfs CPIO prepend — raw eMMC `0..64 MiB` was never modified.

### FMan v3H Discovery & Boot Banners
- `fsl-fman 1a00000.fman: FM_CTL microcode 210.10.1 loaded (12851 words, firmware): Microcode version 210.10.1 for LS1043 r1.0`
- `fsl-fman 1a00000.fman: fman_pcd: ready (84 KiB MURAM reserved at offset 0x4ac00)`
- `fsl_dpa dpaa-ethernet.0: FMan PCD caps = 0x17 (CC HM POL PARSER)`
- `fdo.ko 2.1.0` auto-loads via `/etc/modules-load.d/fdo.conf` across all 6 ports (`eth0=0x08`, `eth1=0x09`, `eth2=0x0a`, `eth3=0x0b`, `eth4=0x0c`, `eth5=0x0d`).

### Live FDO / CEETM / Policer Test Suite (T1–T5, Verified on Slot B)

| Test | Workload | Result | Measured Evidence |
| :--- | :--- | :--- | :--- |
| **T1** | Cold-boot autoload & baseline | **PASS** | `fdo.ko 2.1.0` + `210.10.1` loaded, `55–57 °C`, `bman/qman/fman-err = 0 0 0 0`, `0` kernel errors |
| **T2** | Direct `eth1` baseline | **PASS** | Ping `0.296 ms` avg (`0.250–0.413 ms`, `0%` loss); 1s `877.8` RX / `930.3` TX Mbps; 4s `892.6` RX / `858.4` TX Mbps |
| **T3a** | Software forwarding (`eth1.100↔eth1.200`) | **PASS** | Ping `0.505 ms` avg; 1s `821.6 Mbps` (`softirq 3.3%`); 4s `671.4 Mbps` (`softirq 1.0%`) |
| **T3b** | **FDO HW** IPv4 + 802.1Q VLAN | **PASS** | Ping `0.517 ms`; 1s `831.0–837.9 Mbps`; 4s `722.4 Mbps` (+7.6%); **`SIRQ=0.0%`, `IRQ=0.0%`**; `+195.4 MB / +132,092 pkts` in `hw-rx-bytes` |
| **T3c** | **FDO HW** IPv4 NAT44 masquerade + VLAN | **PASS** | 1s `827.1 Mbps`, 4s `739.1 Mbps`, **`SIRQ=0.0%`, `IRQ=0.0%`**, SNAT verified, `+206.3 MB / +146,113 pkts` in HW |
| **T3d** | **FDO HW** IPv6 + 802.1Q VLAN | **PASS** | Ping `0.545 ms` (`0%` loss); 1s `825.6 Mbps`, 4s `705.5 Mbps`, **`SIRQ=0.0%`, `IRQ=0.0%`**, `+259.9 MB / +181,144 pkts` in HW |
| **T3e** | 10 s soak + 30-flow churn + error audit | **PASS** | `884.2 MB @ 705.7 Mbps`, **`SIRQ=0.0%`, `IRQ=0.0%`**, churn `30/30` in `0.048 s`; `ethtool -S` all error/drop/DMA/FSE/bad/QMan counters `0`; cumulative `1.567 GB / 1,097,625 pkts` HW offloaded; `55–56 °C` |
| **T4a** | QMan **CEETM HTB** egress (`200mbit`) | **PASS** | `hw-tc-offload on` auto-enabled & preserved by `vyos-1x-ceetm-hw-tc-offload.patch`; `54.8 MB / 36,258 pkts` offloaded, shaped to **`188.1 Mbps`** (`0` drops, `3.738 ms` avg RTT); restored to `926.1 Mbps` |
| **T4b** | **FMan HW** ingress policer (`150mbit`) | **PASS** | `in_hw`, `Sent hardware 40663 pkt (dropped 4426)`, `Sent software 0 pkt`, capped to **`147.3 Mbps`** (98.2% accuracy) |
| **T5** | ARMv8 CE + reversibility + cleanup | **PASS** | `453.9 MB/s` `AES-256-GCM`, `896.5 MB/s` `AES-128-CBC`; 5-port simultaneous engage/disengage (`0x08 0x0a 0x0b 0x0c 0x0d`); warm S0↔S1 `pcd-snapshot diff` = `[OK]`; `0` errors |

### Default Performance & Low-Latency Configuration (Saved on Slot B)
- **`/etc/udev/rules.d/99-dpaa1-offloads.rules`:** updated from `eth[0-4]` to `eth[0-5]` so `eth5` also gets `sg on gso on gro on`.
- **`/etc/modules-load.d/vyos-nse3000.conf`:** loads `vrf` and `tcp_bbr` at boot.
- **`/config/config.boot`:**
  - `interfaces ethernet eth0..eth5 offload {ipv4, ipv6, sg, gso, gro}` (RPS kept off — FMan RSS already spreads kernel-path traffic across all 4 CPUs).
  - `firewall flowtable FT` covering `eth0..eth5` with `offload hardware`, plus IPv4 and IPv6 `forward filter rule 10` offloading `established`/`related` to `FT`.
  - Sysctls: `net.core.default_qdisc=fq`, `net.ipv4.tcp_congestion_control=bbr`, `net.core.rmem_max=16777216`, `net.core.wmem_max=16777216`, `net.core.netdev_max_backlog=16384`, `net.ipv4.tcp_rmem='4096 131072 16777216'`, `net.ipv4.tcp_wmem='4096 131072 16777216'`, `net.ipv4.tcp_fastopen=3`.
- **`tuned` profile:** applied `tuned-adm profile network-latency` directly (persisted in `/etc/tuned/active_profile`). VyOS `set system option performance network-latency` fails on U-Boot LS1043A because `system_option.py` unconditionally updates `/run/live/persistence/boot/grub/grub.cfg`, which does not exist here.
- **Diagnostics:**
  - `caam-check` generalized to remove the LS1046A-only board gate (skips `SCFG`/`CCI-400` decode on LS1043A) and checks `dmesg` + `journalctl` + `ynl get-info` for FMan microcode so early-boot banners do not trigger false warnings.
  - `fdo-check` updated with `fsl,ls1043a` 6-port map (`0x08`–`0x0d`) and combines `dmesg` + `journalctl` so `FMan PCD caps = 0x17` is detected reliably.

### Front-Panel LED Daemon (`nse3000-ledd`)
- [`boards/ls1043a/scripts/nse3000-ledd.c`](../boards/ls1043a/scripts/nse3000-ledd.c) + [`boards/ls1043a/systemd/nse3000-ledd.service`](../boards/ls1043a/systemd/nse3000-ledd.service) compile to a static `aarch64` C binary controlling **only** two active-low bits on PCA9555 (`i2c-0`, `0x20`) via strict read-modify-write (leaving SFP `TX_DISABLE` bits `OUT1` `0x10` WAN1 and `0x40` WAN2 strictly untouched):
  - `OUT0` (reg `2`), bit `0x40`: Cloud LED (`0` = ON, `1` = OFF; baseline `0xf5` off ↔ `0xb5` on).
  - `OUT1` (reg `3`), bit `0x02`: System LED (`0` = Amber, `1` = Green; baseline `0xaf` green ↔ `0xad` amber).
  - **Startup:** System Green, 3 quick Cloud blinks (100 ms ON/OFF).
  - **Priority 1 — System error (checked every 5 s):** System steady Amber, Cloud 5 Hz blink (100 ms ON/OFF) on thermal zone `>= 80 °C`, any `bman-err`/`qman-err`/`fman-err` IRQ `> 0`, `/sys/module/fdo` missing, `fe_arm` `Faulted ports:` != `(none)`, or systemd `NFailedUnits > 0` (queried directly via raw D-Bus over `/run/dbus/system_bus_socket`, zero subprocesses).
  - **Priority 2 — Healthy + WAN (`eth2`) up:** System steady Green, Cloud steady ON.
  - **Priority 3 — Healthy + WAN (`eth2`) down:** System steady Amber, Cloud OFF.
  - **Clean shutdown:** `SIGTERM`/`SIGINT` restores System Green and Cloud OFF.
- Verified cold-boot persistence: `nse3000-ledd.service` `active`, `FAILED_COUNT=0`, `dmesg -l err,crit,alert,emerg` empty, `ping -c 30 -i 0.02 192.168.200.1` `30/30` (`0%` loss, `0.244/0.327/0.507 ms`, `mdev 0.046 ms`).

---

## 8. Open Items / Next Steps

- [x] **6-port physical cable sweep:** All 6/6 RJ45 ports (`WAN1` `e4000`, `WAN2` `e6000`, `LAN0` `e0000`, `LAN1` `e2000`, `LAN2` `e8000`, `LAN3` `ea000`) physically verified at `1000Mb/s Full`, `0%` packet loss (`0.173–0.208 ms` avg RTT).
- [x] **WAN1 & WAN2 RJ45 SFP fix & verification:** Fixed `RTL8211FS` 1000BASE-X combo-PHY bug (`187-realtek-rtl8211fs-1000basex-combo.patch`) and stock U-Boot `rgmii-txid` rewrite (`phy-mode = "rgmii-id"` in `fsl-ls1043a-nse3000.dts`); cold-boot verified on both `WAN1` (`i2c-3`, `eth2`, `733.7/816.7 Mbps`) and `WAN2` (`i2c-1`, `eth3`, `858.2/920.1 Mbps`) at `1000Mb/s Full`, `Port: FIBRE`, `0` `Err FD status`.
- [x] **Hardware acceleration & log audit:** Verified CAAM Era 8 (`127` algos, `rng-caam`), ARMv8 CE (`439–454 MB/s` GCM / `897 MB/s` CBC), DPAA1 FMan/QMan/BMan, `qDMA`/`eDMA`, eMMC HS200, CPUfreq, thermals, and `0` failed systemd units.
- [x] **Pure-VyOS Dual A/B eMMC conversion:** Converted `mmcblk0p1` → `vyos-slot-a` (`2.0 GiB` backup/rollback), `mmcblk0p2` → `persistence` (`2.0 GiB` active), and `mmcblk0p3` → `vyos-data` (`3.22 GiB` at `/mnt/data`, `3.1G` free) with unified `boards/ls1043a/boot/boot.cmd` using `persistence-label=`; raw `0..64 MiB` bootloader/FMan/factory TLV untouched. Cold-boot verified on **both Slot A and Slot B** (`0` failed systemd units, **`0` kernel errors**, `eth3` SFP `1000Mb/s Full` `Port: FIBRE` on Slot A, `/mnt/data` mounted on both).
- [x] **Disable unused `fman0_oh_0x6` (`port@86000`)** in `fsl-ls1043a-nse3000.dts` — `dmesg -l err,crit,alert,emerg` is now completely empty.
- [x] **FDO `2.1.0` hardware offload + CEETM QoS + policer:** Verified on all 6 ports with user-supplied FMan `210.10.1` via early initramfs CPIO (`0.0%` SIRQ/IRQ, `1.567 GB` HW offloaded, `0` errors); `hw-tc-offload` persistence fixed for CEETM.
- [x] **Default tuning, `caam-check` & Cloud LED daemon:** Saved `fq`+`bbr`+flowtable `FT`+`sg`/`gso`/`gro` (`eth0`–`eth5`)+`tuned` `network-latency`, generalized `caam-check` for LS1043A, fixed early-boot log detection in `caam-check`/`fdo-check`, and deployed `nse3000-ledd`.
- [ ] **Optical SFP check (optional):** Optionally test a `1000BASE-SX/LX` optical SFP module.
- [ ] **Guard `vyos-1x-029-arm64-hw-info.patch`** so non-Mono boards don't display `Hardware vendor: Mono`.
- [ ] **Guard DWC3 patch `4006`** on `of_machine_is_compatible("fsl,ls1046a")` (or confirm quirks benefit LS1043A too).
- [ ] **CI integration:** Wire `BOARD=ls1043a` into `bin/ci-*.sh` to produce native NSE 3000 artifacts (`fsl-ls1043a-nse3000.dtb`, `fw_env.config`, `vyos-boot-confirm-ls1043a`, `nse3000-ledd`).
- [ ] **Optional OpenWrt dual-boot:** `boards/ls1043a/dtb/fsl-ls1043a-nse3000.dts` is mainline Linux 6.18 and directly reusable for OpenWrt `layerscape/armv8_64b`.
