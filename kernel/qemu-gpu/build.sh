#!/bin/sh
# Build virtio-gpu.ko (+ virtio_dma_buf.ko) for the shipped kernel, only for QEMU boot tests (tools/qemu_boot_test.py): the laptop
# kernel has no virtual GPU driver, and Google's gralloc (minigbm) has a virtgpu backend. Built as external modules against the
# kernel tree in the gbos-ksrc volume (/build/out must be the kernel the stick runs: same Module.symvers), so the kernel itself and
# usb/modules are unchanged. Output: DEST/virtio-gpu.ko, DEST/virtio_dma_buf.ko (default build/qemu-gpu).
#   sh kernel/qemu-gpu/build.sh [DEST]
set -e
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
DEST=${1:-$ROOT/build/qemu-gpu}
mkdir -p "$DEST"
docker run --rm -v gbos-ksrc:/build -v "$DEST":/dest gbos-kbuild sh -ec '
  C=$(ls -d /build/inputs/clang-r* | tail -n 1)
  export PATH=$C/bin:$PATH LD_LIBRARY_PATH=$C/lib:${LD_LIBRARY_PATH:-}
  W=/build/extmod-qemu-gpu; rm -rf $W; mkdir -p $W/gpu $W/dmabuf
  cp /build/src/drivers/gpu/drm/virtio/*.c /build/src/drivers/gpu/drm/virtio/*.h $W/gpu/
  cp /build/src/drivers/virtio/virtio_dma_buf.c $W/dmabuf/
  printf "virtio-gpu-y := virtgpu_drv.o virtgpu_kms.o virtgpu_gem.o virtgpu_vram.o virtgpu_display.o virtgpu_vq.o virtgpu_fence.o virtgpu_object.o virtgpu_debugfs.o virtgpu_plane.o virtgpu_ioctl.o virtgpu_prime.o virtgpu_trace_points.o virtgpu_submit.o\nobj-m += virtio-gpu.o\nccflags-y += -DCONFIG_DRM_VIRTIO_GPU_KMS=1 -I\$(src)\n" > $W/gpu/Kbuild
  printf "obj-m += virtio_dma_buf.o\n" > $W/dmabuf/Kbuild
  M="make -C /build/src O=/build/out ARCH=x86_64 LLVM=$C/bin/ CC=$(ls $C/bin/clang-[0-9]* | head -n 1)"
  $M M=$W/dmabuf modules
  $M M=$W/gpu KBUILD_EXTRA_SYMBOLS=$W/dmabuf/Module.symvers modules
  cp $W/gpu/virtio-gpu.ko $W/dmabuf/virtio_dma_buf.ko /dest/
  chmod 644 /dest/*.ko; chown '"$(id -u):$(id -g)"' /dest/*.ko'
ls -la "$DEST"
