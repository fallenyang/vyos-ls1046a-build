#!/usr/bin/env bash
# build-nse3000-release.sh — Native arm64 builder for Cambium NSE 3000 (LS1043A).
#
# Pulls the latest upstream hw-offload rolling ISO, compiles ONLY the kernel,
# 9 signed OOT modules (fdo, jool*, ipt_NETFLOW, nf_*rtsp, ipoe, vlan_mon), and
# fsl-ls1043a-nse3000.dtb on native aarch64 (no tmpfs, no cross-compiler, no
# vyos-1x/vpp/live-build rebuild), refreshes initrd.img, patches squashfs with
# the 3 LS1043A Python patches + Option B shared vyos-data units, and packs the
# deploy bundle + repacked ISO + prepend-fman-ucode.sh helper + SHA256SUMS.
#
# Proprietary firmware is NEVER read, downloaded, or bundled here.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
cd "$REPO_ROOT"

UPSTREAM_TAG="${UPSTREAM_TAG:-}"
OUT_DIR="${OUT_DIR:-${REPO_ROOT}/out/nse3000}"
WORK_DIR="${WORK_DIR:-/tmp/nse3000-build}"
NPROC="$(nproc)"

rm -rf "$WORK_DIR" "$OUT_DIR"
mkdir -p "$WORK_DIR" "$OUT_DIR"

log() { printf '\n=== %s ===\n' "$*"; }

# Verify all imported symbol CRCs of given .ko file(s) match Module.symvers
# (sibling OOT exports provided in the same invocation are allowed).
verify_ko_crcs() {
    local symvers="$1"; shift
    python3 - "$symvers" "$@" <<'PY'
import subprocess, sys

symvers_path = sys.argv[1]
kos = sys.argv[2:]

symvers = {}
with open(symvers_path, "r", encoding="utf-8", errors="replace") as fh:
    for line in fh:
        parts = line.split()
        if len(parts) >= 2:
            symvers[parts[1]] = int(parts[0], 16)

sibling_exports = set()
for ko in kos:
    out = subprocess.run(["nm", "-g", "--defined-only", ko], capture_output=True, text=True, check=True).stdout
    for line in out.splitlines():
        cols = line.split()
        if len(cols) >= 3 and cols[2].startswith("__crc_"):
            sibling_exports.add(cols[2][6:])

mismatches = []
missing = []
for ko in kos:
    res = subprocess.run(["modprobe", "--dump-modversions", ko], capture_output=True, text=True, check=True)
    for line in res.stdout.splitlines():
        cols = line.split()
        if len(cols) < 2:
            continue
        crc = int(cols[0], 16)
        sym = cols[1]
        if sym in symvers:
            if symvers[sym] != crc:
                mismatches.append(f"{ko}: {sym} expected {symvers[sym]:#010x} got {crc:#010x}")
        elif sym not in sibling_exports:
            missing.append(f"{ko}: {sym}")

if mismatches:
    print("CRC MISMATCHES:\n" + "\n".join(mismatches[:40]), file=sys.stderr)
    sys.exit(1)
if missing:
    print("MISSING SYMBOLS (not in Module.symvers or siblings):\n" + "\n".join(missing[:40]), file=sys.stderr)
    sys.exit(1)
print(f"OK: verified {len(kos)} module(s), 0 CRC mismatches, 0 missing symbols")
PY
}

verify_ko_sig() {
    local expected="$1"; shift
    local ko got
    for ko in "$@"; do
        got="$(modinfo -F sig_key "$ko" 2>/dev/null | tr -d ':' | tr '[:lower:]' '[:upper:]' || true)"
        if [ -z "$got" ] || [ "$got" != "$expected" ]; then
            echo "ERROR: $ko sig_key='$got' != expected='$expected'" >&2
            exit 1
        fi
    done
    echo "OK: verified sig_key=$expected on $# module(s)"
}

# 1. Resolve & download latest upstream hw-offload rolling ISO
log "1/9 Downloading upstream hw-offload rolling ISO"
if [ -n "$UPSTREAM_TAG" ]; then
    REL_URL="https://api.github.com/repos/hw-offload/vyos-ls1046a-build/releases/tags/${UPSTREAM_TAG}"
else
    REL_URL="https://api.github.com/repos/hw-offload/vyos-ls1046a-build/releases/latest"
fi
REL_JSON="$(curl -fsSL "$REL_URL")"
ISO_URL="$(printf '%s' "$REL_JSON" | jq -r '[.assets[] | select(.name | test("^vyos-.*-rolling-arm64\\.iso$"))][0].browser_download_url // empty')"
ISO_NAME="$(printf '%s' "$REL_JSON" | jq -r '[.assets[] | select(.name | test("^vyos-.*-rolling-arm64\\.iso$"))][0].name // empty')"
if [ -z "$ISO_URL" ] || [ -z "$ISO_NAME" ]; then
    echo "ERROR: could not locate rolling arm64 ISO asset at $REL_URL" >&2
    exit 1
fi
UPSTREAM_VER="${ISO_NAME#vyos-}"
UPSTREAM_VER="${UPSTREAM_VER%-arm64.iso}"
IMG_NAME="${UPSTREAM_VER}-nse3000"
echo "Upstream ISO: $ISO_NAME ($UPSTREAM_VER)"
curl -fSL -o "$WORK_DIR/upstream.iso" "$ISO_URL"

mkdir -p "$WORK_DIR/extracted"
xorriso -osirrox on -indev "$WORK_DIR/upstream.iso" \
    -extract /live/filesystem.squashfs "$WORK_DIR/extracted/filesystem.squashfs" \
    -extract /live/initrd.img "$WORK_DIR/extracted/initrd.img"

# 2. Unsquashfs & inspect upstream kernel version
log "2/9 Extracting upstream squashfs & reading kernel version"
unsquashfs -d "$WORK_DIR/rootfs" "$WORK_DIR/extracted/filesystem.squashfs" >/dev/null
KVER="$(find "$WORK_DIR/rootfs/lib/modules" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | head -n1)"
[ -n "$KVER" ] || { echo "ERROR: no kernel dir under rootfs/lib/modules" >&2; exit 1; }
KBASE="${KVER%%-*}"
KLOCAL="-${KVER#*-}"
KREV="$(printf '%s' "$KLOCAL" | sed -E 's/^-([0-9]+).*/\1/')"
echo "Detected upstream KVER=$KVER (KBASE=$KBASE, KREV=$KREV, KLOCAL=$KLOCAL)"

# 3. Assemble patched kernel source tree (185/186/187 + F_*.py fixups)
log "3/9 Assembling kernel source v${KBASE}"
KERNEL_VERSION="$KBASE" KERNEL_REVISION="$KREV" \
    bash "$REPO_ROOT/bin/assemble-sources.sh" --pinned --only linux --out "$WORK_DIR/assembled"
KDIR="$WORK_DIR/assembled/linux"
VB_KDIR="$WORK_DIR/assembled/vyos-build/scripts/package-build/linux-kernel"

# 4. Prepare kernel config & signing key
log "4/9 Configuring kernel & signing key"
# Revert the early post-bindeb-pkg shim assemble-sources.sh applies to dpaa_eth.c
# so fman_pcd_ic_* stays extern (defined in fman_pcd.c).
sed -i 's/^void \*fman_pcd_ic_vaddr;$/extern void *fman_pcd_ic_vaddr;/' \
    "$KDIR/drivers/net/ethernet/freescale/dpaa/dpaa_eth.c"
sed -i 's/^void \*fman_pcd_ic_buf_base;$/extern void *fman_pcd_ic_buf_base;/' \
    "$KDIR/drivers/net/ethernet/freescale/dpaa/dpaa_eth.c"

"$KDIR/scripts/config" --file "$KDIR/.config" --disable CONFIG_LOCALVERSION_AUTO

mkdir -p "$KDIR/certs"
if [ ! -s "$KDIR/certs/signing_key.pem" ] || [ ! -s "$KDIR/certs/signing_key.x509" ]; then
    openssl req -new -x509 -utf8 -sha512 -days 36500 -batch -nodes \
        -newkey rsa:4096 \
        -subj '/CN=NSE3000 ephemeral build signing key/' \
        -addext 'basicConstraints=critical,CA:FALSE' \
        -addext 'keyUsage=digitalSignature' \
        -addext 'extendedKeyUsage=codeSigning' \
        -keyout "$KDIR/certs/signing_key.pem.key" \
        -out "$KDIR/certs/signing_key.x509"
    # Linux CONFIG_MODULE_SIG_KEY expects a combined key+cert PEM when pointing at a file.
    cat "$KDIR/certs/signing_key.pem.key" "$KDIR/certs/signing_key.x509" > "$KDIR/certs/signing_key.pem"
    rm -f "$KDIR/certs/signing_key.pem.key"
fi
"$KDIR/scripts/config" --file "$KDIR/.config" --set-str CONFIG_MODULE_SIG_KEY "certs/signing_key.pem"
make -C "$KDIR" ARCH=arm64 olddefconfig

CERT_SERIAL="$(openssl x509 -in "$KDIR/certs/signing_key.x509" -noout -serial | cut -d= -f2 | tr '[:lower:]' '[:upper:]')"
echo "Kernel module signing cert serial: $CERT_SERIAL"

sign_and_strip() {
    local ko="$1"
    strip --strip-debug "$ko"
    "$KDIR/scripts/sign-file" sha512 \
        "$KDIR/certs/signing_key.pem" \
        "$KDIR/certs/signing_key.x509" \
        "$ko"
}

# 5. Compile kernel Image & in-tree modules natively
log "5/9 Compiling Linux ${KVER} natively (-j${NPROC})"
make -C "$KDIR" -j"$NPROC" ARCH=arm64 LOCALVERSION="$KLOCAL" Image modules
BUILT_KVER="$(make -s -C "$KDIR" ARCH=arm64 LOCALVERSION="$KLOCAL" kernelrelease)"
if [ "$BUILT_KVER" != "$KVER" ]; then
    echo "ERROR: built kernelrelease='$BUILT_KVER' != upstream '$KVER'" >&2
    exit 1
fi
grep -q ' fman_get_loaded_ucode_id$' "$KDIR/System.map" || { echo "ERROR: fman_get_loaded_ucode_id missing from System.map (patch 186)" >&2; exit 1; }
grep -q ' rtl8211f_read_status$' "$KDIR/System.map" || { echo "ERROR: rtl8211f_read_status missing from System.map (patch 187)" >&2; exit 1; }

# 6. Build, strip, sign & verify all 9 OOT modules
log "6/9 Building & signing 9 OOT modules"
OOT_OUT="$WORK_DIR/oot-kos"
OOT_SRC="$WORK_DIR/oot-src"
mkdir -p "$OOT_OUT" "$OOT_SRC"

pkg_toml_field() {
    python3 - "$VB_KDIR/package.toml" "$1" "$2" <<'PY'
import sys, tomllib
data = tomllib.load(open(sys.argv[1], "rb"))
for pkg in data.get("packages", []):
    if pkg.get("name") == sys.argv[2]:
        print(pkg.get(sys.argv[3], ""))
        break
PY
}

# 6a. fdo.ko
cp -a "$REPO_ROOT/kernel/fdo/oot-modules/fdo" "$OOT_SRC/fdo"
make -C "$KDIR" M="$OOT_SRC/fdo" ARCH=arm64 CONFIG_NET_FDO=m -j"$NPROC" modules
cp "$OOT_SRC/fdo/fdo.ko" "$OOT_OUT/fdo.ko"

# 6b. jool (v4.1.15)
JOOL_VER="$(sed -n 's/^PACKAGE_VERSION=//p' "$VB_KDIR/build-jool.sh" | head -n1)"
JOOL_VER="${JOOL_VER:-4.1.15}"
curl -fSL -o "$OOT_SRC/jool.tar.gz" "https://github.com/NICMx/Jool/archive/refs/tags/v${JOOL_VER}.tar.gz"
tar -xf "$OOT_SRC/jool.tar.gz" -C "$OOT_SRC"
JOOL_DIR="$(find "$OOT_SRC" -mindepth 1 -maxdepth 1 -type d -name "Jool-*" | head -n1)"
make -C "$KDIR" M="$JOOL_DIR/src/mod/common" ARCH=arm64 -j"$NPROC" modules
make -C "$KDIR" M="$JOOL_DIR/src/mod/nat64" ARCH=arm64 -j"$NPROC" modules
make -C "$KDIR" M="$JOOL_DIR/src/mod/siit" ARCH=arm64 -j"$NPROC" modules
cp "$JOOL_DIR/src/mod/common/jool_common.ko" "$JOOL_DIR/src/mod/nat64/jool.ko" "$JOOL_DIR/src/mod/siit/jool_siit.ko" "$OOT_OUT/"

# 6c. nat-rtsp
RTSP_URL="$(pkg_toml_field nat-rtsp scm_url)"
RTSP_COMMIT="$(pkg_toml_field nat-rtsp commit_id)"
git clone -q "$RTSP_URL" "$OOT_SRC/nat-rtsp"
git -C "$OOT_SRC/nat-rtsp" checkout -q "$RTSP_COMMIT"
make -C "$OOT_SRC/nat-rtsp" KERNELDIR="$KDIR" ARCH=arm64 -j"$NPROC"
cp "$OOT_SRC/nat-rtsp/nf_conntrack_rtsp.ko" "$OOT_SRC/nat-rtsp/nf_nat_rtsp.ko" "$OOT_OUT/"

# 6d. ipt-netflow
NETFLOW_URL="$(pkg_toml_field ipt-netflow scm_url)"
NETFLOW_COMMIT="$(pkg_toml_field ipt-netflow commit_id)"
git clone -q "$NETFLOW_URL" "$OOT_SRC/ipt-netflow"
git -C "$OOT_SRC/ipt-netflow" checkout -q "$NETFLOW_COMMIT"
if [ -d "$VB_KDIR/patches/ipt-netflow" ]; then
    for p in "$VB_KDIR/patches/ipt-netflow"/*; do
        [ -f "$p" ] && patch -d "$OOT_SRC/ipt-netflow" -p1 < "$p"
    done
fi
if [ -f "$REPO_ROOT/kernel/oot-patches/ipt-netflow/sampling-log-level.patch" ]; then
    patch -d "$OOT_SRC/ipt-netflow" -p1 < "$REPO_ROOT/kernel/oot-patches/ipt-netflow/sampling-log-level.patch"
fi
(cd "$OOT_SRC/ipt-netflow" && ./configure --enable-direction --enable-macaddress --enable-vlan --enable-sampler --enable-aggregation --kdir="$KDIR" && make ipt_NETFLOW.ko)
cp "$OOT_SRC/ipt-netflow/ipt_NETFLOW.ko" "$OOT_OUT/ipt_NETFLOW.ko"

# 6e. accel-ppp-ng kernel drivers (ipoe.ko + vlan_mon.ko, no VPP userspace needed)
ACCEL_URL="$(pkg_toml_field accel-ppp-ng scm_url)"
ACCEL_COMMIT="$(pkg_toml_field accel-ppp-ng commit_id)"
git clone -q "$ACCEL_URL" "$OOT_SRC/accel-ppp-ng"
git -C "$OOT_SRC/accel-ppp-ng" checkout -q "$ACCEL_COMMIT"
mkdir -p "$OOT_SRC/accel-ppp-ng/build"
cmake -S "$OOT_SRC/accel-ppp-ng" -B "$OOT_SRC/accel-ppp-ng/build" \
    -DBUILD_IPOE_DRIVER=TRUE \
    -DBUILD_VLAN_MON_DRIVER=TRUE \
    -DKDIR="$KDIR" \
    -DMODULES_KDIR="$KVER"
cmake --build "$OOT_SRC/accel-ppp-ng/build" --target ipoe_drv vlan_mon_drv -j"$NPROC"
cp "$OOT_SRC/accel-ppp-ng/build/drivers/ipoe/driver/ipoe.ko" "$OOT_OUT/ipoe.ko"
cp "$OOT_SRC/accel-ppp-ng/build/drivers/vlan_mon/driver/vlan_mon.ko" "$OOT_OUT/vlan_mon.ko"

OOT_KOS=(
    "$OOT_OUT/fdo.ko"
    "$OOT_OUT/jool_common.ko"
    "$OOT_OUT/jool.ko"
    "$OOT_OUT/jool_siit.ko"
    "$OOT_OUT/nf_conntrack_rtsp.ko"
    "$OOT_OUT/nf_nat_rtsp.ko"
    "$OOT_OUT/ipt_NETFLOW.ko"
    "$OOT_OUT/ipoe.ko"
    "$OOT_OUT/vlan_mon.ko"
)
for ko in "${OOT_KOS[@]}"; do
    sign_and_strip "$ko"
done
verify_ko_sig "$CERT_SERIAL" "${OOT_KOS[@]}"
verify_ko_crcs "$KDIR/Module.symvers" "${OOT_KOS[@]}"

# 7. Compile Cambium NSE 3000 DTB
log "7/9 Compiling fsl-ls1043a-nse3000.dtb"
cpp -nostdinc -undef -D__DTS__ -x assembler-with-cpp \
    -I "$KDIR/arch/arm64/boot/dts/freescale" \
    -I "$KDIR/include" \
    "$REPO_ROOT/boards/ls1043a/dtb/fsl-ls1043a-nse3000.dts" \
    "$WORK_DIR/nse3000.dts.pp"
"$KDIR/scripts/dtc/dtc" -I dts -O dtb -o "$OUT_DIR/fsl-ls1043a-nse3000.dtb" "$WORK_DIR/nse3000.dts.pp"

# Install all in-tree modules once into a staging dir (stripped + signed)
MOD_STAGE="$WORK_DIR/mod-stage"
mkdir -p "$MOD_STAGE"
make -C "$KDIR" ARCH=arm64 INSTALL_MOD_PATH="$MOD_STAGE" INSTALL_MOD_STRIP=1 modules_install >/dev/null
mapfile -t BUILT_INTREE_KOS < <(find "$MOD_STAGE/lib/modules/$KVER/kernel" -name '*.ko' | sort)
for ko in "${BUILT_INTREE_KOS[@]}"; do
    "$KDIR/scripts/sign-file" sha512 \
        "$KDIR/certs/signing_key.pem" \
        "$KDIR/certs/signing_key.x509" \
        "$ko"
done
# Build lookup table: basename -> full path of signed built .ko
declare -A BUILT_KO_BY_NAME=()
for ko in "${BUILT_INTREE_KOS[@]}"; do
    BUILT_KO_BY_NAME["$(basename "$ko")"]="$ko"
done
for ko in "${OOT_KOS[@]}"; do
    BUILT_KO_BY_NAME["$(basename "$ko")"]="$ko"
done

# 8. Refresh initrd.img (stock, NO proprietary firmware)
log "8/9 Refreshing initrd.img with signed ${KVER} modules"
mkdir -p "$WORK_DIR/initrd"
(cd "$WORK_DIR/initrd" && zstd -dc "$WORK_DIR/extracted/initrd.img" | cpio -idmu --quiet)
if [ -d "$WORK_DIR/initrd/usr/lib/modules/$KVER" ]; then
    INITRD_MOD_ROOT="$WORK_DIR/initrd/usr"
else
    INITRD_MOD_ROOT="$WORK_DIR/initrd"
fi
INITRD_REPLACED=()
while IFS= read -r -d '' target; do
    base="$(basename "$target")"
    src="${BUILT_KO_BY_NAME[$base]:-}"
    if [ -z "$src" ]; then
        echo "ERROR: no freshly built replacement for initrd module $target" >&2
        exit 1
    fi
    cp -p "$src" "$target"
    INITRD_REPLACED+=("$target")
done < <(find "$INITRD_MOD_ROOT/lib/modules/$KVER" -name '*.ko' -print0)
verify_ko_sig "$CERT_SERIAL" "${INITRD_REPLACED[@]}"
verify_ko_crcs "$KDIR/Module.symvers" "${INITRD_REPLACED[@]}"
depmod -b "$INITRD_MOD_ROOT" "$KVER"
(cd "$WORK_DIR/initrd" && find . -print0 | sort -z | cpio -o -H newc --null --reproducible --quiet | zstd -q -T0 -9 > "$OUT_DIR/initrd.img")
mkimage -A arm64 -O linux -T ramdisk -C none -n "NSE3000 initrd" -d "$OUT_DIR/initrd.img" "$OUT_DIR/uInitrd" >/dev/null

# 9. Patch upstream squashfs & build bundle + repacked ISO
log "9/9 Patching rootfs & packing NSE 3000 bundle + ISO"
ROOTFS="$WORK_DIR/rootfs"
rm -rf "$ROOTFS/lib/modules/$KVER/kernel" "$ROOTFS/lib/modules/$KVER/extra"
mkdir -p "$ROOTFS/lib/modules/$KVER/extra"
cp -a "$MOD_STAGE/lib/modules/$KVER/kernel" "$ROOTFS/lib/modules/$KVER/kernel"
cp -p "$MOD_STAGE/lib/modules/$KVER/modules.order" "$MOD_STAGE/lib/modules/$KVER/modules.builtin" \
    "$MOD_STAGE/lib/modules/$KVER/modules.builtin.modinfo" "$ROOTFS/lib/modules/$KVER/" 2>/dev/null || true
find "$ROOTFS/lib/modules/$KVER/kernel" -name '*.ko' -print0 | xargs -0 -P "$NPROC" xz -T1 -f

# fdo.ko stays uncompressed (matches upstream); other 8 OOT modules are .ko.xz
cp -p "$OOT_OUT/fdo.ko" "$ROOTFS/lib/modules/$KVER/extra/fdo.ko"
for ko in "${OOT_KOS[@]}"; do
    base="$(basename "$ko")"
    [ "$base" = "fdo.ko" ] && continue
    xz -c "$ko" > "$ROOTFS/lib/modules/$KVER/extra/${base}.xz"
done
depmod -b "$ROOTFS" "$KVER"
for mod in fdo.ko jool.ko ipt_NETFLOW.ko nf_conntrack_rtsp.ko nf_nat_rtsp.ko ipoe.ko vlan_mon.ko; do
    grep -q "/${mod}" "$ROOTFS/lib/modules/$KVER/modules.dep" || { echo "ERROR: ${mod} missing from modules.dep" >&2; exit 1; }
done

# Apply the 3 LS1043A Python patches onto installed rootfs paths
for p in \
    "$REPO_ROOT/boards/ls1043a/patches/vyos-1x-ceetm-hw-tc-offload.patch" \
    "$REPO_ROOT/boards/ls1043a/patches/vyos-1x-ls1043a-fdo-port-map.patch" \
    "$REPO_ROOT/boards/ls1043a/patches/vyos-1x-ls1043a-nse3000-port-order.patch"; do
    sed -e 's|a/python/vyos/|a/usr/lib/python3/dist-packages/vyos/|g' \
        -e 's|b/python/vyos/|b/usr/lib/python3/dist-packages/vyos/|g' \
        -e 's|a/src/conf_mode/|a/usr/libexec/vyos/conf_mode/|g' \
        -e 's|b/src/conf_mode/|b/usr/libexec/vyos/conf_mode/|g' \
        "$p" > "$WORK_DIR/$(basename "$p")"
    patch -d "$ROOTFS" -p1 --no-backup-if-mismatch -f < "$WORK_DIR/$(basename "$p")"
done

# Stage updated scripts, rules, Option B units & enablement symlinks
install -m 0755 "$REPO_ROOT/data/vyos-1x-files/src/op_mode/show_offload.py" "$ROOTFS/usr/libexec/vyos/op_mode/show_offload.py"
for s in fdo-check caam-check pcd-snapshot vyos-offload-fdo vyos-boot-confirm; do
    install -m 0755 "$REPO_ROOT/board/scripts/$s" "$ROOTFS/usr/local/bin/$s"
done
install -m 0644 "$REPO_ROOT/board/scripts/99-dpaa1-offloads.rules" "$ROOTFS/etc/udev/rules.d/99-dpaa1-offloads.rules"
for s in nse3000-data-bind vyos-boot-confirm-ls1043a nse3000-ledd; do
    install -m 0755 "$REPO_ROOT/boards/ls1043a/scripts/$s" "$ROOTFS/usr/local/bin/$s"
done
for u in nse3000-data-bind.service nse3000-ledd.service; do
    install -m 0644 "$REPO_ROOT/boards/ls1043a/systemd/$u" "$ROOTFS/etc/systemd/system/$u"
done
mkdir -p "$ROOTFS/usr/share/nse3000" "$ROOTFS/boot"
install -m 0644 "$REPO_ROOT/boards/ls1043a/boot/fw_env.config" "$ROOTFS/usr/share/nse3000/fw_env.config"
install -m 0644 "$OUT_DIR/fsl-ls1043a-nse3000.dtb" "$ROOTFS/boot/fsl-ls1043a-nse3000.dtb"
mkdir -p "$ROOTFS/etc/systemd/system/local-fs.target.wants" "$ROOTFS/etc/systemd/system/multi-user.target.wants"
ln -sf ../nse3000-data-bind.service "$ROOTFS/etc/systemd/system/local-fs.target.wants/nse3000-data-bind.service"
ln -sf ../nse3000-ledd.service "$ROOTFS/etc/systemd/system/multi-user.target.wants/nse3000-ledd.service"

python3 -m py_compile \
    "$ROOTFS/usr/lib/python3/dist-packages/vyos/ifconfig/ethernet.py" \
    "$ROOTFS/usr/libexec/vyos/conf_mode/interfaces_ethernet.py" \
    "$ROOTFS/usr/lib/python3/dist-packages/vyos/ifconfig/ifname_store.py" \
    "$ROOTFS/usr/lib/python3/dist-packages/vyos/qos/trafficshaper.py" \
    "$ROOTFS/usr/libexec/vyos/op_mode/show_offload.py"

mksquashfs "$ROOTFS" "$OUT_DIR/${IMG_NAME}.squashfs" -comp xz -b 262144 -always-use-fragments -noappend >/dev/null

cp "$KDIR/arch/arm64/boot/Image" "$OUT_DIR/Image"
gzip -9c "$OUT_DIR/Image" > "$OUT_DIR/vmlinuz"
mkimage -A arm64 -O linux -T script -C none -n 'NSE3000 boot' \
    -d "$REPO_ROOT/boards/ls1043a/boot/boot.cmd" "$OUT_DIR/boot.scr" >/dev/null
printf 'vyos_image=%s\n' "$IMG_NAME" > "$OUT_DIR/vyos.env"

xorriso -indev "$WORK_DIR/upstream.iso" \
    -outdev "$OUT_DIR/vyos-${IMG_NAME}-arm64.iso" \
    -boot_image any replay \
    -update "$OUT_DIR/vmlinuz" /live/vmlinuz \
    -update "$OUT_DIR/initrd.img" /live/initrd.img \
    -update "$OUT_DIR/${IMG_NAME}.squashfs" /live/filesystem.squashfs \
    -map "$OUT_DIR/fsl-ls1043a-nse3000.dtb" /fsl-ls1043a-nse3000.dtb

cat > "$OUT_DIR/prepend-fman-ucode.sh" <<'EOF'
#!/usr/bin/env bash
# Prepend a local NXP fsl_fman_ucode_210_10_1.bin as a Debian usrmerge-safe
# early CPIO archive (usr/lib/firmware only — NEVER top-level lib/).
set -euo pipefail
UCODE="${1:?Usage: $0 /path/to/fsl_fman_ucode_210_10_1.bin [initrd.img] [uInitrd]}"
INITRD="${2:-initrd.img}"
OUT="${3:-uInitrd}"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/usr/lib/firmware"
cp "$UCODE" "$STAGE/usr/lib/firmware/fsl_fman_ucode_210_10_1.bin"
(cd "$STAGE" && printf 'usr\nusr/lib\nusr/lib/firmware\nusr/lib/firmware/fsl_fman_ucode_210_10_1.bin\n' \
    | cpio -o -H newc --reproducible) > "$STAGE/early.cpio"
cat "$STAGE/early.cpio" "$INITRD" > "$STAGE/initrd-fdo.img"
mkimage -A arm64 -O linux -T ramdisk -C none -n 'NSE3000 initrd + FMan 210.10.1' \
    -d "$STAGE/initrd-fdo.img" "$OUT"
echo "Wrote $OUT"
EOF
chmod 0755 "$OUT_DIR/prepend-fman-ucode.sh"

(cd "$OUT_DIR" && sha256sum -- * > SHA256SUMS)
rm -rf "$WORK_DIR"
echo "DONE: bundle written to $OUT_DIR"
ls -lh "$OUT_DIR"
