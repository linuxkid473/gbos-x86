#!/bin/sh
# tools/make_gbos86_image.sh --model: an unknown model and a latitude-7320 image with missing parts stop before anything
# is built; the 7320-only parts are staged only for --model latitude-7320. Prints IMAGE_MODEL_TEST_PASS.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
B=$ROOT/tools/make_gbos86_image.sh
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1) unknown model
if sh "$B" --model foo "$T/out" > "$T/1" 2>&1; then fail "unknown model accepted"; fi
grep -q "unknown --model 'foo'" "$T/1" || fail "unknown model message"
[ ! -e "$T/out" ] || fail "unknown model created the output folder"

# 2) latitude-7320 with nothing available: every part is named, nothing built
mkdir -p "$T/usb"
if GBOS_USB_SOURCE="$T/usb" GBOS_SENSOR_PAYLOAD="$T/none.so" GBOS_IPU6HAL_PACK="$T/nopack" \
   sh "$B" --model latitude-7320 "$T/out" > "$T/2" 2>&1; then fail "7320 image built without its parts"; fi
for w in "rotation sensor HAL $T/none.so" "Intel IPU6 HAL $T/nopack/root.tgz" "kmod/intel-ipu6-psys.ko" \
         camera/ov5678_ccm.txt camera/ov5678_lsc.txt camera/ov8856_ccm.txt camera/ov8856_lsc.txt; do
  grep -qF "$w" "$T/2" || fail "missing part not reported: $w"
done
[ ! -e "$T/out" ] || fail "7320 preset check created the output folder"
# the GBOS_MODEL variable works like --model
if GBOS_MODEL=7320 GBOS_USB_SOURCE="$T/usb" GBOS_SENSOR_PAYLOAD="$T/none.so" GBOS_IPU6HAL_PACK="$T/nopack" \
   sh "$B" "$T/out" > "$T/3" 2>&1; then fail "GBOS_MODEL=7320 ignored"; fi
grep -q 'latitude-7320 image: missing parts' "$T/3" || fail "GBOS_MODEL alias"

# 3) wiring: 7320-only parts and settings sit behind the model check
grep -q '^  latitude-7320|latitude7320|7320)$' "$B" || fail "model case"
grep -q 'GBOS_IPU6_CAMERA_BRIDGE=1$' "$B" || fail "7320 implies the camera bridge"
grep -q '^L7320_CFG="CAMERA_LIBCAMERA=both CAMERA_IDLE_STOP=15 CAMERA_INTEL_HAL=both' "$B" || fail "7320 settings"
grep -q '^if \[ "$GBOS_MODEL" = latitude-7320 \]; then$' "$B" || fail "ipu6hal staging gated"
grep -q 'if \[ "$GBOS_MODEL" != latitude-7320 \]; then echo "   camera calibration: not included' "$B" || fail "calibration gated"
# the model settings come before GBOS_CFG_SET, so the caller's values still win
a=$(grep -n 'gbos_image_cfg_set "$G/gbos.cfg" $L7320_CFG' "$B" | cut -d: -f1)
b=$(grep -n 'gbos_image_cfg_set "$G/gbos.cfg" $GBOS_CFG_SET' "$B" | cut -d: -f1)
[ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] || fail "GBOS_CFG_SET must be applied after the model settings"
sh -n "$B" || fail "syntax"
echo IMAGE_MODEL_TEST_PASS
