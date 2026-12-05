#!/bin/sh
# Build Intel's out-of-tree IPU6 PSYS driver (the IPU6 processing system: /dev/ipu-psys0, used by
# Intel's IPU6 camera HAL) for the gbOS86 kernel in the gbos-ksrc docker volume, strip it and sign
# it with that tree's module key. The in-tree ISYS (intel-ipu6, intel-ipu6-isys) already creates
# the "intel_ipu6.psys" auxiliary device and exports what PSYS needs (namespace INTEL_IPU6), so
# for kernels >= 6.10 only the psys/ folder of intel/ipu6-drivers is built (Intel's README).
#
#   tools/build_ipu6_psys.sh [IPU6_DRIVERS_CHECKOUT] [OUT.ko]
#
# IPU6_DRIVERS_CHECKOUT defaults to build/intel/ipu6-drivers, a checkout of
# https://github.com/intel/ipu6-drivers (tested at e52f5e8, 2026-11-04; only
# drivers/media/pci/intel/ipu6/psys and include/uapi/linux/ipu-psys.h are used).
# OUT.ko defaults to usb/kmod/intel-ipu6-psys.ko. OUT.ko.kernel gets "RELEASE #BUILD" of the kernel
# it was built for; tools/ipu6hal/ipu6hal-camera.sh compares it with the running kernel and refuses
# a mismatch (the cameras then fall back to ipu6-loopback). Rebuild after every kernel build
# (tools/ipu6hal/build_pack.sh runs this).
#
# Patch for 6.18: ipu6_bus_device.ctrl became a const pointer; it still points to the writable
# devm_kmemdup copy made in ipu6.c, so ipu_buttress_set_psys_ratio() casts the const away.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SRC=${1:-$ROOT/build/intel/ipu6-drivers}
OUT=${2:-$ROOT/usb/kmod/intel-ipu6-psys.ko}
PSYS=drivers/media/pci/intel/ipu6/psys
[ -f "$SRC/$PSYS/ipu6-psys.c" ] || { echo "no $SRC/$PSYS (clone intel/ipu6-drivers there)" >&2; exit 1; }

tar -C "$SRC" -cf - "$PSYS" include/uapi/linux/ipu-psys.h |
docker run --rm -i --network none -v gbos-ksrc:/build gbos-kbuild sh -c '
	set -e
	rm -rf /build/psys && mkdir -p /build/psys/inc/uapi/linux && cd /build/psys && tar xf -
	cp include/uapi/linux/ipu-psys.h inc/uapi/linux/
	M=/build/psys/'"$PSYS"'
	grep -q "struct ipu6_buttress_ctrl \*ctrl = isp->psys->ctrl;" $M/ipu6-psys.c
	sed -i "s|struct ipu6_buttress_ctrl \*ctrl = isp->psys->ctrl;|/* 6.18: const pointer to the writable devm_kmemdup copy (ipu6.c) */ struct ipu6_buttress_ctrl *ctrl = (struct ipu6_buttress_ctrl *)isp->psys->ctrl;|" $M/ipu6-psys.c
	C=$(ls -d /build/inputs/clang-r5849* | head -1)
	export PATH=$C/bin:$PATH LD_LIBRARY_PATH=$C/lib:${LD_LIBRARY_PATH:-}
	make -C /build/src O=/build/out ARCH=x86_64 LLVM=$C/bin/ CC=$C/bin/clang-22 M=$M \
		CONFIG_VIDEO_INTEL_IPU6=m KCFLAGS="-I/build/src/drivers/media/pci/intel/ipu6 -I/build/psys/inc" \
		modules -j${JOBS:-6} >&2
	cp $M/intel-ipu6-psys.ko /build/psys/out.ko
	$C/bin/llvm-strip --strip-debug /build/psys/out.ko
	/build/out/scripts/sign-file sha1 /build/out/certs/signing_key.pem /build/out/certs/signing_key.x509 /build/psys/out.ko
	echo "$(cat /build/out/include/config/kernel.release) #$(cat /build/out/.version)" > /build/psys/kernel
	echo "kernel: $(cat /build/psys/kernel)" >&2
'
docker run --rm -v gbos-ksrc:/build gbos-kbuild cat /build/psys/out.ko > "$OUT.tmp"
mv "$OUT.tmp" "$OUT"
docker run --rm -v gbos-ksrc:/build gbos-kbuild cat /build/psys/kernel > "$OUT.kernel"
modinfo "$OUT" | grep -E '^(vermagic|depends|alias|sig_key):'
sha256sum "$OUT"
