#!/bin/sh
# Builds out-of-tree Intel IPU7 (ISYS + PSYS), patched Intel CVS (vision-drivers), and v4l2loopback
# inside the gbos-kbuild container against /build/out, signs them with the kernel's module key,
# installs them into /build/modroot_all/lib/modules/<rel>/extra/, and runs depmod.
set -eu
SRC=/build/src
OUT=/build/out
MODROOT=${1:-/build/modroot_all}
CLANG_BIN=${2:-/build/inputs/clang-r584948c/bin}
JOBS=${3:-$(nproc)}
REL=$(cat "$OUT/include/config/kernel.release")
EXTRA="$MODROOT/lib/modules/$REL/extra"
mkdir -p "$EXTRA"

# Build in temporary copies so out-of-tree Kbuild never dirties /build/inputs
rm -rf /build/oot-work && mkdir -p /build/oot-work
cp -a /build/inputs/ipu7-drivers /build/oot-work/ipu7
cp -a /build/inputs/vision-drivers /build/oot-work/vision
cp -a /host/kernel/v4l2loopback /build/oot-work/v4l2loopback

# Apply S0ix + acquire/release + ipu_bridge fwnode self-heal patch to intel_cvs.c (git apply, not patch)
git -C /build/oot-work/vision apply -p1 /host/kernel/ipu7/vision-drivers-icvs-s0ix.patch

# 1. intel-ipu7.ko + intel-ipu7-isys.ko + intel-ipu7-psys.ko
# Build subdirectories directly (avoiding top-level Makefile self-recursion under O=/build/out)
IPU_FLAGS="EXTERNAL_BUILD=1 CONFIG_VIDEO_INTEL_IPU7=m CONFIG_IPU_BRIDGE=y EXTRA_CFLAGS=-I/build/oot-work/ipu7/include\ -DCONFIG_IPU_BRIDGE\ -DEXTERNAL_BUILD=1"
eval make -C "$SRC" O="$OUT" ARCH=x86_64 LLVM="$CLANG_BIN/" CC="$CLANG_BIN/clang-22" \
  M=/build/oot-work/ipu7/drivers/media/pci/intel/ipu7 $IPU_FLAGS -j"$JOBS" modules
eval make -C "$SRC" O="$OUT" ARCH=x86_64 LLVM="$CLANG_BIN/" CC="$CLANG_BIN/clang-22" \
  M=/build/oot-work/ipu7/drivers/media/pci/intel/ipu7/psys \
  KBUILD_EXTRA_SYMBOLS=/build/oot-work/ipu7/drivers/media/pci/intel/ipu7/Module.symvers \
  $IPU_FLAGS -j"$JOBS" modules

# 2. intel_cvs.ko
make -C "$SRC" O="$OUT" ARCH=x86_64 LLVM="$CLANG_BIN/" CC="$CLANG_BIN/clang-22" \
  M=/build/oot-work/vision/drivers/misc/icvs \
  EXTRA_CFLAGS="-I/build/oot-work/vision/include" -j"$JOBS" modules

# 3. v4l2loopback.ko
make -C "$SRC" O="$OUT" ARCH=x86_64 LLVM="$CLANG_BIN/" CC="$CLANG_BIN/clang-22" \
  M=/build/oot-work/v4l2loopback -j"$JOBS" modules

# Strip debug symbols, sign with ephemeral kernel module key, install into extra/, and depmod
for ko in \
  /build/oot-work/ipu7/drivers/media/pci/intel/ipu7/intel-ipu7.ko \
  /build/oot-work/ipu7/drivers/media/pci/intel/ipu7/intel-ipu7-isys.ko \
  /build/oot-work/ipu7/drivers/media/pci/intel/ipu7/psys/intel-ipu7-psys.ko \
  /build/oot-work/vision/drivers/misc/icvs/intel_cvs.ko \
  /build/oot-work/v4l2loopback/v4l2loopback.ko; do
  "$CLANG_BIN/llvm-strip" --strip-debug "$ko"
  if [ -x "$OUT/scripts/sign-file" ] && [ -f "$OUT/certs/signing_key.pem" ]; then
    "$OUT/scripts/sign-file" sha256 "$OUT/certs/signing_key.pem" "$OUT/certs/signing_key.x509" "$ko"
  fi
  cp -f "$ko" "$EXTRA/"
done
depmod -a -b "$MODROOT" "$REL"
echo "OOT modules installed into $EXTRA:"
ls -la "$EXTRA"
