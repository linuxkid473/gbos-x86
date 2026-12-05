#!/bin/sh
# Shell unit test of gbos_charge_limit (usb/hook.sh, CHARGE_LIMIT in gbos.cfg) against fake /sys/class/power_supply trees (no root,
# nothing touches the machine). The function is pulled out of hook.sh between its marker comments, so what is tested is what boots.
#   sh tools/test_charge_limit.sh        (also: busybox sh tools/test_charge_limit.sh)    Prints CHARGE_LIMIT_TEST_PASS.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
U=$HERE/../usb
T=$(mktemp -d "${TMPDIR:-/tmp}/chglim.XXXXXX"); trap 'rm -rf "$T"' EXIT
fails=0; n=0
ok()  { n=$((n+1)); echo "ok   $1"; }
bad() { n=$((n+1)); fails=$((fails+1)); echo "FAIL $1"; }
sed -n '/^# --- charge limit/,/^# --- end charge limit ---/p' "$U/hook.sh" > "$T/block.sh"
[ -s "$T/block.sh" ] || { echo "FAIL: marker block 'charge limit' not found in hook.sh"; exit 1; }
. "$T/block.sh"
log() { echo "$*" >> "$T/log"; }
is() { # file expected label
  [ "$(cat "$1" 2>/dev/null)" = "$2" ] && ok "$3" || bad "$3 (got '$(cat "$1" 2>/dev/null)', want '$2')"
}
# battery NAME [start end charge_types]; "-" leaves that file out
battery() {
  b=$PS/$1; mkdir -p "$b"; echo Battery > "$b/type"
  [ "${2:--}" = - ] || echo "$2" > "$b/charge_control_start_threshold"
  [ "${3:--}" = - ] || echo "$3" > "$b/charge_control_end_threshold"
  [ "${4:--}" = - ] || echo "$4" > "$b/charge_types"
}
fresh() { rm -rf "$T/ps" "$T/log"; PS=$T/ps; mkdir -p "$PS/AC"; echo Mains > "$PS/AC/type"; : > "$T/log"; }

# Dell: start, end and the Custom mode
fresh; battery BAT0 50 100 '[Standard] Adaptive Custom'
gbos_charge_limit 80 "$PS" 1; wait
is "$PS/BAT0/charge_control_end_threshold" 80 "Dell: end threshold 80"
is "$PS/BAT0/charge_control_start_threshold" 75 "Dell: start threshold 75 (5 below)"
is "$PS/BAT0/charge_types" Custom "Dell: Custom mode selected"
grep -q "hook: charge limit BAT0: end 80%, start 75%" "$T/log" && ok "Dell: logged" || bad "Dell: not logged"
[ -e "$PS/AC/charge_control_end_threshold" ] && bad "AC adapter touched" || ok "AC adapter left alone"

# Dell, 100: back to Standard, start untouched
fresh; battery BAT0 75 80 'Standard Adaptive [Custom]'
gbos_charge_limit 100 "$PS" 1; wait
is "$PS/BAT0/charge_types" Standard "100: Standard mode selected"
is "$PS/BAT0/charge_control_end_threshold" 100 "100: end threshold 100"
is "$PS/BAT0/charge_control_start_threshold" 75 "100: start threshold untouched"

# ThinkPad-like: thresholds, no charge_types (the file must not appear)
fresh; battery BAT0 0 100
gbos_charge_limit 60 "$PS" 1; wait
is "$PS/BAT0/charge_control_end_threshold" 60 "ThinkPad: end threshold 60"
is "$PS/BAT0/charge_control_start_threshold" 55 "ThinkPad: start threshold 55"
[ -e "$PS/BAT0/charge_types" ] && bad "ThinkPad: charge_types created" || ok "ThinkPad: no charge_types written"

# Only an end threshold (huawei-wmi, lg-laptop): no start file appears
fresh; battery BAT1 - 100
gbos_charge_limit 90 "$PS" 1; wait
is "$PS/BAT1/charge_control_end_threshold" 90 "end-only: end threshold 90"
[ -e "$PS/BAT1/charge_control_start_threshold" ] && bad "end-only: start file created" || ok "end-only: no start threshold written"

# Unset, out of range, not a number: nothing written
for v in '' 49 101 abc 8O; do
  fresh; battery BAT0 50 100 '[Standard] Adaptive Custom'
  gbos_charge_limit "$v" "$PS" 1; wait
  if [ "$(cat "$PS/BAT0/charge_control_end_threshold")" = 100 ] && [ "$(cat "$PS/BAT0/charge_types")" = '[Standard] Adaptive Custom' ]; then
    ok "CHARGE_LIMIT='$v' changes nothing"
  else bad "CHARGE_LIMIT='$v' changed the battery"; fi
  if [ -n "$v" ]; then grep -q "CHARGE_LIMIT=$v ignored" "$T/log" && ok "CHARGE_LIMIT='$v' logged as ignored" || bad "CHARGE_LIMIT='$v' not logged"; fi
done

# The vendor driver binds after hook.sh: the background retry applies it
fresh; mkdir -p "$PS/BAT0"; echo Battery > "$PS/BAT0/type"
gbos_charge_limit 80 "$PS" 5
( sleep 1; echo 50 > "$PS/BAT0/charge_control_start_threshold"; echo 100 > "$PS/BAT0/charge_control_end_threshold" ) &
wait
is "$PS/BAT0/charge_control_end_threshold" 80 "late driver: applied by the retry"

# No driver at all: one log line after the wait, nothing created
fresh; mkdir -p "$PS/BAT0"; echo Battery > "$PS/BAT0/type"
gbos_charge_limit 80 "$PS" 1; wait
grep -q "no battery with charge_control_end_threshold" "$T/log" && ok "no driver: logged" || bad "no driver: not logged"
[ -e "$PS/BAT0/charge_control_end_threshold" ] && bad "no driver: threshold file created" || ok "no driver: nothing created"

# Wiring: hook.sh calls it with the gbos.cfg value; gbos.cfg offers it in the Updater app
grep -q '^gbos_charge_limit "${CHARGE_LIMIT:-}"$' "$U/hook.sh" && ok "hook.sh calls gbos_charge_limit" || bad "hook.sh does not call gbos_charge_limit"
grep -q '^#@option CHARGE_LIMIT$' "$U/gbos.cfg" && ok "gbos.cfg has the CHARGE_LIMIT option" || bad "gbos.cfg lacks the CHARGE_LIMIT option"

echo "$n checks, $fails failed"
[ $fails = 0 ] && echo CHARGE_LIMIT_TEST_PASS || exit 1
