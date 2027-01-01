# Cambium NSE 3000 (`ls1043a`) Board Layer

Candidate board support layer for running **VyOS Frontier** (`vyos-ls1046a-build` ARM64) on the **Cambium Networks NSE 3000** (NXP QorIQ LS1043AE Rev1.1, 4× Cortex-A53 @ 1.2 GHz, 4 GB DDR4, 8 GB eMMC, 6× 1G DPAA1 Ethernet).

> **CAUTION — eMMC-only device (no QSPI NOR, no NAND):**
> Never write a hybrid ISO directly to `/dev/mmcblk0` starting at byte 0. Bytes `0..64 MiB` hold BL2/PBL, FIP/U-Boot 2018.09.3, U-Boot environment (`0x500000`), FMan microcode (`0x900000`), QE firmware (`0x940000`), and the Cambium factory TLV (`0x3f00000` / 63 MiB). Keep the stock partition table intact. For pure Dual A/B VyOS operation, `mmcblk0p1` holds VyOS Slot A (`vyos-slot-a`, backup/rollback — or optional stock Cambium OS rescue during initial bring-up), `mmcblk0p2` holds VyOS Slot B (`persistence`, primary active), and `mmcblk0p3` holds shared data (`vyos-data`, mounted at `/mnt/data`).

See [`docs/CAMBIUM-NSE3000.md`](../../docs/CAMBIUM-NSE3000.md) for the complete hardware bring-up report, U-Boot 2018.09.3 reverse-engineering notes, PHY/MAC mapping, kernel compatibility matrix, and remaining open items.

## Files

| File | Purpose |
| :--- | :--- |
| `board.env` | Board manifest (`specs/frontier-board-layering-plan.md` contract) |
| `dtb/fsl-ls1043a-nse3000.dts` | Mainline Linux 6.18 Device Tree for Cambium NSE 3000 (also usable for OpenWrt) |
| `boot/boot.cmd` | Unified Dual A/B U-Boot script selecting `mmc 0:1` (`vyos-slot-a`) or `mmc 0:2` (`persistence`) via `mmc_active_root` and `persistence-label=` (with `fdo.ko` enabled) |
| `boot/fw_env.config` | `fw_printenv`/`fw_setenv` config targeting raw eMMC `/dev/mmcblk0 0x500000 0x2000` |
| `scripts/vyos-boot-confirm-ls1043a` | Clears U-Boot A/B `upgrade_available=0` / `bootcount=0` after healthy boot |
| `scripts/nse3000-ledd.c` | Front-panel LED C daemon (`i2c-0` PCA9555 `0x20` strict RMW: `OUT0` `0x40` Cloud LED + `OUT1` `0x02` System LED): WAN `eth2` status, raw D-Bus systemd health, 5 Hz error strobe |
| `systemd/nse3000-ledd.service` | Systemd unit for `nse3000-ledd` |
| `patches/vyos-1x-ls1043a-nse3000-port-order.patch` | Extends `ifname_store.py` for NSE 3000 front-panel port order |
| `patches/vyos-1x-ls1043a-fdo-port-map.patch` | Maps NSE 3000 `eth0`–`eth5` to FMan RX port IDs `0x08`–`0x0d` in VyOS FDO integration |
| `patches/vyos-1x-ceetm-hw-tc-offload.patch` | Auto-enables `hw-tc-offload on` in `trafficshaper.py` (`_update_offload`) and preserves it in `ethernet.py` (`set_ingress_policer`) when CEETM HTB offload is active |

## Building the DTB and `boot.scr`

```bash
# Requires device-tree-compiler (dtc), u-boot-tools (mkimage), and Linux 6.18 DTS/dt-bindings include path
cpp -nostdinc -I "$LINUX_DTS" -I "$LINUX_INCLUDE" -undef -x assembler-with-cpp \
  boards/ls1043a/dtb/fsl-ls1043a-nse3000.dts \
  | dtc -I dts -O dtb -o fsl-ls1043a-nse3000.dtb

mkimage -C none -A arm64 -T script -n "NSE3000 VyOS persistent" \
  -d boards/ls1043a/boot/boot.cmd boot.scr
```

## Optional: FMan `210.10.1` Early-CPIO Initramfs Override (For FDO)

> **Proprietary firmware notice:** This repository does **not** ship `fsl_fman_ucode_210_10_1.bin` or any NXP LA_OPT firmware binary. Supply your own authorized copy locally.

With [`kernel/common/patches/fixes/186-fman-ucode-initramfs-override.patch`](../../kernel/common/patches/fixes/186-fman-ucode-initramfs-override.patch) compiled into the kernel, you can override the stock eMMC `106.4.18` microcode **non-destructively** at boot by prepending an uncompressed `newc` CPIO archive before the Zstandard `initrd.img` and wrapping the combined blob into `uInitrd`.

**Important (Debian usrmerge):** Only include `usr`, `usr/lib`, `usr/lib/firmware`, and `usr/lib/firmware/fsl_fman_ucode_210_10_1.bin` — **never** include a top-level `lib/` entry in the early CPIO, or it will overwrite Debian's `/lib -> usr/lib` symlink during early boot.

```bash
STAGE=$(mktemp -d)
mkdir -p "$STAGE/usr/lib/firmware"
cp /path/to/fsl_fman_ucode_210_10_1.bin "$STAGE/usr/lib/firmware/fsl_fman_ucode_210_10_1.bin"
(cd "$STAGE" && printf 'usr\nusr/lib\nusr/lib/firmware\nusr/lib/firmware/fsl_fman_ucode_210_10_1.bin\n' \
  | cpio -o -H newc --reproducible) > ucode-early.cpio
cat ucode-early.cpio initrd.img > initrd-fdo.img
mkimage -A arm64 -O linux -T ramdisk -C none -n "NSE3000 initrd + FMan 210.10.1" \
  -d initrd-fdo.img uInitrd
rm -rf "$STAGE"
```

## Key Differences vs. Mono LS1046A

- **SoC / FMan:** Live boot logs (`fman_pcd: ready (84 KiB MURAM reserved)`) confirm the NSE 3000 carries **FMan v3H @ 500 MHz** (`384 KiB` MURAM, `64 KiB` IRAM, `128` BMI tasks, `84` open DMAs) — the same FMan IP core as LS1046A (700 MHz). Stock eMMC stores microcode `106.4.18`; with user-supplied `210.10.1` injected via early initramfs CPIO, **`fdo.ko 2.1.0`** runs across all 6 ports (`eth0`–`eth5` → `0x08`–`0x0d`).
- **Port `0x0c` exclusion guard:** On LS1046A, FMan port `0x0c` is mgmt `eth0`; on NSE 3000 it is `eth4` (`LAN2`). `fdo_hw.c` guards the `0x0c` NAT/VLAN exclusion with `of_machine_is_compatible("fsl,ls1046a")`.
- **PHYs & SFP cages:** Realtek `RTL8211F` / `RTL8211FS` (`0x001cc916`, `phy-mode = "rgmii-id"` in the DTB to override stock U-Boot rewriting `phy-connection-type` to `rgmii-txid`) + Realtek `0x001cc942` (QSGMII) — `CONFIG_REALTEK_PHY=y` is already built into VyOS Frontier `6.18.68-1-vyos`. Both WAN1 and WAN2 `1000BASE-X` SFP cages require [`kernel/common/patches/fixes/187-realtek-rtl8211fs-1000basex-combo.patch`](../../kernel/common/patches/fixes/187-realtek-rtl8211fs-1000basex-combo.patch) for proper combo-PHY detection and Clause 37 link/aneg handling.
- **Front-panel LED:** Controlled by the static C daemon `nse3000-ledd` (`scripts/nse3000-ledd.c`) via PCA9555 (`i2c-0` `0x20` strict RMW: `OUT0` bit `0x40` Cloud LED + `OUT1` bit `0x02` System LED Amber/Green) rather than the LS1046A LP5812 `monoledd`.
- **Boot:** U-Boot 2018.09.3 `booti` requires a **gunzipped** ARM64 `Image` and `mkimage`-wrapped `uInitrd`. Do not write `bootcmd` (overwritten in RAM by `board_late_init`); switch between Dual A/B slots via `mmc_active_root` (`1` = Slot A / `vyos-slot-a` or optional stock rescue, `2` = Slot B / `persistence`).
