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
| `boot/boot.cmd` | Unified Dual A/B U-Boot script selecting `mmc 0:1` (`vyos-slot-a`) or `mmc 0:2` (`persistence`) via `mmc_active_root` and `persistence-label=` |
| `boot/fw_env.config` | `fw_printenv`/`fw_setenv` config targeting raw eMMC `/dev/mmcblk0 0x500000 0x2000` |
| `scripts/vyos-boot-confirm-ls1043a` | Clears U-Boot A/B `upgrade_available=0` / `bootcount=0` after healthy boot |
| `patches/vyos-1x-ls1043a-nse3000-port-order.patch` | Extends `ifname_store.py` for NSE 3000 front-panel port order |

## Building the DTB and `boot.scr`

```bash
# Requires device-tree-compiler (dtc), u-boot-tools (mkimage), and Linux 6.18 DTS/dt-bindings include path
cpp -nostdinc -I "$LINUX_DTS" -I "$LINUX_INCLUDE" -undef -x assembler-with-cpp \
  boards/ls1043a/dtb/fsl-ls1043a-nse3000.dts \
  | dtc -I dts -O dtb -o fsl-ls1043a-nse3000.dtb

mkimage -C none -A arm64 -T script -n "NSE3000 VyOS persistent" \
  -d boards/ls1043a/boot/boot.cmd boot.scr
```

## Key Differences vs. Mono LS1046A

- **SoC / FMan:** LS1043A FMan v3L @ 500 MHz with microcode `106.4.18` (vs. LS1046A FMan v3H @ 700 MHz with `210.10.1`). Blacklist/omit `fdo.ko` until FMan v3L support is investigated.
- **PHYs & SFP cages:** Realtek `RTL8211F` / `RTL8211FS` (`0x001cc916`, `phy-mode = "rgmii-id"` in the DTB to override stock U-Boot rewriting `phy-connection-type` to `rgmii-txid`) + Realtek `0x001cc942` (QSGMII) — `CONFIG_REALTEK_PHY=y` is already built into VyOS Frontier `6.18.68-1-vyos`. Both WAN1 and WAN2 `1000BASE-X` SFP cages require [`kernel/common/patches/fixes/185-realtek-rtl8211fs-1000basex-combo.patch`](../../kernel/common/patches/fixes/185-realtek-rtl8211fs-1000basex-combo.patch) for proper combo-PHY detection and Clause 37 link/aneg handling.
- **Boot:** U-Boot 2018.09.3 `booti` requires a **gunzipped** ARM64 `Image` and `mkimage`-wrapped `uInitrd`. Do not write `bootcmd` (overwritten in RAM by `board_late_init`); switch between Dual A/B slots via `mmc_active_root` (`1` = Slot A / `vyos-slot-a` or optional stock rescue, `2` = Slot B / `persistence`).
