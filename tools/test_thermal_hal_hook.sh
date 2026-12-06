#!/bin/sh
# THERMAL_HAL wiring in usb/hook.sh: off by default, needs the binary, replaces Google's thermal-service rc only when selected.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail=0
bad() { echo "FAIL: $*"; fail=1; }

# the two functions, as hook.sh defines them
for f in gbos_thermal_hal_select gbos_thermal_hal_hide_google; do
  awk -v f="$f" '$0 ~ "^" f "\\(\\) \\{" { copy=1 } copy { print } copy && /^}/ { exit }' "$ROOT/usb/hook.sh"
done > "$T/fn.sh"
[ "$(grep -c '^gbos_thermal_hal_' "$T/fn.sh")" = 2 ] || { echo "FAIL: thermal HAL functions missing from hook.sh"; exit 1; }
. "$T/fn.sh"
log() { printf '%s\n' "$*" >> "$T/log"; }
mount() { printf 'mount %s\n' "$*" >> "$T/mounts"; [ "${FAIL_MOUNT:-0}" != 1 ]; }
hide() { ( cd "$T" && gbos_thermal_hal_hide_google "$1" ); }

reset() { rm -f "$T/log" "$T/mounts"; : > "$T/log"; : > "$T/mounts"; GBOS_THERMAL_HAL_RC=stale; }
G=$T/gbos; mkdir -p "$G"

# 1. THERMAL_HAL unset (an old gbos.cfg without the key) or 0: nothing selected, nothing mounted
reset; unset THERMAL_HAL; gbos_thermal_hal_select; hide /new
[ -z "$GBOS_THERMAL_HAL_RC" ] || bad "selected without THERMAL_HAL=1"
[ ! -s "$T/mounts" ] || bad "mounted without THERMAL_HAL=1"
grep -q 'Google.s (THERMAL_HAL=0)' "$T/log" || bad "no log line for the default"
reset; THERMAL_HAL=0; gbos_thermal_hal_select
[ -z "$GBOS_THERMAL_HAL_RC" ] || bad "selected with THERMAL_HAL=0"

# 2. THERMAL_HAL=1 but no binary (or not executable): Google's HAL stays, loudly
reset; THERMAL_HAL=1; gbos_thermal_hal_select; hide /new
[ -z "$GBOS_THERMAL_HAL_RC" ] && [ ! -s "$T/mounts" ] || bad "selected with no binary"
grep -q 'THERMAL_HAL=1 but gbos/gbos_thermal_hal is missing' "$T/log" || bad "no log line for the missing binary"
: > "$G/gbos_thermal_hal"; chmod 644 "$G/gbos_thermal_hal"
reset; gbos_thermal_hal_select
[ -z "$GBOS_THERMAL_HAL_RC" ] || bad "selected a non-executable binary"

# 3. THERMAL_HAL=1 with the binary: service block with an explicit seclabel, Google's rc emptied
chmod 755 "$G/gbos_thermal_hal"
reset; gbos_thermal_hal_select
printf '%s\n' "$GBOS_THERMAL_HAL_RC" > "$T/rc"
grep -q '^service gbos_thermal_hal /postinstall/gbos/gbos_thermal_hal$' "$T/rc" || bad "service line"
grep -q '^    seclabel u:r:hal_thermal_default:s0$' "$T/rc" || bad "no seclabel (init refuses an exec without a domain transition)"
grep -q '^    interface aidl android.hardware.thermal.IThermal/default$' "$T/rc" || bad "no interface line"
grep -q '^    user system$' "$T/rc" || bad "user"
! grep -q '\$' "$T/rc" || bad "a \$ in the rc text would be a property reference in init"
grep -q 'open gbos_thermal_hal selected' "$T/log" || bad "no selection log line"
GBOS_THERMAL_HAL_RC=$GBOS_THERMAL_HAL_RC hide /new
grep -q 'mount --bind /tmp/empty.rc /new/vendor/etc/init/android.hardware.thermal-service.pixel.rc' "$T/mounts" || bad "Google's rc not emptied"
grep -q "Google's android.hardware.thermal-service.pixel not started" "$T/log" || bad "no hide log line"

# 4. the hide mount fails: said so in the log
reset; gbos_thermal_hal_select; FAIL_MOUNT=1 hide /new; FAIL_MOUNT=0
grep -q 'cannot hide Google.s thermal-service rc' "$T/log" || bad "failed hide not logged"

# 5. static wiring
grep -Eq '^THERMAL_HAL=1$' "$ROOT/usb/gbos.cfg" || bad "usb/gbos.cfg must carry an uncommented THERMAL_HAL=1 (the open HAL is the default; a stick whose gbos.cfg lacks the key stays on Google's)"
grep -Fq '$GBOS_THERMAL_HAL_RC' "$ROOT/usb/hook.sh" || bad "gbos.rc heredoc does not include GBOS_THERMAL_HAL_RC"
grep -Eq '^ *gbos_thermal_hal_select$' "$ROOT/usb/hook.sh" || bad "hook.sh never calls gbos_thermal_hal_select"
grep -Eq '^gbos_thermal_hal_hide_google /new$' "$ROOT/usb/hook.sh" || bad "hook.sh never calls gbos_thermal_hal_hide_google"
git -C "$ROOT" check-ignore -q usb/gbos_thermal_hal || bad "usb/gbos_thermal_hal (a build product) is not git-ignored"
for f in usb/install.sh tools/deploy_stick.sh tools/make_gbos86_image.sh tools/install_dualboot.sh; do
  grep -q gbos_thermal_hal "$ROOT/$f" || bad "$f does not ship gbos_thermal_hal"
done

[ $fail = 0 ] && echo "test_thermal_hal_hook: PASS"
exit $fail
