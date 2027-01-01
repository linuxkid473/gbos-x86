#!/bin/sh
# Shell unit test of gbos_sound_defaults (usb/optimize.sh): seeds Settings.System.notification_sound_enabled=1 when
# unset on non-voice Android Desktop builds, disables one-way volume_hush_gesture, and recovers trapped SILENT ringer
# mode when DND (zen_mode) is off.
#   sh tools/test_sound_defaults.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
U=$HERE/../usb
T=$(mktemp -d "${TMPDIR:-/tmp}/snddef.XXXXXX"); trap 'rm -rf "$T"' EXIT
sed -n '/^# --- sound defaults/,/^# --- end sound defaults ---/p' "$U/optimize.sh" > "$T/block.sh"
[ -s "$T/block.sh" ] || { echo "FAIL: sound defaults marker block not found in optimize.sh"; exit 1; }
fails=0
KMSG=$T/kmsg
VOICE_CAP=
CUR_USER=10
getprop() { [ "$1" = ro.voice.capable ] && echo "$VOICE_CAP"; }
pm() { printf 'Users:\n\tUserInfo{0:Owner:c13} running\n\tUserInfo{10:Alex:c13} running\n'; }
settings() {
  if [ "$2" = --user ]; then
    # settings get|put --user U NS KEY [VAL]
    f="$T/s/$3.$4.$5"
    case "$1" in get) [ -f "$f" ] && cat "$f" || echo null;; put) echo "$6" > "$f";; esac
  else
    # settings get|put global KEY [VAL]
    f="$T/s/global.$2.$3"
    case "$1" in get) [ -f "$f" ] && cat "$f" || echo null;; put) echo "$4" > "$f";; esac
  fi
}
cmd() {
  if [ "$1" = activity ] && [ "$2" = get-current-user ]; then
    echo "$CUR_USER"
  elif [ "$1" = audio ] && [ "$2" = set-ringer-mode ] && [ "$3" = NORMAL ]; then
    echo 2 > "$T/s/global.global.mode_ringer"
  fi
}
. "$T/block.sh"
check() { if eval "$2"; then echo "ok - $1"; else echo "FAIL: $1"; cat "$KMSG" 2>/dev/null; fails=$((fails+1)); fi; }
uval() { cat "$T/s/$1.$2.$3" 2>/dev/null || echo null; }
gval() { cat "$T/s/global.global.$1" 2>/dev/null || echo null; }
reset() { rm -rf "$T/s" "$KMSG"; mkdir -p "$T/s"; echo 0 > "$T/s/global.global.zen_mode"; echo 0 > "$T/s/global.global.mode_ringer"; }

reset; VOICE_CAP=; CUR_USER=10; gbos_sound_defaults
check "unset notification_sound_enabled seeded to 1 for all users" '[ "$(uval 0 system notification_sound_enabled)$(uval 10 system notification_sound_enabled)" = 11 ]'
check "volume_hush_gesture disabled for all users" '[ "$(uval 0 secure volume_hush_gesture)$(uval 10 secure volume_hush_gesture)" = 00 ]'
check "trapped SILENT ringer restored to NORMAL (2) when zen_mode=0" '[ "$(gval mode_ringer)" = 2 ]'
check "kmsg records seeded defaults and ringer=NORMAL" 'grep -q "0:notification_sound_enabled" "$KMSG" && grep -q "ringer=NORMAL" "$KMSG"'

rm -f "$KMSG"; gbos_sound_defaults
check "second run is a no-op" 'grep -q "none (already set)" "$KMSG"'

reset; echo 0 > "$T/s/10.system.notification_sound_enabled"; echo 0 > "$T/s/0.secure.volume_hush_gesture"; echo 0 > "$T/s/10.secure.volume_hush_gesture"; echo 1 > "$T/s/0.system.notification_sound_enabled"
CUR_USER=10; gbos_sound_defaults
check "explicit user 10 notification_sound_enabled=0 is respected" '[ "$(uval 10 system notification_sound_enabled)" = 0 ] && [ "$(gval mode_ringer)" = 0 ]'

reset; echo 1 > "$T/s/global.global.zen_mode"
CUR_USER=10; gbos_sound_defaults
check "active Do Not Disturb (zen_mode=1) prevents forcing ringer=NORMAL" '[ "$(gval mode_ringer)" = 0 ]'

reset; VOICE_CAP=true; gbos_sound_defaults
check "voice-capable devices are left untouched" '[ "$(uval 10 system notification_sound_enabled)" = null ]'

[ "$fails" = 0 ] && echo SOUND_DEFAULTS_TEST_PASS || { echo "$fails check(s) failed"; exit 1; }
