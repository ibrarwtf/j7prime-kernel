#!/bin/sh
# stable-build.sh: rebuild pmaports linux-postmarketos-stable (generic arm64 kernel) exactly like its
# APKBUILD (linux-7.3.tar.xz + patch-7.3.4.xz + the package's patches, config-stable.aarch64,
# make LLVM=1), then apply our build id on top:
#   patches/<kver>/*.patch  (patch -p1, in glob order)  and  <BUILD_DIR>/<BUILD>.fragment
# Runs inside an Alpine container on a native arm64 runner (same toolchain family as the package).
# env: BUILD BUILD_DIR OUT (absolute) ; optional PMAPORTS_COMMIT
set -eu
top=$(pwd)
KVER=7.3.4
KBASE=7.3
PMAPORTS=https://gitlab.nura.eco/api/v4/projects/226/repository/files   # = postmarketOS/pmaports (Nura mirror)
PMAPORTS_COMMIT=${PMAPORTS_COMMIT:-f86f71a06a2ceab7ba995f331d2fd858cd623893}  # "linux-postmarketos-stable: Upgrade to 7.3.4"
PKGDIR=device%2Fmain%2Flinux-postmarketos-stable
frag="$top/$BUILD_DIR/$BUILD.fragment"
[ -f "$frag" ] || { echo "::error::$BUILD_DIR/$BUILD.fragment not found"; exit 1; }
W=$HOME/stable
mkdir -p "$W" "$OUT"
cd "$W"

get_pm() { curl -fsSL -o "$1" "$PMAPORTS/$PKGDIR%2F$1/raw?ref=$PMAPORTS_COMMIT"; }
get_pm APKBUILD
grep -q "^pkgver=$KVER$" APKBUILD || { echo "::error::APKBUILD@$PMAPORTS_COMMIT is not $KVER"; exit 1; }
pkgrel=$(sed -n 's/^pkgrel=//p' APKBUILD)
# sha512sums block of the APKBUILD -> file list for sha512sum -c
sed -n '/^sha512sums="/,/^"/p' APKBUILD | grep -E '^[0-9a-f]{128}  ' >sums.txt
srcpatches=$(sed -n '/^source="/,/^"/p' APKBUILD | grep -oE '[0-9]{4}-[^ ]+\.patch' || true)
for f in $srcpatches config-stable.aarch64; do get_pm "$f"; done
curl -fsSL -o linux-$KBASE.tar.xz https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-$KBASE.tar.xz
curl -fsSL -o patch-$KVER.patch.xz https://cdn.kernel.org/pub/linux/kernel/v7.x/patch-$KVER.xz
for f in linux-$KBASE.tar.xz patch-$KVER.patch.xz $srcpatches config-stable.aarch64; do
	grep "  $f\$" sums.txt | sha512sum -c - || { echo "::error::sha512 mismatch for $f"; exit 1; }
done

rm -rf linux-$KBASE
tar xJf linux-$KBASE.tar.xz
cd linux-$KBASE
xz -dc ../patch-$KVER.patch.xz | patch -p1 -s
for p in $srcpatches; do echo "== pmaports $p"; patch -p1 -s <"../$p"; done
n=0
for p in "$top"/patches/$KVER/*.patch; do
	[ -e "$p" ] || continue
	echo "== ${p#$top/}"
	patch -p1 --no-backup-if-mismatch <"$p"
	n=$((n + 1))
done
# optional extra patch directories for this build id (one per line, relative to patches/), applied after
# patches/$KVER: lets an experiment reuse the p2 config (and its ccache) without touching the default set
extra="$top/$BUILD_DIR/$BUILD.patchdirs"
if [ -f "$extra" ]; then
	for d in $(grep -v '^#' "$extra"); do
		for p in "$top"/patches/$d/*.patch; do
			[ -e "$p" ] || { echo "::error::no patches in patches/$d"; exit 1; }
			echo "== ${p#$top/}"
			patch -p1 --no-backup-if-mismatch <"$p"
			n=$((n + 1))
		done
	done
fi
echo "applied $n j7prime patches"
# optional make LOCALVERSION suffix (not CONFIG_LOCALVERSION: that would change autoconf.h and miss ccache)
LV=$(cat "$top/$BUILD_DIR/$BUILD.localversion" 2>/dev/null || true)

mk() { make -j"$(nproc)" ARCH=arm64 LLVM=1 CC="ccache clang" KBUILD_BUILD_VERSION="$((pkgrel + 1))-$BUILD" ${LV:+LOCALVERSION=$LV} "$@"; }

cp ../config-stable.aarch64 .config
./scripts/kconfig/merge_config.sh -m .config "$frag" >/dev/null
mk olddefconfig
bash "$top/scripts/check-config.sh" "$frag" .config
echo "--- config changes vs config-stable.aarch64 (toolchain version symbols are expected):"
diff ../config-stable.aarch64 .config | grep '^[<>]' | grep -v '^[<>] #$' | tee "$OUT/config.diff" || true

# safety: the S2MU005 function drivers must be off; show what can match an S2MU005 node
echo "--- S2MU005 symbols in the final config:"
grep -E 'S2MU|S2M_|_S2M=|EXTCON_S2M' .config || true
echo "--- S2MU005 compatibles in built-in/module sources:"
grep -rn --include=*.c 's2mu005' drivers/mfd drivers/power drivers/extcon drivers/leds | grep -E 'compatible|of_device_id' || true

rel=$(mk -s kernelrelease)
echo "kernelrelease: $rel"
case "$rel" in *-"$BUILD"*|*-j7"$BUILD"*) ;; *) echo "::warning::kernelrelease '$rel' does not carry the build id";; esac

# optional modules-only build (<id>.modonly lists in-tree module directories): modules_prepare + those
# directories, no vmlinux. Only for kernels without MODVERSIONS (vermagic is the only ABI check), so the
# modules load into the already-built kernel with the same config; modpost cannot resolve vmlinux symbols.
modonly=$(grep -v '^#' "$top/$BUILD_DIR/$BUILD.modonly" 2>/dev/null || true)
if [ -n "$modonly" ]; then
	grep -q '^CONFIG_MODVERSIONS=y' .config && { echo "::error::modonly needs MODVERSIONS off"; exit 1; }
	mk modules_prepare
	for d in $modonly; do mk M="$d" KBUILD_MODPOST_WARN=1 modules; done
	mkdir -p "$OUT/ko"
	for d in $modonly; do find "$d" -name '*.ko' -exec cp {} "$OUT/ko/" \; ; done
	cp .config "$OUT/config"
	echo "$rel" >"$OUT/release.txt"
	ls -la "$OUT/ko"
	exit 0
fi

# fail fast: the DTB and our two drivers before the long build
mk exynos/exynos7870-on7xelte.dtb
mk drivers/power/supply/s2mu005_fg.o drivers/input/keyboard/mip4_touchkey.o
fc=$(grep -v '^#' "$top/$BUILD_DIR/$BUILD.fastcheck" 2>/dev/null || true)
[ -z "$fc" ] || mk $fc
echo "fast checks OK at $(date -u +%H:%M:%S)"

mk Image modules
ccache -s | tail -8 || true

mkdir -p "$OUT/mod"
mk -s modules_install INSTALL_MOD_PATH="$OUT/mod" INSTALL_MOD_STRIP=1
rm -f "$OUT"/mod/lib/modules/*/build "$OUT"/mod/lib/modules/*/source
tar -C "$OUT/mod" -cf "$OUT/modules.tar" lib
du -sh "$OUT/mod" "$OUT/modules.tar"
rm -rf "$OUT/mod"
cp arch/arm64/boot/Image "$OUT/Image"
cp arch/arm64/boot/dts/exynos/exynos7870-on7xelte.dtb "$OUT/"
scripts/dtc/dtc -q -I dtb -O dts -o "$OUT/exynos7870-on7xelte.decompiled.dts" arch/arm64/boot/dts/exynos/exynos7870-on7xelte.dtb
cp .config "$OUT/config"
echo "$rel" >"$OUT/release.txt"
{
	echo "linux-$KBASE.tar.xz + patch-$KVER (sha512 from the APKBUILD) + pmaports patches: $srcpatches"
	echo "recipe: pmaports device/main/linux-postmarketos-stable/APKBUILD pkgver=$KVER pkgrel=$pkgrel @ $PMAPORTS_COMMIT"
	echo "base config: config-stable.aarch64 @ $PMAPORTS_COMMIT + $BUILD_DIR/$BUILD.fragment"
	echo "j7prime patches: $(cd "$top" && ls patches/$KVER/*.patch | tr '\n' ' ')"
	echo "compiler: $(clang --version | head -1); rustc: $(rustc --version 2>/dev/null || echo none)"
	echo "kernelrelease: $rel"
} | tee "$OUT/source.txt"
