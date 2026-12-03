#!/bin/sh
# Host test for gbos_kbd_backlight_idc in usb/hook.sh: a fake sysfs with a Dell keyboard backlight LED.
#   tools/test_kbd_backlight.sh
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail() { echo "test_kbd_backlight: FAIL: $*" >&2; exit 1; }
for fn in gbos_kbd_backlight_idc gbos_kbd_backlight_owner; do
  awk -v fn="$fn" '$0 ~ "^" fn "\\(\\)" { emit=1 } emit { print } emit && /^}/ { exit }' "$ROOT/usb/hook.sh" > "$T/$fn.sh"
  [ -s "$T/$fn.sh" ] || fail "$fn not found in hook.sh"
  cat "$T/$fn.sh" >> "$T/f.sh"
done
. "$T/f.sh"

# Google's file as it is in the image.
cat > "$T/src.idc" <<'EOF'
# The internal keyboard backlight is exposed at this path.
device.additionalSysfsLedsNode = /sys/devices/platform/GOOG0002:00/leds/chromeos::kbd_backlight
keyboard.builtIn = 1
keyboard.backlight.brightnessLevels = 0,6,12,18,24,30,36,42,48,54
EOF

S=$T/sys1; D=/sys/devices/platform/dell-laptop/leds/dell::kbd_backlight
mkdir -p "$S$D" "$S/sys/class/leds" "$S/sys/devices/platform/input/leds/input4::capslock"
echo 2 > "$S$D/max_brightness"
ln -s "$S$D" "$S/sys/class/leds/dell::kbd_backlight"
ln -s "$S/sys/devices/platform/input/leds/input4::capslock" "$S/sys/class/leds/input4::capslock"
out=$(gbos_kbd_backlight_idc "$T/src.idc" "$T/out.idc" "$S") || fail "no IDC written for a Dell LED"
[ "$out" = "$D 2" ] || fail "printed '$out'"
grep -qx "device.additionalSysfsLedsNode = $D" "$T/out.idc" || fail "LED path not replaced"
grep -qx 'keyboard.backlight.brightnessLevels = 0,128,255' "$T/out.idc" || fail "levels: $(grep brightnessLevels "$T/out.idc")"
grep -qx 'keyboard.builtIn = 1' "$T/out.idc" || fail "other lines lost"
# Each level, scaled the way Android's PeripheralController does (v * max / 255), lands on its own LED level.
for m in 1 2 3 5 10 100 255; do
  echo "$m" > "$S$D/max_brightness"
  gbos_kbd_backlight_idc "$T/src.idc" "$T/out.idc" "$S" > /dev/null || fail "max $m"
  lv=$(sed -n 's/^keyboard\.backlight\.brightnessLevels = //p' "$T/out.idc")
  k=0
  for v in $(echo "$lv" | tr ',' ' '); do
    [ $((v * m / 255)) = "$k" ] || [ "$k" -gt 20 ] || fail "max $m: level $k = $v scales to $((v * m / 255))"
    [ "$v" -le 255 ] || fail "max $m: $v > 255"
    k=$((k + 1))
  done
done

# A Googlebook (Google's LED exists): file kept.
S2=$T/sys2; mkdir -p "$S2/sys/devices/platform/GOOG0002:00/leds/chromeos::kbd_backlight"
! gbos_kbd_backlight_idc "$T/src.idc" "$T/out2.idc" "$S2" >/dev/null || fail "replaced Google's IDC on a Googlebook"
# No backlight LED at all: file kept.
S3=$T/sys3; mkdir -p "$S3/sys/class/leds"
! gbos_kbd_backlight_idc "$T/src.idc" "$T/out3.idc" "$S3" >/dev/null || fail "wrote an IDC without an LED"
# max_brightness 0 / unreadable: skipped.
S4=$T/sys4; mkdir -p "$S4$D" "$S4/sys/class/leds"; echo 0 > "$S4$D/max_brightness"; ln -s "$S4$D" "$S4/sys/class/leds/dell::kbd_backlight"
! gbos_kbd_backlight_idc "$T/src.idc" "$T/out4.idc" "$S4" >/dev/null || fail "used an LED with max_brightness 0"
# brightness handed to system (uid/gid 1000), mode 0664; a missing LED fails.
echo 0 > "$S$D/brightness"; chmod 0644 "$S$D/brightness"
if [ "$(id -u)" = 0 ] || [ "$(id -u)" = 1000 ]; then
  gbos_kbd_backlight_owner "$D" "$S" || fail "owner: returned failure"
  [ "$(stat -c '%u:%g %a' "$S$D/brightness")" = "1000:1000 664" ] || fail "owner: $(stat -c '%u:%g %a' "$S$D/brightness")"
else
  echo "test_kbd_backlight: owner check skipped (needs uid 0 or 1000)"
fi
! gbos_kbd_backlight_owner /sys/devices/none "$S" 2>/dev/null || fail "owner: succeeded without an LED"
echo KBD_BACKLIGHT_TEST_PASS
