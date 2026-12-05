#!/bin/sh
# Build the open thermal HAL for the gbOS86 stick: usb/gbos_thermal_hal (x86_64 Android, NDK, no AOSP tree).
# Runs in the gbos-android-build Docker image (this Mac's own JVM crashes, and the NDK is a Linux build).
# Needs: the NDK (thermal/fetch_ndk.sh puts it in ~/Android/ndk) and the Linux Android SDK in ~/Android/Sdk-linux
# (only its build-tools/35.0.0/aidl compiler is used).
set -eu
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(dirname "$HERE")
ANDROID=${GBOS_ANDROID_DIR:-$HOME/Android}
if [ "${GBOS_THERMAL_IN_DOCKER:-0}" != 1 ]; then
  [ -x "$ANDROID/ndk/android-ndk-r27d/toolchains/llvm/prebuilt/linux-x86_64/bin/clang" ] || { echo "NDK r27d missing: run thermal/fetch_ndk.sh" >&2; exit 1; }
  exec docker run --rm -e GBOS_THERMAL_IN_DOCKER=1 -v "$ANDROID:/android" -v "$ROOT:/work" gbos-android-build:latest sh /work/thermal/build.sh
fi

NDK=/android/ndk/android-ndk-r27d
BIN=$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin
AIDL=/android/Sdk-linux/build-tools/35.0.0/aidl
API=34
OUT=/work/thermal/out
rm -rf "$OUT"; mkdir -p "$OUT/gen/src" "$OUT/gen/include" "$OUT/obj"
cd /work/thermal

# AIDL (frozen version 3, the one the image's VINTF manifest declares) -> NDK-backend C++.
$AIDL --lang=ndk --structured --stability=vintf --version 3 --hash "$(cat aidl/frozen-v3.hash)" \
  -I aidl -o "$OUT/gen/src" -h "$OUT/gen/include" aidl/android/hardware/thermal/*.aidl

CXX="$BIN/x86_64-linux-android$API-clang++ -std=c++20 -O2 -fPIE -fvisibility=hidden -fno-rtti"
for f in "$OUT"/gen/src/android/hardware/thermal/*.cpp; do
  $CXX -I"$OUT/gen/include" -c "$f" -o "$OUT/obj/gen_$(basename "$f" .cpp).o"
done
# Our own code gets the strict flags.
for f in zones thermal_hal; do
  $CXX -Wall -Wextra -Werror -I"$OUT/gen/include" -I. -c "$f.cpp" -o "$OUT/obj/$f.o"
done
$CXX -pie -static-libstdc++ -Wl,-z,now -Wl,--no-undefined -o "$OUT/gbos_thermal_hal" "$OUT"/obj/*.o -lbinder_ndk -llog
# Test client for qemu_test.sh (not shipped): calls the service over Binder and prints what it answers.
$CXX -Wall -Wextra -Werror -I"$OUT/gen/include" -I. -c test_client.cpp -o "$OUT/test_client.o"
$CXX -pie -static-libstdc++ -Wl,-z,now -o "$OUT/thermal_test_client" "$OUT/test_client.o" \
  $(ls "$OUT"/obj/gen_*.o) -lbinder_ndk -llog
$BIN/x86_64-linux-android$API-clang -O2 -fPIE -pie -Wall -Wextra -Werror test_props.c -o "$OUT/thermal_test_props"
$BIN/llvm-strip --strip-unneeded "$OUT/gbos_thermal_hal"
cp "$OUT/gbos_thermal_hal" /work/usb/gbos_thermal_hal
$BIN/llvm-readelf -d /work/usb/gbos_thermal_hal | grep -E 'NEEDED|FLAGS'
ls -l /work/usb/gbos_thermal_hal
