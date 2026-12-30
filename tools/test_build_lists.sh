#!/bin/sh
# Every file and folder usb/install.sh puts on an internal disk must also be put there, or on the stick, by the
# other three copies: tools/make_gbos86_image.sh (build.sh's USB image), tools/install_dualboot.sh (build.sh
# --dualboot) and tools/deploy_stick.sh (quick stick updates). A file added to one list only was how camera/ and
# thermal/ went missing on installs (2026-11-19).
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
# install.sh's lists, as it builds them (FILES, gbos_fp, DIRS and the optional folders), on a fake stick with everything.
G=$T/gbos; mkdir -p "$G"
for d in sensors camera thermal display apps ipu6hal ipu7hal localai; do mkdir -p "$G/$d"; done
: > "$G/gbos_fp"; : > "$G/gbos_thermal_hal"
sed -n '/^FILES="/,/^for d in \$DIRS; do \[ -d/p' "$ROOT/usb/install.sh" | grep -v -e '^for d in \$DIRS' -e '^for f in \$FILES' > "$T/lists.sh"
FILES=; DIRS=; . "$T/lists.sh"
[ -n "$FILES" ] && [ -n "$DIRS" ] || { echo "FAIL: could not read FILES/DIRS from usb/install.sh"; exit 1; }
# Items each tool gets elsewhere: super.img/super.layout are built separately by make_gbos86_image.sh and
# install_dualboot.sh; deploy_stick.sh never copies the big items (super.img, bootdisk.img, firmware/) and replaces
# modules/ by build id; sensors/ comes from the experimental sensor payload (image_payload.sh stage).
# ipu6hal/ is never in usb/: make_gbos86_image.sh --model latitude-7320 builds it from the IPU6 HAL pack (build/ipu6hal-pack).
skip() { case " $2 " in *" $1 "*) return 0;; esac; return 1; }
fail=0
check() { # tool, items it gets elsewhere
  tool=$1; elsewhere=$2
  for i in $FILES $DIRS; do
    skip "$i" "$elsewhere" && continue
    grep -Eq "(^|[ \"/])$i([ \";/]|$)" "$ROOT/$tool" || { echo "FAIL: $tool does not copy $i (usb/install.sh does)"; fail=1; }
  done
}
# Everything hook.sh runs or reads from /postinstall/gbos/ must be in those lists (optimize.sh was in none: its
# gbos_optimize service exited 127 on every boot, 2026-11-25). logs/ is made at boot.
for i in $(grep -o '/postinstall/gbos/[A-Za-z0-9_.-]*' "$ROOT/usb/hook.sh" | sed 's#.*/##' | sort -u); do
  [ "$i" = logs ] && continue
  case " $FILES $DIRS " in *" $i "*) ;; *) echo "FAIL: hook.sh uses /postinstall/gbos/$i but usb/install.sh does not copy it"; fail=1;; esac
done
check tools/make_gbos86_image.sh "super.img super.layout sensors ipu6hal"
check tools/install_dualboot.sh "super.img super.layout"
check tools/deploy_stick.sh "super.img super.layout bootdisk.img firmware modules sensors ipu6hal"
# build.sh must build what the stick runs on the Latitude 7320: cameras on and the sensor sub-HAL from the prepared
# inputs when present (usb/gbos.cfg keeps CAMERA_BRIDGE=0 on purpose), for the USB image and the dual-boot install.
grep -q 'GBOS_IPU6_CAMERA_BRIDGE=${GBOS_IPU6_CAMERA_BRIDGE:-1}' "$ROOT/build.sh" || { echo "FAIL: build.sh does not turn the cameras on by default"; fail=1; }
grep -q 'build/sensor-hal-inputs/INPUTS' "$ROOT/build.sh" || { echo "FAIL: build.sh does not use the prepared sensor inputs"; fail=1; }
grep -q 'GBOS_IPU6_CAMERA_BRIDGE="$GBOS_IPU6_CAMERA_BRIDGE" GBOS_OPEN_ALPHA_CFG="$OPEN_ALPHA_CFG" GBOS_SENSOR_PAYLOAD="$SENSOR_PAYLOAD" sh tools/install_dualboot.sh' "$ROOT/build.sh" || { echo "FAIL: build.sh --dualboot drops the camera/sensor settings"; fail=1; }
grep -q 'image_payload.sh" stage "$GBOS_SENSOR_PAYLOAD"' "$ROOT/tools/install_dualboot.sh" || { echo "FAIL: install_dualboot.sh does not stage the sensor sub-HAL"; fail=1; }
grep -q 'CAMERA_BRIDGE=1' "$ROOT/tools/install_dualboot.sh" || { echo "FAIL: install_dualboot.sh cannot turn the cameras on"; fail=1; }
grep -q '"$U/camera"' "$ROOT/tools/make_gbos86_image.sh" || { echo "FAIL: make_gbos86_image.sh does not include usb/camera/"; fail=1; }
# GBOS_CFG_SET: per-image gbos.cfg settings, validated, applied to the staged copy only.
sed -n '/^gbos_image_cfg_set() {/,/^}/p' "$ROOT/tools/make_gbos86_image.sh" > "$T/cfgset.sh"
[ -s "$T/cfgset.sh" ] || { echo "FAIL: gbos_image_cfg_set missing from make_gbos86_image.sh"; fail=1; }
printf 'MODE=ask\nDEBUG_LOGS=0\nCAMERA_LIBCAMERA=0\n' > "$T/img.cfg"
( . "$T/cfgset.sh"; gbos_image_cfg_set "$T/img.cfg" CAMERA_LIBCAMERA=both DEBUG_LOGS=1 CAMERA_SIZE=1920x1080 ) >/dev/null 2>&1 || { echo "FAIL: gbos_image_cfg_set rejected valid settings"; fail=1; }
grep -qx 'CAMERA_LIBCAMERA=both' "$T/img.cfg" && grep -qx 'DEBUG_LOGS=1' "$T/img.cfg" && grep -qx 'CAMERA_SIZE=1920x1080' "$T/img.cfg" && grep -qx 'MODE=ask' "$T/img.cfg" ||
  { echo "FAIL: gbos_image_cfg_set did not apply the settings"; fail=1; }
[ "$(grep -c '^CAMERA_LIBCAMERA=' "$T/img.cfg")" = 1 ] || { echo "FAIL: gbos_image_cfg_set duplicated a key"; fail=1; }
for bad in 'lower=1' 'NOVALUE' 'MODE=a;b' 'MODE=$(x)' 'MODE=a/b'; do
  ( . "$T/cfgset.sh"; gbos_image_cfg_set "$T/img.cfg" "$bad" ) >/dev/null 2>&1 && { echo "FAIL: gbos_image_cfg_set accepted '$bad'"; fail=1; }
done
grep -q 'gbos_image_cfg_set "$G/gbos.cfg" $GBOS_CFG_SET' "$ROOT/tools/make_gbos86_image.sh" || { echo "FAIL: make_gbos86_image.sh does not apply GBOS_CFG_SET"; fail=1; }
# Open-Source Reimplementation (Alpha): on by default, --no-open-source-alpha opts out; one key list shared by the image and the dual-boot installer.
grep -q -- '--open-source-alpha' "$ROOT/build.sh" && grep -q 'GBOS_OPEN_SOURCE_ALPHA' "$ROOT/build.sh" || { echo "FAIL: build.sh has no Open-Source (Alpha) option"; fail=1; }
grep -q '^OPEN_ALPHA=${GBOS_OPEN_SOURCE_ALPHA:-}$' "$ROOT/build.sh" || { echo "FAIL: build.sh does not default the Alpha option to undecided"; fail=1; }
grep -q '^OPEN_ALPHA_CFG="THERMAL_HAL=0"$' "$ROOT/build.sh" && grep -q '\[ "$OPEN_ALPHA" = 1 \] && OPEN_ALPHA_CFG="THERMAL_HAL=1"' "$ROOT/build.sh" || { echo "FAIL: Alpha option no longer maps on->THERMAL_HAL=1, off->THERMAL_HAL=0"; fail=1; }
grep -q 'GBOS_OPEN_ALPHA_CFG="$OPEN_ALPHA_CFG" GBOS_SENSOR_PAYLOAD="$SENSOR_PAYLOAD" sh tools/make_gbos86_image.sh' "$ROOT/build.sh" || { echo "FAIL: build.sh does not pass the Alpha keys to the image build"; fail=1; }
grep -q 'gbos_image_cfg_set "$G/gbos.cfg" $GBOS_OPEN_ALPHA_CFG' "$ROOT/tools/make_gbos86_image.sh" || { echo "FAIL: make_gbos86_image.sh does not apply the Alpha keys"; fail=1; }
grep -q 'GBOS_OPEN_ALPHA_CFG' "$ROOT/tools/install_dualboot.sh" || { echo "FAIL: install_dualboot.sh does not apply the Alpha keys"; fail=1; }
grep -q '^THERMAL_HAL=1$' "$ROOT/usb/gbos.cfg" || { echo "FAIL: usb/gbos.cfg must default to THERMAL_HAL=1 (the open thermal HAL is the default)"; fail=1; }
grep -q '^THM_SHA\|THM_SHA=ddcd720f30f7838aaf5f532a2c15ac2463f4e7218825defe180d2174a9721f50' "$ROOT/build.sh" && grep -q 'releases/download/thermal-r1' "$ROOT/build.sh" || { echo "FAIL: build.sh does not pin the prebuilt thermal HAL (release thermal-r1)"; fail=1; }
# the image-only setting really flips the key in a staged copy and leaves the source alone
cp "$ROOT/usb/gbos.cfg" "$T/alpha.cfg"
( . "$T/cfgset.sh"; gbos_image_cfg_set "$T/alpha.cfg" THERMAL_HAL=0 ) >/dev/null 2>&1 && grep -qx 'THERMAL_HAL=0' "$T/alpha.cfg" && grep -qx 'THERMAL_HAL=1' "$ROOT/usb/gbos.cfg" ||
  { echo "FAIL: THERMAL_HAL=0 cannot be set per image"; fail=1; }
# on by default: --dry-run without a flag says on, --no-open-source-alpha says off
( cd "$ROOT" && ./build.sh --dry-run --standard 2>&1 | grep -q 'Alpha): on (THERMAL_HAL=1' ) || { echo "FAIL: build.sh --dry-run does not say the Alpha option is on by default"; fail=1; }
( cd "$ROOT" && ./build.sh --dry-run --standard --no-open-source-alpha 2>&1 | grep -q 'Alpha): off (THERMAL_HAL=0' ) || { echo "FAIL: build.sh --no-open-source-alpha is not shown as off"; fail=1; }
[ $fail = 0 ] && echo "test_build_lists: PASS"
exit $fail
