#!/bin/sh
# Build the stick folder gbos/ipu6hal/ (Intel's IPU6 camera HAL for the Latitude 7320 cameras) in one
# command, from the Windows camera drivers of the laptop:
#
#   tools/ipu6hal/build_pack.sh [DRIVERSTORE] [OUT_DIR]
#
# DRIVERSTORE  Windows' C:\Windows\System32\DriverStore\FileRepository as seen from Linux: default
#              /mnt/c/Windows/System32/DriverStore/FileRepository (WSL on the laptop's own Windows),
#              or e.g. /mnt/win/Windows/System32/DriverStore/FileRepository for a mounted Windows
#              partition. It must hold ov5678.inf_amd64_* and ov8856.inf_amd64_* (Dell's Latitude
#              7320 camera package: OV5678_0BF501T3_TGL.aiqb, OV8856_0BA801T3_TGL.aiqb and their
#              graph_settings_*.xml).
# OUT_DIR      default build/ipu6hal-pack (in the main checkout; build/ is never committed).
#
# Output, copy all four to the stick's gbos/ipu6hal/ (hash-check the copies):
#   root.tgz                      glibc root + Intel's libraries + libcamhal + ipu6hal_feeder + the
#                                 camera config with the Windows tuning (PROPRIETARY: never commit it,
#                                 never put it in an update set)
#   intel-ipu6-psys.ko(.kernel)   Intel's PSYS driver for the kernel in the gbos-ksrc volume, and the
#                                 "RELEASE #BUILD" it was built for (ipu6hal-camera.sh refuses a module
#                                 for another kernel and the cameras fall back to ipu6-loopback)
#   ipu6hal-camera.sh             the wrapper the launcher starts
#
# Needs (local, nothing is downloaded by this script): docker; the image gbos-ipu6hal (built here from
# tools/ipu6hal/Dockerfile when missing: that pulls debian:trixie and its packages, so it asks
# first); checkouts in build/intel/ of https://github.com/intel/ipu6-camera-hal (tested 7ccab62),
# https://github.com/intel/ipu6-camera-bins (30e8766) and https://github.com/intel/ipu6-drivers
# (e52f5e8); the kernel tree in the gbos-ksrc volume (for the PSYS module; KERNEL=skip reuses OUT_DIR's
# module). REBUILD_HAL=1 rebuilds libcamhal even when build/intel/out/prefix exists.
#
# After a kernel rebuild: run this again (or only tools/build_ipu6_psys.sh build/intel/ipu6-drivers
# OUT_DIR/intel-ipu6-psys.ko) and copy the .ko and .ko.kernel to the stick.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
MAIN=$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir | sed 's#/\.git$##')
STORE=${1:-/mnt/c/Windows/System32/DriverStore/FileRepository}
OUT=${2:-$MAIN/build/ipu6hal-pack}
I=$MAIN/build/intel
T=$ROOT/tools/ipu6hal
die() { echo "build_pack: $*" >&2; exit 1; }

ls -d "$STORE"/ov5678.inf_amd64_* >/dev/null 2>&1 || die "no ov5678.inf_amd64_* in $STORE (the Windows camera drivers)"
ls -d "$STORE"/ov8856.inf_amd64_* >/dev/null 2>&1 || die "no ov8856.inf_amd64_* in $STORE"
for r in ipu6-camera-hal ipu6-camera-bins ipu6-drivers; do
	[ -d "$I/$r/.git" ] || die "missing $I/$r: git clone https://github.com/intel/$r $I/$r (ask the owner before downloading)"
done
command -v docker >/dev/null || die "docker is needed"
if ! docker image inspect gbos-ipu6hal >/dev/null 2>&1; then
	printf 'build_pack: the image gbos-ipu6hal is missing; build it from tools/ipu6hal/Dockerfile (downloads debian:trixie, ~400 MB)? [y/N] '
	read -r yes
	[ "$yes" = y ] || die "stopped"
	docker build -t gbos-ipu6hal "$T"
fi
mkdir -p "$OUT" "$I/out"

# 1. libcamhal (Intel's HAL, Tiger Lake only).
if [ "${REBUILD_HAL:-0}" = 1 ] || [ ! -f "$I/out/prefix/lib/libcamhal.so" ]; then
	echo "== libcamhal"
	docker run --rm --network none -v "$I:/src:ro" -v "$I/out:/out" -v "$T:/tool:ro" gbos-ipu6hal sh /tool/build_hal.sh
fi

# 2. The feeder and the capture test, against it.
echo "== ipu6hal_feeder"
docker run --rm --network none -v "$I/out:/out" -v "$T:/tool:ro" -v "$ROOT/kernel:/kernel:ro" gbos-ipu6hal sh -c '
	set -e
	F="-O2 -Wall -I/kernel -I/out/prefix/include/libcamhal/api -I/out/prefix/include/libcamhal/utils -I/out/prefix/include/libcamhal/linux"
	g++ $F -o /out/ipu6hal_feeder /tool/ipu6hal_feeder.cpp -L/out/prefix/lib -lcamhal -Wl,--allow-shlib-undefined
	g++ $F -o /out/ipu6_capture_test /tool/ipu6_capture_test.cpp -L/out/prefix/lib -lcamhal -Wl,--allow-shlib-undefined'

# 2b. The update-set copies (our own code only, never the tuning): usb/installer/ipu6hal/ holds the wrapper and the
# feeder, which updates deliver; the launcher prefers them over the pack's (tools/test_ipu6hal_shipped.sh checks them).
cp "$T/ipu6hal-camera.sh" "$I/out/ipu6hal_feeder" "$ROOT/usb/installer/ipu6hal/"

# 3. The camera config (HAL config + our profiles + the Windows tuning and graph settings).
echo "== camera config from $STORE"
R=$MAIN/build/ipu6hal-root
docker run --rm --network none -v "$MAIN/build:/b" gbos-ipu6hal sh -c "rm -rf /b/ipu6hal-root && mkdir -p /b/ipu6hal-root/etc/camera && chown -R $(id -u):$(id -g) /b/ipu6hal-root"
python3 "$T/make_config.py" "$I/out/prefix/etc/camera/ipu6" "$STORE" "$R/etc/camera/ipu6"

# 4. The root.
echo "== root.tgz"
docker run --rm --network none -v "$I:/src:ro" -v "$I/out:/out:ro" -v "$R:/root" -v "$T:/tool:ro" -v "$OUT:/pack" \
	gbos-ipu6hal sh -c 'sh /tool/make_root.sh > /dev/null && cp /root.tgz /pack/root.tgz'

# 5. The PSYS module for the gbos-ksrc kernel.
if [ "${KERNEL:-}" != skip ]; then
	echo "== intel-ipu6-psys.ko"
	sh "$ROOT/tools/build_ipu6_psys.sh" "$I/ipu6-drivers" "$OUT/intel-ipu6-psys.ko"
fi
[ -s "$OUT/intel-ipu6-psys.ko" ] && [ -s "$OUT/intel-ipu6-psys.ko.kernel" ] || die "no PSYS module (and .kernel) in $OUT"

cp "$T/ipu6hal-camera.sh" "$OUT/"
echo "== $OUT (copy to the stick's gbos/ipu6hal/; root.tgz is proprietary: never commit it)"
cd "$OUT" && sha256sum root.tgz intel-ipu6-psys.ko intel-ipu6-psys.ko.kernel ipu6hal-camera.sh
echo "PSYS module for kernel: $(cat intel-ipu6-psys.ko.kernel)"
