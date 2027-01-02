#!/bin/sh
# Builds usb/ipu7hal/root.tgz (Intel IPU7 libcamhal + ipu7_v4l2_feeder chroot for Intel IPU7 / Lunar Lake Lunar Lake XPS 13 9350 Panther Lake laptops).
# Key fixes baked in:
#   1. Android GKI disables CONFIG_SYSVIPC (shmget returns ENOSYS), so src/iutils/CameraShm.cpp is
#      replaced with an in-process stub.
#   2. Lunar Lake lacks AVX-512, so ipu7_v4l2_feeder is compiled for baseline x86-64 (-march=x86-64).
set -eu
cd "$(dirname "$0")/.."
ROOT=$(pwd)
WORK=$ROOT/build/ipu7hal-work
HAL_COMMIT=2f8acf2d519fe9d35e6a5e0942d163a5e5f973ec
BINS_COMMIT=c538fdcb224ab877f155726fcf4bcba6580c9d94

mkdir -p "$WORK" "$ROOT/usb/ipu7hal"
if [ ! -d "$WORK/ipu7-camera-hal/.git" ]; then
  git clone https://github.com/intel/ipu7-camera-hal.git "$WORK/ipu7-camera-hal"
fi
git -C "$WORK/ipu7-camera-hal" checkout -q "$HAL_COMMIT"

if [ ! -d "$WORK/ipu7-camera-bins/.git" ]; then
  git clone https://github.com/intel/ipu7-camera-bins.git "$WORK/ipu7-camera-bins"
fi
git -C "$WORK/ipu7-camera-bins" checkout -q "$BINS_COMMIT"

rm -rf "$WORK/hal-src" "$WORK/out" "$WORK/rootfs"
cp -a "$WORK/ipu7-camera-hal" "$WORK/hal-src"
cat << 'CPP' > "$WORK/hal-src/src/iutils/CameraShm.cpp"
#include "iutils/CameraShm.h"
#include "iutils/Errors.h"
namespace icamera {
static bool g_cam_open[MAX_CAMERA_NUMBER] = {};
CameraSharedMemory::CameraSharedMemory() {}
CameraSharedMemory::~CameraSharedMemory() {}
int CameraSharedMemory::CameraDeviceOpen(int cameraId) {
    if (cameraId < 0 || cameraId >= MAX_CAMERA_NUMBER) return BAD_VALUE;
    g_cam_open[cameraId] = true;
    return OK;
}
void CameraSharedMemory::CameraDeviceClose(int cameraId) {
    if (cameraId >= 0 && cameraId < MAX_CAMERA_NUMBER) g_cam_open[cameraId] = false;
}
int CameraSharedMemory::cameraDeviceOpenNum() {
    int n = 0;
    for (int i = 0; i < MAX_CAMERA_NUMBER; i++) if (g_cam_open[i]) n++;
    return n;
}
void CameraSharedMemory::acquireSharedMemory() {}
void CameraSharedMemory::releaseSharedMemory() {}
}  // namespace icamera
CPP

docker run --rm --platform linux/amd64 \
  -v "$WORK":/work -v "$ROOT/tools/ipu7_v4l2_feeder.cpp":/src/ipu7_v4l2_feeder.cpp:ro \
  debian:trixie bash -euxc '
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
      build-essential cmake pkg-config libexpat1-dev libdrm-dev libjsoncpp-dev zlib1g-dev ca-certificates patchelf
    cp -a /work/ipu7-camera-bins/lib/* /usr/lib/
    cp -a /work/ipu7-camera-bins/include/* /usr/include/
    mkdir -p /work/out/build /work/out/prefix
    cmake -S /work/hal-src -B /work/out/build \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_INSTALL_PREFIX=/work/out/prefix \
      -DIPU_VERSIONS="${IPU_VER:-ipu7x}" \
      -DBUILD_CAMHAL_ADAPTOR=OFF \
      -DBUILD_CAMHAL_PLUGIN=OFF \
      -DCMAKE_CXX_FLAGS="-DGBOS_NO_CAMERA_SHM -march=x86-64 -mtune=generic"
    cmake --build /work/out/build -j"$(nproc)"
    cmake --install /work/out/build
    g++ -O2 -march=x86-64 -mtune=generic -std=c++17 \
      -I/work/hal-src/include -I/work/hal-src/include/api \
      /src/ipu7_v4l2_feeder.cpp \
      -L/work/out/prefix/lib -Wl,-rpath,/usr/lib/ipu7x:/usr/lib \
      -lcamhal -lpthread \
      -o /work/out/ipu7_v4l2_feeder
    strip --strip-unneeded /work/out/ipu7_v4l2_feeder
    mkdir -p /work/rootfs/{dev,etc,lib64,out,proc,run,sys,tmp,usr/bin,usr/lib/ipu7x,var}
    cp -a /work/ipu7-camera-bins/etc/camera /work/rootfs/etc/
    cp -a /work/out/prefix/etc/camera/ipu7x/* /work/rootfs/etc/camera/ipu7x/ 2>/dev/null || true
    cp -a /work/ipu7-camera-bins/lib/ipu7x/* /work/rootfs/usr/lib/ipu7x/ 2>/dev/null || cp -a /work/ipu7-camera-bins/lib/* /work/rootfs/usr/lib/ipu7x/
    cp -a /work/out/prefix/lib/libcamhal.so* /work/rootfs/usr/lib/ipu7x/ 2>/dev/null || cp -a /work/out/prefix/usr/lib/ipu7x/libcamhal.so* /work/rootfs/usr/lib/ipu7x/
    cp -a /work/out/ipu7_v4l2_feeder /work/rootfs/usr/bin/ipu7_v4l2_feeder
    cp -a /lib64/ld-linux-x86-64.so.2 /work/rootfs/lib64/
    for lib in libc.so.6 libdl.so.2 libdrm.so.2 libexpat.so.1 libgcc_s.so.1 libjsoncpp.so.26 libm.so.6 libpthread.so.0 librt.so.1 libstdc++.so.6; do
      f=$(find /lib/x86_64-linux-gnu /usr/lib/x86_64-linux-gnu -name "$lib" | head -n 1)
      [ -n "$f" ] && cp -L "$f" "/work/rootfs/usr/lib/$lib"
    done
    printf "/usr/lib/ipu7x\n/usr/lib\n" > /work/rootfs/etc/ld.so.conf
    printf "root:x:0:0:root:/root:/bin/sh\n" > /work/rootfs/etc/passwd
    tar -C /work/rootfs -czf /work/root.tgz .
  '
cp -a "$WORK/root.tgz" "$ROOT/usb/ipu7hal/root.tgz"
ls -la "$ROOT/usb/ipu7hal/root.tgz"
