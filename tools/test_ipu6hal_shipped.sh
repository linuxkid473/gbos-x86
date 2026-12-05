#!/bin/sh
# The Intel HAL wrapper and feeder that update sets carry (usb/installer/ipu6hal/, HANDOFF.md 2026-12-01):
# the committed copies match their sources, the feeder is the low-light build with no local paths, and the
# launcher (ipu6-camera-bridge.sh) uses them only next to a pack that has root.tgz.
#   sh tools/test_ipu6hal_shipped.sh        Prints IPU6HAL_SHIPPED_TEST_PASS.
set -u
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$HERE/..
S=$ROOT/usb/installer/ipu6hal
T=$(mktemp -d "${TMPDIR:-/tmp}/ipu6ship.XXXXXX"); trap 'rm -rf "$T"' EXIT
fails=0; n=0
ok()  { n=$((n+1)); echo "ok   $1"; }
bad() { n=$((n+1)); fails=$((fails+1)); echo "FAIL $1"; }

cmp -s "$S/ipu6hal-camera.sh" "$ROOT/tools/ipu6hal/ipu6hal-camera.sh" && ok "shipped wrapper = tools/ipu6hal/ipu6hal-camera.sh" \
  || bad "shipped wrapper differs from tools/ipu6hal/ipu6hal-camera.sh (run tools/ipu6hal/build_pack.sh or copy it)"
[ -s "$S/ipu6hal_feeder" ] && head -c 4 "$S/ipu6hal_feeder" | grep -q 'ELF' && ok "shipped feeder is an ELF binary" || bad "no shipped feeder"
grep -aq -- "--lowlight" "$S/ipu6hal_feeder" && grep -aq "low light: ISO" "$S/ipu6hal_feeder" \
  && ok "shipped feeder has --lowlight" || bad "shipped feeder predates --lowlight (rebuild: tools/ipu6hal/build_pack.sh)"
grep -aq -e "$HOME" -e "/home/" "$S/ipu6hal_feeder" && bad "shipped feeder holds a local path" || ok "no local paths in the feeder"
for f in root.tgz '*.aiqb' '*.ko'; do
  ls $S/$f >/dev/null 2>&1 && bad "$f in usb/installer/ipu6hal (proprietary / pack-only)" || ok "no $f shipped"
done
grep -q '^for d in .*installer' "$ROOT/tools/deploy_stick.sh" 2>/dev/null || grep -q 'installer' "$ROOT/usb/install.sh" \
  && ok "installer/ is shipped (install.sh DIRS)" || bad "installer/ not in the shipped folders"

# The launcher's choice, from its marked block.
block=$(awk '/^# --- Intel HAL cameras/ { on = 1; next } /^# --- end of Intel HAL cameras/ { exit } on { print }' \
  "$ROOT/usb/installer/bin/ipu6-camera-bridge.sh")
[ -n "$block" ] || { echo "FAIL: Intel HAL block not found"; exit 1; }
pick() { # PACK_HAS_ROOT SHIPPED_HAS_WRAPPER -> "INTEL_HAL|GBOS_IPU6HAL_PACK"
  rm -rf "$T/pack" "$T/ship"; mkdir -p "$T/pack" "$T/ship"
  printf '#!/bin/sh\n' > "$T/pack/ipu6hal-camera.sh"; chmod +x "$T/pack/ipu6hal-camera.sh"
  [ "$1" = 1 ] && echo x > "$T/pack/root.tgz"
  [ "$2" = 1 ] && printf '#!/bin/sh\n' > "$T/ship/ipu6hal-camera.sh"
  ( unset GBOS_IPU6HAL_PACK; cfg() { echo both; }; LC_FRONT=1 LC_REAR=1
    GBOS_IPU6HAL_DIR=$T/pack GBOS_IPU6HAL_SHIPPED=$T/ship
    eval "$block" >/dev/null 2>&1; echo "${INTEL_HAL#$T/}|${GBOS_IPU6HAL_PACK:+${GBOS_IPU6HAL_PACK#$T/}}" )
}
[ "$(pick 1 1)" = "ship/ipu6hal-camera.sh|pack" ] && ok "pack + shipped wrapper: shipped wrapper, pack for root.tgz" || bad "pick 1 1: $(pick 1 1)"
[ "$(pick 1 0)" = "pack/ipu6hal-camera.sh|" ] && ok "no shipped wrapper: the pack's own" || bad "pick 1 0: $(pick 1 0)"
[ "$(pick 0 1)" = "pack/ipu6hal-camera.sh|" ] && ok "shipped wrapper but no root.tgz: not used" || bad "pick 0 1: $(pick 0 1)"

# The wrapper's settings: low-light default on the front only; off and malformed values give none.
w=$ROOT/tools/ipu6hal/ipu6hal-camera.sh
grep -q 'ov5675) LKEY=CAMERA_INTEL_LOWLIGHT_FRONT LDEF=150,800,50' "$w" && grep -q 'LKEY=CAMERA_INTEL_LOWLIGHT_REAR LDEF= ' "$w" \
  && ok "low-light default: front 150,800,50, rear none" || bad "low-light defaults"
grep -q 'D=${GBOS_IPU6HAL_PACK:-$(dirname "$0")}' "$w" && ok "wrapper takes the pack from GBOS_IPU6HAL_PACK" || bad "wrapper pack variable"

echo "$n checks, $fails failed"
[ $fails = 0 ] && echo IPU6HAL_SHIPPED_TEST_PASS || exit 1
