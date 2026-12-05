#!/bin/sh
# Host test for the APPCAST_DEBUG capture harness in usb/hook.sh (plan
# docs/superpowers/plans/2026-12-03-appcast-attestation.md, Task 1). Sources the
# rc-generating helper out of hook.sh the way tools/test_boot_tuning.sh does and
# asserts on the variables it sets, plus the static gbos_appcast_log service
# definition. No Android needed.
#   tools/test_appcast_capture.sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
HOOK=$ROOT/usb/hook.sh
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
fail() { echo "test_appcast_capture: FAIL: $*" >&2; exit 1; }

sed -n '/^gbos_configure_appcast_debug() {/,/^}/p' "$HOOK" > "$TMP/fn.sh"
[ -s "$TMP/fn.sh" ] || fail "gbos_configure_appcast_debug not found in hook.sh"
. "$TMP/fn.sh"

# APPCAST_DEBUG unset -> capture off, both vars empty, byte-identical boot.
unset APPCAST_DEBUG
gbos_configure_appcast_debug
[ -z "$GBOS_APPCAST_START" ] || fail "unset: GBOS_APPCAST_START not empty"
[ -z "$GBOS_APPCAST_PROPS" ] || fail "unset: GBOS_APPCAST_PROPS not empty"

# APPCAST_DEBUG=0 -> still off.
APPCAST_DEBUG=0
gbos_configure_appcast_debug
[ -z "$GBOS_APPCAST_START" ] || fail "=0: GBOS_APPCAST_START not empty"

# APPCAST_DEBUG=1 -> start line is exactly the one start, prop block set.
APPCAST_DEBUG=1
gbos_configure_appcast_debug
[ "$GBOS_APPCAST_START" = '    start gbos_appcast_log' ] \
  || fail "=1: GBOS_APPCAST_START is: [$GBOS_APPCAST_START]"

# Props are literal setprop lines (no '$' -> no init property-reference trap).
printf '%s\n' "$GBOS_APPCAST_PROPS" | grep -q '^    setprop persist.log.tag.MultideviceSync VERBOSE$' \
  || fail "=1: no verbose prop for MultideviceSync"
printf '%s\n' "$GBOS_APPCAST_PROPS" | grep -q '^    setprop persist.log.tag.keystore2 VERBOSE$' \
  || fail "=1: no verbose prop for keystore2"
printf '%s\n' "$GBOS_APPCAST_PROPS" | grep -q '[$]' \
  && fail "=1: GBOS_APPCAST_PROPS contains a '\$' (init would read it as a property)"

# The service exists in hook.sh, writes appcast.txt, carries a seclabel, and keeps
# its own tags at VERBOSE WITHOUT inheriting the default keystore2:F filter.
grep -q '^service gbos_appcast_log /system/bin/logcat .*-f /postinstall/gbos/logs/boot-\$N/appcast.txt' "$HOOK" \
  || fail "gbos_appcast_log service line missing or wrong target"
awk '/^service gbos_appcast_log /{f=1} f&&/seclabel/{print; exit}' "$HOOK" | grep -q 'seclabel' \
  || fail "gbos_appcast_log has no seclabel"
svc=$(grep '^service gbos_appcast_log /system/bin/logcat ' "$HOOK")
printf '%s\n' "$svc" | grep -q 'keystore2:V' \
  || fail "gbos_appcast_log does not keep keystore2 at VERBOSE"
printf '%s\n' "$svc" | grep -q 'GBOS_LOGCAT_FILTER' \
  && fail "gbos_appcast_log inherits GBOS_LOGCAT_FILTER (would re-apply keystore2:F)"

echo "APPCAST_CAPTURE_TEST_PASS"
