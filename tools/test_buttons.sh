#!/bin/sh
# Shell unit test of the Latitude 7320 side-button pieces (HANDOFF.md 2026-12-02), against fake sysfs trees and a fake getevent
# (no root, nothing touches the machine):
#   gbos_button_array_opts (usb/hwdetect.sh)   intel_hid enable_5_button_array=1 only with BUTTON_ARRAY=1, on the Latitude 7320 Detachable only
#   gbos_volkeys_load      (usb/hwdetect.sh)   insmod gbos/kmod/gbos-volkeys.ko on the 7320 only (VOLUME_KEYS=0 = off)
#   gbos_keylog            (usb/hwdetect.sh)   keys.txt: button devices' events + power/volume/mute keys, never other keys
#   gbos_power_button_cmd  (usb/hook.sh)       POWER_BUTTON -> Settings.Global power_button_short_press
# plus the gbos.rc wiring. Prints BUTTONS_TEST_PASS.
#   sh tools/test_buttons.sh        (also: busybox sh tools/test_buttons.sh)
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
U=$HERE/../usb
T=$(mktemp -d "${TMPDIR:-/tmp}/buttons.XXXXXX"); trap 'rm -rf "$T"' EXIT
fails=0; n=0
ok()  { n=$((n+1)); echo "ok   $1"; }
bad() { n=$((n+1)); fails=$((fails+1)); echo "FAIL $1"; }
log() { echo "$*" >> "$T/log"; }

# ---------------------------------------------------------------- gbos_button_array_opts
. "$U/hwdetect.sh"
log() { echo "$*" >> "$T/log"; }
GBOS_SYSFS_ROOT=$T/sys; export GBOS_SYSFS_ROOT
mkdir -p "$T/sys/class/dmi/id"
echo 'Dell Inc.' > "$T/sys/class/dmi/id/sys_vendor"
echo 'Latitude 7320 Detachable' > "$T/sys/class/dmi/id/product_name"
MODOPTS=
[ -z "$(gbos_button_array_opts 2>/dev/null)" ] && ok "7320 default: no button array (power keeps its real release)" || bad "7320: button array forced by default"
BUTTON_ARRAY=1
[ "$(gbos_button_array_opts 2>/dev/null)" = 'options intel_hid enable_5_button_array=1' ] && ok "BUTTON_ARRAY=1: button array forced" || bad "BUTTON_ARRAY=1 ignored"
MODOPTS="intel_hid.enable_5_button_array=0"
[ -z "$(gbos_button_array_opts 2>/dev/null)" ] && ok "MODOPTS override respected" || bad "MODOPTS override ignored"
MODOPTS=
echo 'Latitude 7320' > "$T/sys/class/dmi/id/product_name"
[ -z "$(gbos_button_array_opts 2>/dev/null)" ] && ok "other laptop: no option" || bad "option written on another laptop"
unset BUTTON_ARRAY
echo 'Latitude 7320 Detachable' > "$T/sys/class/dmi/id/product_name"
sed -n '/^gbos_modopts() {/,/^}/p' "$U/hwdetect.sh" | grep -q 'gbos_button_array_opts >> /etc/modprobe.d/gbos.conf' &&
  ok "gbos_modopts writes it" || bad "gbos_modopts does not write the button array option"

# ---------------------------------------------------------------- gbos_volkeys_load
G=$T/g; mkdir -p "$G/kmod"; : > "$G/kmod/gbos-volkeys.ko"
fake_insmod() { echo "$*" >> "$T/insmod"; [ -z "${FAKE_INSMOD_FAIL:-}" ]; }
GBOS_INSMOD=fake_insmod
vk() { rm -f "$T/insmod"; : > "$T/log"; gbos_volkeys_load; }
vk
[ "$(cat "$T/insmod" 2>/dev/null)" = "$G/kmod/gbos-volkeys.ko" ] && grep -q 'gbos-volkeys loaded' "$T/log" &&
  ok "7320: gbos-volkeys loaded" || bad "7320: gbos-volkeys not loaded"
VOLUME_KEYS=0; vk; unset VOLUME_KEYS
[ ! -f "$T/insmod" ] && grep -q 'VOLUME_KEYS=0' "$T/log" && ok "VOLUME_KEYS=0: not loaded" || bad "VOLUME_KEYS=0 ignored"
FAKE_INSMOD_FAIL=1; vk; unset FAKE_INSMOD_FAIL
grep -q 'gbos-volkeys load FAILED' "$T/log" && ok "load failure logged" || bad "load failure not logged"
mv "$G/kmod/gbos-volkeys.ko" "$G/kmod/x"; vk; mv "$G/kmod/x" "$G/kmod/gbos-volkeys.ko"
[ ! -f "$T/insmod" ] && grep -q 'gbos-volkeys.ko missing' "$T/log" && ok "missing module logged" || bad "missing module not handled"
echo 'Latitude 7320' > "$T/sys/class/dmi/id/product_name"; vk
echo 'Latitude 7320 Detachable' > "$T/sys/class/dmi/id/product_name"
[ ! -f "$T/insmod" ] && ok "other laptop: not loaded" || bad "gbos-volkeys loaded on another laptop"
grep -A1 '^  gbos_hwdetect 15$' "$U/hook.sh" | grep -q '^  gbos_volkeys_load$' && ok "hook.sh loads it after hwdetect" || bad "hook.sh does not load gbos-volkeys"
unset GBOS_INSMOD
K=$HERE/../kernel/gbos_volkeys/gbos-volkeys.c
grep -q '#define VK_NAME "gbOS86 volume buttons"' "$K" && grep -q 'KEY_MUTE, KEY_VOLUMEDOWN, KEY_VOLUMEUP' "$K" &&
  grep -q 'static char \*match = "AT Translated Set 2 keyboard";' "$K" && ok "module: name, keys, source device" || bad "module source changed"

# ---------------------------------------------------------------- gbos_keylog
for i in 3 4 14 21 23; do mkdir -p "$T/sys/class/input/event$i/device"; done
echo 'gbOS86 volume buttons' > "$T/sys/class/input/event23/device/name"
echo 'AT Translated Set 2 keyboard' > "$T/sys/class/input/event3/device/name"
echo 'Power Button' > "$T/sys/class/input/event4/device/name"
echo 'Intel HID 5 button array' > "$T/sys/class/input/event14/device/name"
echo 'HP USB Keyboard' > "$T/sys/class/input/event21/device/name"
cat > "$T/events" <<'EOF'
[   60.100000] /dev/input/event3: EV_MSC       MSC_SCAN             0000001e
[   60.100001] /dev/input/event3: EV_KEY       KEY_A                DOWN
[   60.100002] /dev/input/event3: EV_SYN       SYN_REPORT           00000000
[   60.200000] /dev/input/event21: EV_KEY       KEY_P                DOWN
[   61.000000] /dev/input/event14: EV_MSC       MSC_SCAN             000000c6
[   61.000001] /dev/input/event14: EV_KEY       KEY_VOLUMEDOWN       DOWN
[   61.000002] /dev/input/event14: EV_SYN       SYN_REPORT           00000000
[   62.000000] /dev/input/event3: EV_KEY       KEY_VOLUMEUP         DOWN
[   62.500000] /dev/input/event21: EV_KEY       KEY_MUTE             DOWN
[   63.000000] /dev/input/event4: EV_KEY       KEY_POWER            DOWN
[   63.100000] /dev/input/event4: EV_KEY       KEY_POWER            UP
[   64.000000] /dev/input/event3: EV_KEY       KEY_POWER2           DOWN
EOF
fake_getevent() { cat "$T/events"; }
GBOS_GETEVENT=fake_getevent gbos_keylog "$T/keys.txt" 600
has()  { grep -q -- "$1" "$T/keys.txt" && ok "keys.txt: $2" || bad "keys.txt: $2 (missing '$1')"; }
hasnt() { grep -q -- "$1" "$T/keys.txt" && bad "keys.txt: $2 ('$1' logged)" || ok "keys.txt: $2"; }
has '/dev/input/event14 Intel HID 5 button array' "lists the devices"
grep '^button devices' "$T/keys.txt" | grep -q ' /dev/input/event4:' && grep '^button devices' "$T/keys.txt" | grep -q ' /dev/input/event14:' &&
  grep '^button devices' "$T/keys.txt" | grep -q ' /dev/input/event23:' &&
  ! grep '^button devices' "$T/keys.txt" | grep -q 'event3:\|event21:' && ok "keys.txt: button devices picked by name" || bad "keys.txt: button devices"
has 'event14: EV_MSC       MSC_SCAN             000000c6' "button device scan code kept"
has 'event14: EV_KEY       KEY_VOLUMEDOWN' "volume down from the button array"
has 'event3: EV_KEY       KEY_VOLUMEUP' "volume up from a keyboard kept"
has 'event21: EV_KEY       KEY_MUTE' "mute from a keyboard kept"
has 'event4: EV_KEY       KEY_POWER            UP' "power button kept"
hasnt 'KEY_A ' "letter key from the keyboard dropped"
hasnt 'KEY_P ' "letter key from a USB keyboard dropped"
hasnt 'MSC_SCAN             0000001e' "keyboard scan codes dropped"
hasnt 'KEY_POWER2' "KEY_POWER2 not taken for KEY_POWER"
hasnt 'SYN_REPORT' "SYN_REPORT dropped"
GBOS_GETEVENT=fake_getevent gbos_keylog "$T/keys2.txt" 2
[ "$(sed -n '/^== events/,$p' "$T/keys2.txt" | grep -c 'dev/input')" = 2 ] && grep -q 'stopped after 2 lines' "$T/keys2.txt" &&
  ok "stops at the line limit" || bad "line limit not kept"

# ---------------------------------------------------------------- gbos_power_button_cmd
sed -n '/^# --- power button ---/,/^# --- end power button ---/p' "$U/hook.sh" > "$T/pb.sh"
[ -s "$T/pb.sh" ] || { echo "FAIL: marker block 'power button' not found in hook.sh"; exit 1; }
. "$T/pb.sh"
is() { [ "$1" = "$2" ] && ok "$3" || bad "$3 (got '$1')"; }
is "$(gbos_power_button_cmd auto "$T/sys")" 'settings put global power_button_short_press 1' "auto on the 7320: sleep"
echo 'ThinkPad X13' > "$T/sys/class/dmi/id/product_name"
is "$(gbos_power_button_cmd auto "$T/sys")" '' "auto elsewhere: untouched"
is "$(gbos_power_button_cmd sleep "$T/sys")" 'settings put global power_button_short_press 1' "sleep"
is "$(gbos_power_button_cmd lock "$T/sys")" 'settings delete global power_button_short_press' "lock: setting removed"
: > "$T/log"
is "$(gbos_power_button_cmd off "$T/sys")" '' "unknown value: nothing"
grep -q 'POWER_BUTTON=off ignored' "$T/log" && ok "unknown value logged" || bad "unknown value not logged"

# ---------------------------------------------------------------- wiring
grep -q '^service gbos_keylog /system/bin/sh -c ". /postinstall/gbos/hwdetect.sh; gbos_keylog /postinstall/gbos/logs/boot-$N/keys.txt"$' "$U/hook.sh" &&
  ok "gbos.rc: gbos_keylog service" || bad "gbos.rc: no gbos_keylog service"
grep -q '^service gbos_powerbtn /system/bin/sh -c "sleep 5; $GBOS_POWERBTN_CMD"$' "$U/hook.sh" &&
  ok "gbos.rc: gbos_powerbtn service" || bad "gbos.rc: no gbos_powerbtn service"
grep -q '^\$GBOS_KEYLOG_START$' "$U/hook.sh" && grep -q '^\$GBOS_POWERBTN_START$' "$U/hook.sh" &&
  ok "gbos.rc: both started at boot_completed" || bad "gbos.rc: start lines missing"
grep -q '^#@option POWER_BUTTON$' "$U/gbos.cfg" && ok "gbos.cfg: POWER_BUTTON option" || bad "gbos.cfg: no POWER_BUTTON option"

echo "$n checks, $fails failed"
[ $fails = 0 ] && echo BUTTONS_TEST_PASS || exit 1
