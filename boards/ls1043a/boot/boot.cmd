setenv slot 2
setenv alt_slot 1
setenv plabel persistence
if test "${mmc_active_root}" = "1"; then
    setenv slot 1
    setenv alt_slot 2
    setenv plabel vyos-slot-a
fi
echo "=== Cambium NSE 3000 VyOS A/B Boot (slot mmc 0:${slot}, label=${plabel}) ==="
setenv load_addr 0xa0000000
setenv kernel_addr_r 0x82000000
setenv fdt_addr_r 0x90000000
setenv ramdisk_addr_r 0xa4000000
setenv vyos_image
if mmc dev 0 && ext4load mmc 0:${slot} ${load_addr} boot/vyos.env && env import -t ${load_addr} ${filesize}; then
    setenv bootargs BOOT_IMAGE=/boot/${vyos_image}/Image console=ttyS0,115200 earlycon=uart8250,mmio,0x21c0500 loglevel=4 systemd.show_status=true net.ifnames=0 boot=live live-media=/dev/mmcblk0p${slot} persistence-label=${plabel} rootdelay=5 noautologin
    setenv bootargs ${bootargs} fsl_dpaa_fman.fsl_fm_max_frm=9600 panic=60 sysctl.net.core.default_qdisc=fq module_blacklist=fdo vyos-union=/boot/${vyos_image}
    if ext4load mmc 0:${slot} ${kernel_addr_r} boot/${vyos_image}/Image && ext4load mmc 0:${slot} ${fdt_addr_r} boot/${vyos_image}/fsl-ls1043a-nse3000.dtb && ext4load mmc 0:${slot} ${ramdisk_addr_r} boot/${vyos_image}/uInitrd; then
        booti ${kernel_addr_r} ${ramdisk_addr_r} ${fdt_addr_r}
    fi
fi
echo "VyOS slot ${slot} load failed -- falling back to slot mmc 0:${alt_slot}"
setenv mmc_active_root ${alt_slot}
ext4load mmc 0:${alt_slot} ${scriptaddr} boot/boot.scr && source ${scriptaddr}
