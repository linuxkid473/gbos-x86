#!/bin/sh
# Window blur and animation defaults: gbos_skip_setup (hook.sh) must not touch them; optimize.sh turns them off only while the CPU
# composites (ro.gbos.software_rendering=1), and on a hardware GPU restores Google's defaults once (persist.gbos.anim_restored).
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
HOOK=$ROOT/usb/hook.sh
OPT=$ROOT/usb/optimize.sh
T=$(mktemp -d "${TMPDIR:-/tmp}/ui-defaults.XXXXXX")
trap 'rm -rf "$T"' EXIT
LOG=$T/calls

sleep() { :; }
settings() { printf 'settings %s\n' "$*" >> "$LOG"; }
cmd() { printf 'cmd %s\n' "$*" >> "$LOG"; }
setprop() { printf 'setprop %s\n' "$*" >> "$LOG"; }
am() { :; }
getprop() { case "$1" in ro.gbos.software_rendering) echo "$SW";; persist.gbos.anim_restored) echo "$RESTORED";; esac; }
UI_RE='^settings put global (disable_window_blurs|window_animation_scale|transition_animation_scale|animator_duration_scale) |^cmd window disable-blur |^setprop persist.sys.sf.disable_blurs '

# 1. gbos_skip_setup leaves blur and animations alone
CMD=$(sed -n 's#^service gbos_skip_setup /system/bin/sh -c "\(.*\)"$#\1#p' "$HOOK")
[ -n "$CMD" ] || { echo "FAIL: gbos_skip_setup command not found"; exit 1; }
: > "$LOG"; eval "$CMD"
! grep -Eq "$UI_RE" "$LOG" || { echo "FAIL: gbos_skip_setup changes blur/animation settings"; exit 1; }

# The blur/animation section of optimize.sh (between its headings 2 and 3)
SEC=$(sed -n '/^# 2\. DISABLE WINDOW BLURS/,/^# 3\. /p' "$OPT")
[ -n "$SEC" ] || { echo "FAIL: blur/animation section not found in optimize.sh"; exit 1; }

expect() { grep -Fx "$1" "$LOG" >/dev/null || { echo "FAIL ($CASE): missing: $1"; exit 1; }; }

# 2. software rendering: blur and animations off
CASE=software; SW=1; RESTORED=; : > "$LOG"; eval "$SEC"
for l in "settings put global disable_window_blurs 1" "cmd window disable-blur 1" "settings put global window_animation_scale 0" \
         "settings put global transition_animation_scale 0" "settings put global animator_duration_scale 0"; do expect "$l"; done

# 3. hardware GPU, first boot after the 2026-11-04 builds: Google's defaults restored once
CASE=hardware-repair; SW=0; RESTORED=; : > "$LOG"; eval "$SEC"
for l in "settings put global disable_window_blurs 0" "cmd window disable-blur 0" "settings put global window_animation_scale 1" \
         "settings put global transition_animation_scale 1" "settings put global animator_duration_scale 1" \
         "setprop persist.gbos.anim_restored 1"; do expect "$l"; done

# 4. hardware GPU, already repaired: the user's own settings are left alone
CASE=hardware-restored; SW=0; RESTORED=1; : > "$LOG"; eval "$SEC"
! grep -Eq "$UI_RE" "$LOG" || { echo "FAIL ($CASE): settings changed on a repaired install"; exit 1; }

echo "UI_DEFAULTS_TEST_PASS"
