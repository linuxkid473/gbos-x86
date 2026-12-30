#!/bin/sh
# Shell unit test of the ARM native-bridge choice in usb/hook.sh (NATIVE_BRIDGE=auto|houdini|ndk), on a fake /new tree.
#   sh tools/test_native_bridge.sh
# Pulls the block between "# --- native bridge" and "# --- end native bridge ---" out of hook.sh, so what is tested is what boots.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/nbridge.XXXXXX"); trap 'rm -rf "$T"' EXIT
sed -n '/^# --- native bridge/,/^# --- end native bridge ---/p' "$HERE/../usb/hook.sh" > "$T/block.sh"
[ -s "$T/block.sh" ] || { echo "FAIL: marker block not found in hook.sh"; exit 1; }
fails=0
log() { echo "$*" >> "$T/log"; }
# mount --bind SRC DST: copy instead; mount -t tmpfs ... DST: ensure directory; mount -t overlay ...: no-op
mount() {
  if [ "$1" = --bind ]; then
    cp "$2" "$3"
  elif [ "$1" = -t ] && [ "$2" = tmpfs ]; then
    mkdir -p "$6"
  elif [ "$1" = -t ] && [ "$2" = overlay ]; then
    return 0
  else
    return 1
  fi
}
TMPDIR=$T/tmp; mkdir -p "$TMPDIR"
. "$T/block.sh"

# $1 = cpu vendor, $2 = prop value in system/build.prop, $3 = libs present (space separated)
mk() {
  rm -rf "$T/new" "$T/log"; mkdir -p "$T/new/system/lib64" "$T/new/vendor"
  echo "vendor_id	: $1" > "$T/cpuinfo"; CPUINFO=$T/cpuinfo
  printf 'ro.foo=1\nro.dalvik.vm.native.bridge=%s\nro.bar=2\n' "$2" > "$T/new/system/build.prop"
  for l in $3; do : > "$T/new/system/lib64/$l"; done
}
check() { if eval "$2"; then echo "ok - $1"; else echo "FAIL: $1"; sed 's/^/  log: /' "$T/log" 2>/dev/null; fails=$((fails+1)); fi; }
prop() { grep '^ro.dalvik.vm.native.bridge=' "$T/new/system/build.prop" | cut -d= -f2; }
both="libhoudini.so libndk_translation.so"

unset NATIVE_BRIDGE
mk GenuineIntel libhoudini.so "$both"; gbos_native_bridge_apply "$T/new"
check "auto on Intel keeps Houdini" '[ "$(prop)" = libhoudini.so ]'
mk AuthenticAMD libhoudini.so "$both"; gbos_native_bridge_apply "$T/new"
check "auto on AMD switches to Berberis" '[ "$(prop)" = libndk_translation.so ] && grep -q "switched to libndk_translation.so in /system/build.prop" "$T/log"'
check "other prop lines are kept" 'grep -q "^ro.foo=1$" "$T/new/system/build.prop" && grep -q "^ro.bar=2$" "$T/new/system/build.prop"'
NATIVE_BRIDGE=ndk
mk GenuineIntel libhoudini.so "$both"; gbos_native_bridge_apply "$T/new"
check "NATIVE_BRIDGE=ndk on Intel switches to Berberis" '[ "$(prop)" = libndk_translation.so ]'
NATIVE_BRIDGE=houdini
mk AuthenticAMD libhoudini.so "$both"; gbos_native_bridge_apply "$T/new"
check "NATIVE_BRIDGE=houdini on AMD keeps Houdini" '[ "$(prop)" = libhoudini.so ]'
mk GenuineIntel libndk_translation.so "$both"; gbos_native_bridge_apply "$T/new"
check "NATIVE_BRIDGE=houdini switches an image whose default is Berberis" '[ "$(prop)" = libhoudini.so ]'
NATIVE_BRIDGE=ndk
mk AuthenticAMD libhoudini.so libhoudini.so; gbos_native_bridge_apply "$T/new"
check "a missing library is never switched to" '[ "$(prop)" = libhoudini.so ] && grep -q "not in this image" "$T/log"'
NATIVE_BRIDGE=bogus
mk AuthenticAMD libhoudini.so "$both"; gbos_native_bridge_apply "$T/new"
check "an unknown value acts as auto" '[ "$(prop)" = libndk_translation.so ]'

# berberis17 cpuinfo expansion
printf 'processor\t: 0\nFeatures\t: fp asimd\n\nprocessor\t: 1\nFeatures\t: fp asimd\n' > "$T/ci.tpl"
printf '0-3,6-7\n' > "$T/ci.present"
gbos_berberis17_cpuinfo "$T/ci.tpl" "$T/ci.present" "$T/ci.out"
check "cpuinfo expands range list 0-3,6-7 to 6 CPUs" '[ "$(grep -c "^processor" "$T/ci.out")" = 6 ] && grep -q "^processor	: 7$" "$T/ci.out" && ! grep -q "^processor	: 4$" "$T/ci.out"'

# berberis17 overlay with fake bundle
mkdir -p "$T/b17src/lib64" "$T/b17src/lib64_arm64" "$T/b17src/bin_arm64" "$T/b17src/bin" "$T/b17src/etc" "$T/g"
printf 'NEW_NDK' > "$T/b17src/lib64/libndk_translation.so"
printf 'NEW_EXEC' > "$T/b17src/lib64/libberberis_exec_region.so"
printf 'NEW_ARM64_SO' > "$T/b17src/lib64_arm64/libc.so"
printf 'NEW_APP' > "$T/b17src/bin_arm64/app_process64"
printf 'NEW_LINK' > "$T/b17src/bin_arm64/linker64"
printf 'NEW_RUNNER' > "$T/b17src/bin/ndk_translation_program_runner_binfmt_misc_arm64"
cp "$T/ci.tpl" "$T/b17src/etc/cpuinfo.arm64.txt"
tar -czf "$T/g/berberis17.tar.gz" -C "$T/b17src" .

G="$T/g"
CPU_PRESENT="$T/ci.present"
NATIVE_BRIDGE=ndk
mk GenuineIntel libhoudini.so "$both"
printf 'ro.berberis.version=15.0.0\nro.ndk_translation.version=15.0.0\n' >> "$T/new/system/build.prop"
mkdir -p "$T/new/system/lib64/berberis/arm64" "$T/new/system/bin" "$T/new/system/etc/berberis"
: > "$T/new/system/lib64/libberberis_exec_region.so"
: > "$T/new/system/etc/berberis/cpuinfo.arm64.txt"
rm -rf "$TMPDIR/berberis17"
gbos_native_bridge_apply "$T/new"
check "berberis17 sets ndk props and flags" '[ "$(prop)" = libndk_translation.so ] && grep -q "^ro.berberis.version=16.0.0$" "$T/new/system/build.prop" && grep -q "^ro.ndk_translation.version=16.0.0$" "$T/new/system/build.prop" && grep -q "^ro.berberis.flags=accurate-sigsegv$" "$T/new/system/build.prop"'
check "berberis17 binds host libs" '[ "$(cat "$T/new/system/lib64/libndk_translation.so")" = NEW_NDK ] && [ "$(cat "$T/new/system/lib64/libberberis_exec_region.so")" = NEW_EXEC ]'
check "berberis17 populates arm64 libs" '[ "$(cat "$T/new/system/lib64/berberis/arm64/libc.so")" = NEW_ARM64_SO ]'
check "berberis17 writes expanded cpuinfo" '[ "$(grep -c "^processor" "$T/new/system/etc/berberis/cpuinfo.arm64.txt")" = 6 ]'
check "berberis17 mounts /system/bin overlay" 'grep -q "mounted /system/bin overlay" "$T/log"'

[ "$fails" = 0 ] && echo NATIVE_BRIDGE_TEST_PASS || { echo "$fails check(s) failed"; exit 1; }
