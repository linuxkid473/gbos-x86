#!/bin/sh
# Build Intel's IPU6 camera HAL (libcamhal, Tiger Lake "ipu6" only) inside gbos-ipu6hal.
# Mounts: /src = build/intel (ipu6-camera-hal, ipu6-camera-bins checkouts), /out = build/intel/out.
# Intel's closed -ipu6 libraries go to /opt/ipu6 (pkg-config prefixes rewritten); libcamhal and the
# config files are installed to /out/prefix (CMAKE_INSTALL_PREFIX).
set -eu
B=/src/ipu6-camera-bins
P=/opt/ipu6
mkdir -p $P/lib/pkgconfig $P/include
cp -a $B/lib/*.so.* $B/lib/*.a $P/lib/
for l in $P/lib/lib*.so.*; do ln -sf "$(basename "$l")" "${l%.*}"; done
# ...and the unsuffixed names the single-platform link uses (-lia_aiq -> libia_aiq-ipu6.so.0).
for l in $P/lib/lib*-ipu6.so.0; do ln -sf "$(basename "$l")" "$P/lib/$(basename "$l" -ipu6.so.0).so"; done
for l in $P/lib/lib*-ipu6.a; do ln -sf "$(basename "$l")" "$P/lib/$(basename "$l" -ipu6.a).a"; done
cp -a $B/include/* $P/include/
for pc in $B/lib/pkgconfig/*ipu6.pc; do
	sed -e "s|^prefix=.*|prefix=$P|" "$pc" > $P/lib/pkgconfig/"$(basename "$pc")"
done
# A single IPU_VERSIONS entry builds without the -ipu6 suffix: also provide the plain names.
for pc in $P/lib/pkgconfig/*-ipu6.pc; do cp "$pc" "${pc%-ipu6.pc}.pc"; done
export PKG_CONFIG_PATH=$P/lib/pkgconfig
rm -rf /out/build /out/hal-src && cp -a /src/ipu6-camera-hal /out/hal-src && mkdir -p /out/build && cd /out/build
cmake -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/out/prefix -DCMAKE_INSTALL_LIBDIR=lib \
	-DIPU_VERSIONS=ipu6 -DUSE_PG_LITE_PIPE=ON /out/hal-src > /out/cmake.log 2>&1 || { tail -30 /out/cmake.log; exit 1; }
make -j"${JOBS:-8}" > /out/make.log 2>&1 || { grep -E "error|Error" /out/make.log | head -30; exit 1; }
make install > /out/install.log 2>&1
ls -la /out/prefix/lib
