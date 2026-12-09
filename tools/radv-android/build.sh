#!/bin/sh
# Build Mesa's AMD Vulkan driver (RADV) as an Android vendor Vulkan HAL ("vulkan.<name>.so", x86_64) with the NDK, for AMD GPUs
# (Ryzen / Radeon). Google's image only has an Intel Vulkan driver; hook.sh can bind the result over /vendor/lib64/hw/vulkan.intel.so.
# EXPERIMENTAL (see README "AMD graphics").
#
#   tools/radv-android/build.sh [OUT_DIR]                    RADV -> OUT_DIR/vulkan.radv.so (default build/radv)
#   VK=intel_hasvk tools/radv-android/build.sh [OUT_DIR]     Mesa's Vulkan driver for Intel Gen 7/7.5/8 (Haswell, Broadwell; Google's
#                                                            vulkan.intel.so is ANV, Gen 9+ only) -> OUT_DIR/vulkan.hasvk.so (default build/hasvk)
#
# Needs no device libraries: Mesa's `android-stub` option links against stub liblog/libcutils/libhardware/libnativewindow/libsync (their
# real versions on the device are used at run time); only the AOSP headers are needed, which tools/swiftshader-android/build.sh
# already fetched into the docker volume gbos-swsr (run that once first, or let this script fetch them: same pinned commits).
# Downloads (once, into the docker volume gbos-swsr): Android NDK r30 (~739 MB, dl.google.com), Mesa main b888682c (~400 MB, gitlab.freedesktop.org),
# libdrm 2.4.133 (~10 MB), meson wraps for expat/zlib (a few MB, wrapdb.mesonbuild.com).
# No LLVM: RADV compiles shaders with its own ACO compiler.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
VK=${VK:-amd}
case $VK in amd) NAME=radv; LIB=libvulkan_radeon.so;; intel_hasvk) NAME=hasvk; LIB=libvulkan_intel_hasvk.so;; *) echo "VK=amd or intel_hasvk"; exit 2;; esac
OUT=${1:-$HERE/../../build/$NAME}; mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd)
docker build --platform linux/amd64 -q -t gbos-radvbuild - <<'DOCKERFILE' >/dev/null
FROM --platform=linux/amd64 debian:trixie-slim
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends curl ca-certificates unzip git ninja-build meson pkgconf bison flex \
    python3 python3-mako python3-yaml python3-packaging python3-ply glslang-tools xz-utils make file binutils build-essential cmake >/dev/null && rm -rf /var/lib/apt/lists/*
# hasvk only: Mesa's build-time OpenCL shader compilers (mesa_clc, vtn_bindgen2, the Intel precompiler) are built natively with LLVM
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends llvm-19-dev libclang-19-dev libclang-cpp19-dev libclc-19-dev \
    libllvmspirvlib-19-dev spirv-tools libdrm-dev zlib1g-dev libexpat1-dev libzstd-dev >/dev/null && rm -rf /var/lib/apt/lists/*
WORKDIR /w
DOCKERFILE
docker volume create gbos-swsr >/dev/null
docker run --rm --platform linux/amd64 -e KEEP_BUILD="${KEEP_BUILD:-0}" -e VK=$VK -e NAME=$NAME -e LIB=$LIB -v gbos-swsr:/w -v "$HERE":/h:ro -v "$OUT":/out gbos-radvbuild sh -ec '
  cd /w
  NDK=/w/android-ndk-r30
  if [ ! -d $NDK ]; then
    curl -fL --retry 5 -o ndk.zip https://dl.google.com/android/repository/android-ndk-r30-linux.zip
    echo "5107f898313790e449e87eee2183d9a20602dee9  ndk.zip" | sha1sum -c -
    unzip -q ndk.zip
  fi
  # AOSP headers (same pinned commits as tools/swiftshader-android/build.sh)
  mkdir -p aosp && cd aosp
  get() { n=$1; u=$2; s=$3; shift 3
    [ -d $n ] || { git init -q $n; git -C $n remote add origin $u; git -C $n config core.sparseCheckout true
      for p in "$@"; do echo "/$p/" >> $n/.git/info/sparse-checkout; done
      git -C $n fetch -q --depth 1 --filter=blob:none origin $s; git -C $n checkout -q FETCH_HEAD; }; }
  B=https://android.googlesource.com
  get libhardware $B/platform/hardware/libhardware 7e08958a6cbe2b02c9d80a66fba68fd8a864d73d include include_all
  get core $B/platform/system/core a3b721a32242006b59cb12bd62c9133632af3a2d libcutils/include libsync/include libsystem/include libutils/include liblog/include libvndksupport/include
  get native $B/platform/frameworks/native 4f463a6b1de9198963dc6aff74154a504ba3f8f6 libs/nativewindow/include libs/arect/include vulkan/include
  cd /w
  A=/w/aosp
  INC="$A/libhardware/include:$A/libhardware/include_all:$A/core/libcutils/include:$A/core/libsync/include:$A/core/libsystem/include:$A/core/libutils/include:$A/core/liblog/include:$A/core/libvndksupport/include:$A/native/libs/nativewindow/include:$A/native/libs/arect/include:$A/native/vulkan/include"
  export CPLUS_INCLUDE_PATH=$INC C_INCLUDE_PATH=$INC
  # Mesa and libdrm, pinned; refresh old checkouts in this persistent volume.
  # 26.2.5 lacks radv/android deferred swapchain binding (f7a95102, main only): it crashes in radv_BindImageMemory2
  MESA_TAG=b888682cba909c477f405e377cee881ca68e289d
  DRM_TAG=libdrm-2.4.133
  if [ -d mesa/.git ]; then
    git -C mesa remote get-url origin >/dev/null 2>&1 || git -C mesa remote add origin https://gitlab.freedesktop.org/mesa/mesa.git
    git -C mesa fetch -q --depth 1 origin $MESA_TAG
    git -C mesa checkout -q -f $MESA_TAG
    git -C mesa clean -fdx
  else
    rm -rf mesa
    git init -q mesa
    git -C mesa remote add origin https://gitlab.freedesktop.org/mesa/mesa.git
    git -C mesa fetch -q --depth 1 origin $MESA_TAG
    git -C mesa checkout -q -f FETCH_HEAD
  fi
  if [ -d drm/.git ]; then
    git -C drm fetch -q --depth 1 origin tag $DRM_TAG
    git -C drm checkout -q -f $DRM_TAG
    git -C drm clean -fdx
  else
    rm -rf drm
    git clone -q --depth 1 --branch $DRM_TAG https://gitlab.freedesktop.org/mesa/drm.git drm
  fi
  TC=$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin
  SDK=34
  cat > cross.txt <<EOF
[binaries]
ar = "$TC/llvm-ar"
c = ["$TC/x86_64-linux-android$SDK-clang", "-fno-exceptions", "-fno-unwind-tables", "-fno-asynchronous-unwind-tables"]
cpp = ["$TC/x86_64-linux-android$SDK-clang++", "-fno-exceptions", "-fno-unwind-tables", "-fno-asynchronous-unwind-tables", "-static-libstdc++"]
c_ld = "lld"
cpp_ld = "lld"
strip = "$TC/llvm-strip"
pkg-config = "pkgconf"
[host_machine]
system = "android"
cpu_family = "x86_64"
cpu = "x86_64"
endian = "little"
[properties]
needs_exe_wrapper = true
EOF
  # meson wants single quotes in machine files
  tr "\042" "\047" < cross.txt > cross.tmp && mv cross.tmp cross.txt
  # libdrm with amdgpu (static, so the HAL has no extra .so to ship)
  rm -rf /w/drm-b /w/sys; mkdir -p /w/sys
  meson setup drm-b drm --cross-file cross.txt --prefix=/w/sys --libdir=lib --default-library=static -Dintel=disabled -Dradeon=disabled -Damdgpu=enabled \
    -Dnouveau=disabled -Dvmwgfx=disabled -Dfreedreno=disabled -Dvc4=disabled -Detnaviv=disabled -Dexynos=disabled -Domap=disabled -Dtegra=disabled \
    -Dudev=false -Dcairo-tests=disabled -Dvalgrind=disabled -Dtests=false -Dman-pages=disabled -Dinstall-test-programs=false >/w/drm-setup.log 2>&1 || { tail -30 /w/drm-setup.log; exit 1; }
  ninja -C drm-b install >/w/drm-build.log 2>&1 || { tail -30 /w/drm-build.log; exit 1; }
  export PKG_CONFIG_PATH=/w/sys/lib/pkgconfig PKG_CONFIG_LIBDIR=/w/sys/lib/pkgconfig
  cd mesa
  python3 /h/patch_mesa.py $VK
  CLC_ARGS=
  if [ $VK = intel_hasvk ]; then
    # Intel drivers compile internal OpenCL shaders at build time: build those compilers for this machine first (no Android
    # headers or pkg-config sysroot in their environment), then the Android build uses them (-Dmesa-clc=system)
    HK=$MESA_TAG-host
    if [ ! -x /w/mesa-host/bin/mesa_clc ] || [ "$(cat /w/mesa-host.key 2>/dev/null)" != "$HK" ]; then
      rm -rf /w/mesa-host-b /w/mesa-host
      ( unset PKG_CONFIG_PATH PKG_CONFIG_LIBDIR CPLUS_INCLUDE_PATH C_INCLUDE_PATH
        meson setup /w/mesa-host-b . --prefix=/w/mesa-host --buildtype=release -Dmesa-clc=enabled -Dinstall-mesa-clc=true \
          -Dprecomp-compiler=enabled -Dinstall-precomp-compiler=true -Dvulkan-drivers=intel_hasvk -Dgallium-drivers= -Dplatforms= \
          -Dglx=disabled -Degl=disabled -Dgbm=disabled -Dopengl=false -Dgles1=disabled -Dgles2=disabled -Dllvm=enabled -Dshared-llvm=enabled \
          -Dvideo-codecs= -Dbuild-tests=false -Dtools= -Dvalgrind=disabled -Dlibunwind=disabled -Dlmsensors=disabled -Dzstd=disabled \
          -Dvulkan-layers= -Dintel-rt=disabled -Dgallium-rusticl=false -Dteflon=false -Dperfetto=false >/w/mesa-host-setup.log 2>&1 \
          || { tail -40 /w/mesa-host-setup.log; exit 1; }
        ninja -C /w/mesa-host-b install >/w/mesa-host-build.log 2>&1 || { tail -40 /w/mesa-host-build.log; exit 1; } )
      echo "$HK" > /w/mesa-host.key
    fi
    export PATH=/w/mesa-host/bin:$PATH
    CLC_ARGS="-Dmesa-clc=system -Dprecomp-compiler=system"
  fi
  MB=/w/mesa-b-$VK
  BUILD_KEY=$MESA_TAG-$DRM_TAG-$VK
  if [ ! -f $MB.key ] || [ "$(cat $MB.key)" != "$BUILD_KEY" ]; then
    rm -rf $MB
  fi
  [ "${KEEP_BUILD:-0}" = 1 ] || rm -rf $MB
  [ -d $MB ] || meson setup $MB . --cross-file /w/cross.txt --prefix=/w/mesa-out --buildtype=release -Db_ndebug=true -Dstrip=true \
    -Dc_args="-I/w/sys/include -I/w/sys/include/libdrm" -Dcpp_args="-I/w/sys/include -I/w/sys/include/libdrm" -Dplatforms=android -Dandroid-stub=true -Dplatform-sdk-version=$SDK -Dandroid-libbacktrace=disabled -Dcpp_rtti=false \
    -Dvulkan-drivers=$VK -Dgallium-drivers= -Dllvm=disabled -Dopengl=false -Dgles1=disabled -Dgles2=disabled -Degl=disabled -Dgbm=disabled -Dglx=disabled \
    -Dglvnd=disabled -Dvalgrind=disabled -Dlibunwind=disabled -Dlmsensors=disabled -Dshader-cache=enabled -Dbuild-tests=false -Dvulkan-layers= \
    -Dvideo-codecs= -Dgallium-va=disabled -Dxlib-lease=disabled -Dzstd=disabled -Dperfetto=false -Dmicrosoft-clc=disabled \
    -Dintel-rt=disabled -Dteflon=false -Dgallium-rusticl=false -Dtools= $CLC_ARGS >/w/mesa-setup.log 2>&1 || { tail -60 /w/mesa-setup.log; exit 1; }
  echo "$BUILD_KEY" > $MB.key
  ninja -C $MB -j"$(nproc)" >/w/mesa-build.log 2>&1 || { tail -60 /w/mesa-build.log; exit 1; }
  F=$(find $MB -name "$LIB" | head -n 1)
  $TC/llvm-strip --strip-unneeded -o /out/vulkan.$NAME.so "$F"
  ls -l /out/vulkan.$NAME.so; sha256sum /out/vulkan.$NAME.so
  $TC/llvm-readelf -d /out/vulkan.$NAME.so | grep NEEDED
'
