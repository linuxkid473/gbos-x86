#!/bin/sh
# Host test for the keyboard backlight in usb/hook.sh: gbos_kbd_backlight_idc on a fake sysfs with a Dell keyboard backlight
# LED, who drives the LED (gbos_kbd_backlight_mode, KBD_BACKLIGHT), and the hook block that binds the IDC.
#   tools/test_kbd_backlight.sh
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail() { echo "test_kbd_backlight: FAIL: $*" >&2; exit 1; }
log() { echo "$*" >> "$T/log"; }
for fn in gbos_kbd_backlight_idc gbos_kbd_backlight_owner gbos_kbd_backlight_mode gbos_kbd_backlight_noled; do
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

# Who drives the LED (issues 152, 156, 166). Without a light sensor Android writes 0 on every key press, so auto = firmware.
mode() { _kbm=; _kbw=; : > "$T/log"; gbos_kbd_backlight_mode "${1:-}"; }
unset KBD_BACKLIGHT GBOS_SENSOR_HAL_SELECTED || true
mode; [ "$_kbm" = firmware ] || fail "auto without a light sensor: $_kbm"
case $_kbw in auto:*"no light sensor"*) ;; *) fail "auto reason: $_kbw";; esac
GBOS_SENSOR_HAL_SELECTED=1; mode; [ "$_kbm" = android ] || fail "auto with the 7320 sensor HAL: $_kbm"
KBD_BACKLIGHT=firmware; mode; [ "$_kbm" = firmware ] && [ "$_kbw" = KBD_BACKLIGHT=firmware ] || fail "firmware forced: $_kbm $_kbw"
GBOS_SENSOR_HAL_SELECTED=0; KBD_BACKLIGHT=android; mode; [ "$_kbm" = android ] || fail "android forced: $_kbm"
KBD_BACKLIGHT=yes; mode; [ "$_kbm" = firmware ] || fail "junk value: $_kbm"
grep -q 'KBD_BACKLIGHT=yes unknown, using auto' "$T/log" || fail "junk value not logged"
KBD_BACKLIGHT=auto; mode; [ ! -s "$T/log" ] || fail "auto logged: $(cat "$T/log")"
# Chromebook with nested GOOG0004:00/GOOG0002:00/leds/chromeos::kbd_backlight: no firmware Fn-key control, so auto = android.
S5=$T/sys5; D5=/sys/devices/platform/GOOG0004:00/GOOG0002:00/leds/chromeos::kbd_backlight
mkdir -p "$S5$D5" "$S5/sys/class/leds"; echo 100 > "$S5$D5/max_brightness"
ln -s "$S5$D5" "$S5/sys/class/leds/chromeos::kbd_backlight"
unset KBD_BACKLIGHT GBOS_SENSOR_HAL_SELECTED || true
mode "$S5"; [ "$_kbm" = android ] || fail "auto with chromeos::kbd_backlight: $_kbm"
mode "$S"; [ "$_kbm" = firmware ] || fail "auto with dell::kbd_backlight changed: $_kbm"
KBD_BACKLIGHT=firmware; mode "$S5"; [ "$_kbm" = firmware ] || fail "firmware override on chromeos::kbd_backlight: $_kbm"

unset KBD_BACKLIGHT GBOS_SENSOR_HAL_SELECTED

# The IDC without the LED line keeps everything else.
gbos_kbd_backlight_noled "$T/src.idc" "$T/noled.idc" || fail "noled failed"
! grep -q additionalSysfsLedsNode "$T/noled.idc" || fail "noled: LED line kept"
[ "$(grep -vc additionalSysfsLedsNode "$T/src.idc")" = "$(wc -l < "$T/noled.idc" | tr -d ' ')" ] || fail "noled: other lines lost"

# The hook block itself, with the IDC in a temp dir and mount --bind as a copy (this host has no *::kbd_backlight LED
# and no Chromebook LED, which is the case that matters: the LED line goes, whatever the mode).
B=$T/block.sh
awk '/^_kbi=\/new\/vendor\/usr\/idc\/AT_Translated_Set_2_keyboard\.idc$/ { e=1 } e { print } e && /^fi$/ { exit }' "$ROOT/usb/hook.sh" \
  | sed -e "s#/new/vendor/usr/idc#$T/idc#" -e "s#^_kbo=/tmp/#_kbo=$T/#" > "$B"
[ -s "$B" ] || fail "hook block not found"
mount() { [ "$1" = --bind ] && cp "$2" "$3"; }
for m in auto android firmware; do
  rm -rf "$T/idc"; mkdir -p "$T/idc"; cp "$T/src.idc" "$T/idc/AT_Translated_Set_2_keyboard.idc"; : > "$T/log"
  KBD_BACKLIGHT=$m; . "$B"
  ! grep -q additionalSysfsLedsNode "$T/idc/AT_Translated_Set_2_keyboard.idc" || fail "block ($m): LED line kept"
  grep -q 'keyboard.builtIn = 1' "$T/idc/AT_Translated_Set_2_keyboard.idc" || fail "block ($m): IDC lost lines"
  grep -q 'hook: keyboard backlight: left to the firmware and its Fn keys' "$T/log" || fail "block ($m): log: $(cat "$T/log")"
done
grep -q 'KBD_BACKLIGHT=firmware' "$T/log" || fail "block: reason missing from the log"
# An IDC without an LED line (or a Googlebook whose LED exists) is left alone.
sed '/additionalSysfsLedsNode/d' "$T/src.idc" > "$T/idc/AT_Translated_Set_2_keyboard.idc"; cp "$T/idc/AT_Translated_Set_2_keyboard.idc" "$T/before.idc"
: > "$T/log"; KBD_BACKLIGHT=auto; . "$B"
grep -q "Google's IDC kept" "$T/log" && cmp -s "$T/before.idc" "$T/idc/AT_Translated_Set_2_keyboard.idc" || fail "block: IDC without an LED line touched"
unset KBD_BACKLIGHT
grep -q '^#KBD_BACKLIGHT=auto' "$ROOT/usb/gbos.cfg" && grep -q '^#@option KBD_BACKLIGHT' "$ROOT/usb/gbos.cfg" || fail "gbos.cfg entry"
echo KBD_BACKLIGHT_TEST_PASS
