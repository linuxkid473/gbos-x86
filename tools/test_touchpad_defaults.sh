#!/bin/sh
# Shell unit test of gbos_touchpad_defaults (usb/optimize.sh): tap dragging and the corner right click are turned on for every
# user only while unset, never over a choice made in Settings; TOUCHPAD_DEFAULTS=0 (ro.gbos.touchpad_defaults=0) does nothing.
#   sh tools/test_touchpad_defaults.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
U=$HERE/../usb
T=$(mktemp -d "${TMPDIR:-/tmp}/tpdef.XXXXXX"); trap 'rm -rf "$T"' EXIT
sed -n '/^# --- touchpad defaults/,/^# --- end touchpad defaults ---/p' "$U/optimize.sh" > "$T/block.sh"
[ -s "$T/block.sh" ] || { echo "FAIL: marker block not found in optimize.sh"; exit 1; }
fails=0
KMSG=$T/kmsg
# fake Android tools: settings live in $T/s/<user>.<key>
PROP_TPD=
getprop() { [ "$1" = ro.gbos.touchpad_defaults ] && echo "$PROP_TPD"; }
pm() { printf 'Users:\n\tUserInfo{0:Owner:c13} running\n\tUserInfo{10:Alex:c13} running\n'; }
settings() { # settings get|put --user U system KEY [VALUE]
  f="$T/s/$3.$5"
  case "$1" in get) [ -f "$f" ] && cat "$f" || echo null;; put) echo "$6" > "$f";; esac
}
. "$T/block.sh"
check() { if eval "$2"; then echo "ok - $1"; else echo "FAIL: $1"; cat "$KMSG" 2>/dev/null; fails=$((fails+1)); fi; }
val() { cat "$T/s/$1.$2" 2>/dev/null || echo null; }
reset() { rm -rf "$T/s" "$KMSG"; mkdir -p "$T/s"; }

reset; PROP_TPD=; gbos_touchpad_defaults
check "unset settings are turned on for every user" '[ "$(val 0 touchpad_tap_dragging)$(val 10 touchpad_tap_dragging)$(val 0 touchpad_right_click_zone)$(val 10 touchpad_right_click_zone)" = 1111 ]'
check "one kmsg line names what was set" 'grep -q "^gbos-touchpad: defaults set: 0:touchpad_tap_dragging" "$KMSG"'
reset; echo 0 > "$T/s/10.touchpad_tap_dragging"; gbos_touchpad_defaults
check "a user's own choice (0) is kept" '[ "$(val 10 touchpad_tap_dragging)" = 0 ] && [ "$(val 10 touchpad_right_click_zone)" = 1 ]'
gbos_touchpad_defaults
check "a second run changes nothing" 'grep -q "none (already set)" "$KMSG"'
reset; PROP_TPD=0; gbos_touchpad_defaults
check "TOUCHPAD_DEFAULTS=0 leaves everything unset" '[ "$(val 0 touchpad_tap_dragging)$(val 10 touchpad_right_click_zone)" = nullnull ]'
check "hook.sh sets ro.gbos.touchpad_defaults=0 from TOUCHPAD_DEFAULTS=0" 'grep -q "TOUCHPAD_DEFAULTS:-1}\" = 0 \] && echo \"ro.gbos.touchpad_defaults=0\"" "$U/hook.sh"'
check "gbos.rc runs it when user 10 is unlocked" 'grep -A1 "^on property:sys.user.10.ce_available=true" "$U/hook.sh" | grep -q "start gbos_touchpad"'

[ "$fails" = 0 ] && echo TOUCHPAD_DEFAULTS_TEST_PASS || { echo "$fails check(s) failed"; exit 1; }
