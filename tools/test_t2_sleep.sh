#!/bin/sh
# Host tests for the sleep mode of Apple T2 Macs (gbos_t2_sleep_config in usb/hook.sh):
# - No-op on non-T2 hardware (no PCI 106b:1801)
# - Default (unset / auto), s3 and deep: real S3, but only if a person's wake can turn the screen on (kernel patch 9102 and Android
#   listening to "Power Button"); otherwise screen_off
# - screen_off holds the gbos_t2_nosleep wake lock, whatever the kernel can do
# - Supports T2_SLEEP=s2idle and T2_SLEEP=off, and an unknown value means screen_off
# - Devices suspend and resume one after another (pm_async=0) on a T2 Mac
# - SLEEP_DIAG=1 on a T2 Mac: suspend timings and the firmware's ACPI tables in the logs
# - Wired into usb/hook.sh ("on boot") and documented in usb/gbos.cfg
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }

for f in gbos_t2_mac gbos_t2_s3_wake gbos_ignore_input_devices gbos_t2_no_s3 gbos_t2_sleep_diag gbos_t2_sleep_config; do
  sed -n "/^$f() {/,/^}/p" "$ROOT/usb/hook.sh" > "$T/fn.sh"
  [ -s "$T/fn.sh" ] || fail "$f missing"
  . "$T/fn.sh"
done

log() { echo "$*" >> "$T/log"; }
SYSFS=$T/sys
L=$T/logs
NEWROOT=$T/new
GBOS_INPUT_IGNORE_DIR=$T/dev-input
XML=$NEWROOT/vendor/etc/excluded-input-devices.xml
mount() { [ "$1" = --bind ] || return 1; ln -f "$2" "$3"; }	# the test reads the result where Android would

setup_sysfs() {
  rm -rf "$T/sys" "$T/new" "$T/dev-input" "$T/logs"
  mkdir -p "$NEWROOT/vendor/etc" "$L"
  printf '%s\n' '<!-- ignore ACPI Power Button' '     - duplicated events -->' '<devices>' '    <device name="Power Button"/>' '</devices>' > "$XML"
  mkdir -p "$T/sys/bus/pci/devices" "$T/sys/power"
  : > "$T/sys/power/wake_lock"
  printf 's2idle [deep]\n' > "$T/sys/power/mem_sleep"
  echo 1 > "$T/sys/power/pm_async"
}

add_pci() {
  mkdir -p "$T/sys/bus/pci/devices/$1"
  printf '%s\n' "$2" > "$T/sys/bus/pci/devices/$1/vendor"
  printf '%s\n' "$3" > "$T/sys/bus/pci/devices/$1/device"
}

add_s3_fix() { mkdir -p "$T/sys/module/button/parameters"; echo N > "$T/sys/module/button/parameters/user_wake_only"; }

# The order of hook.sh: the wake switch, Android's input exclusions, the sleep mode.
run() { rm -f "$T/log"; : > "$T/log"; ACPI_POWER_BUTTON=; gbos_t2_s3_wake; gbos_ignore_input_devices; gbos_t2_sleep_config; }
wake_switch() { cat "$T/sys/module/button/parameters/user_wake_only"; }

# 1. Non-T2 PC: completely untouched regardless of T2_SLEEP.
setup_sysfs
add_pci 0000:00:02.0 0x8086 0x9a49
unset T2_SLEEP || true
run
[ -z "$GBOS_T2_SLEEP_BOOT" ] || fail "non-T2 set GBOS_T2_SLEEP_BOOT=$GBOS_T2_SLEEP_BOOT"
[ ! -s "$T/sys/power/wake_lock" ] || fail "non-T2 wrote wake_lock"
[ ! -s "$T/log" ] || fail "non-T2 logged: $(cat "$T/log")"
ok "non-T2 hardware: no-op"

# 2. Apple T2 (0x106b:0x1801), default (unset), kernel without the fix -> holds gbos_t2_nosleep and says why.
setup_sysfs
add_pci 0000:01:00.1 0x106b 0x1801
unset T2_SLEEP || true
run
[ "$GBOS_T2_SLEEP_BOOT" = "    write /sys/power/wake_lock gbos_t2_nosleep" ] || fail "default rc line: '$GBOS_T2_SLEEP_BOOT'"
grep -qx 'gbos_t2_nosleep' "$T/sys/power/wake_lock" || fail "default did not write wake_lock"
grep -q 'T2_SLEEP=auto NOT applied, screen-off idle instead: this kernel has no button.user_wake_only' "$T/log" || fail "default log: $(cat "$T/log")"
ok "Apple T2 default (unset), kernel without the fix: wake lock held + init write queued"

# 3. Uppercase hex 0x106B:0x1801 + explicit T2_SLEEP=screen_off, on a kernel that could sleep.
setup_sysfs
add_pci 0000:01:00.1 0x106B 0x1801
add_s3_fix
T2_SLEEP=screen_off run
[ "$GBOS_T2_SLEEP_BOOT" = "    write /sys/power/wake_lock gbos_t2_nosleep" ] || fail "screen_off rc line"
grep -qx 'gbos_t2_nosleep' "$T/sys/power/wake_lock" || fail "screen_off did not write wake_lock"
grep -q 'holding kernel wake lock gbos_t2_nosleep' "$T/log" || fail "screen_off log: $(cat "$T/log")"
ok "Apple T2 uppercase hex + T2_SLEEP=screen_off"

# 4. T2_SLEEP=s2idle -> writes s2idle to mem_sleep, no wake lock.
setup_sysfs
add_pci 0000:01:00.1 0x106b 0x1801
T2_SLEEP=s2idle run
[ "$GBOS_T2_SLEEP_BOOT" = "    write /sys/power/mem_sleep s2idle" ] || fail "s2idle rc line: '$GBOS_T2_SLEEP_BOOT'"
[ ! -s "$T/sys/power/wake_lock" ] || fail "s2idle wrote wake_lock"
grep -qx 's2idle' "$T/sys/power/mem_sleep" || fail "s2idle did not write mem_sleep"
ok "Apple T2 T2_SLEEP=s2idle"

# 5. T2_SLEEP=off -> the kernel's S3 as it is: no wake lock, no mem_sleep override, no wake switch, Google's exclusions.
setup_sysfs
add_pci 0000:01:00.1 0x106b 0x1801
add_s3_fix
T2_SLEEP=off run
[ -z "$GBOS_T2_SLEEP_BOOT" ] || fail "off set rc line: '$GBOS_T2_SLEEP_BOOT'"
[ ! -s "$T/sys/power/wake_lock" ] || fail "off wrote wake_lock"
[ "$(wake_switch)" = N ] && grep -q '"Power Button"' "$XML" || fail "off changed the wake handling"
grep -q 'wake lock disabled' "$T/log" || fail "off log: $(cat "$T/log")"
ok "Apple T2 T2_SLEEP=off: kernel S3 untouched"

# 5a. Default (unset or auto), s3 and deep with the kernel fix -> S3, the wake switch on, Android listens to "Power Button".
for m in unset auto s3 deep; do
  setup_sysfs
  add_pci 0000:01:00.1 0x106b 0x1801
  add_s3_fix
  if [ $m = unset ]; then unset T2_SLEEP || true; run; else T2_SLEEP=$m run; fi
  [ -z "$GBOS_T2_SLEEP_BOOT" ] || fail "$m set rc line: '$GBOS_T2_SLEEP_BOOT'"
  [ ! -s "$T/sys/power/wake_lock" ] || fail "$m wrote wake_lock"
  [ "$(wake_switch)" = 1 ] || fail "$m did not turn user_wake_only on"
  ! grep -q '"Power Button"' "$XML" || fail "$m: Android still ignores the power button: $(cat "$XML")"
  [ "$(grep -c '<devices>\|</devices>' "$XML")" = 2 ] || fail "$m broke the exclusion list: $(cat "$XML")"
  grep -q 'ACPI S3 on' "$T/log" || fail "$m log: $(cat "$T/log")"
done
ok "Apple T2 default (unset), auto, s3 and deep with the kernel fix: S3, and a person's wake reaches Android"

# 5b. s3 keeps the user's own exclusions.
setup_sysfs
add_pci 0000:01:00.1 0x106b 0x1801
add_s3_fix
T2_SLEEP=s3 IGNORE_INPUT_DEVICES='2.4G Receiver' run
grep -q '"2.4G Receiver"' "$XML" && ! grep -q '"Power Button"' "$XML" || fail "s3 + IGNORE_INPUT_DEVICES: $(cat "$XML")"
ok "s3 together with IGNORE_INPUT_DEVICES"

# 5c. S3 without a way to turn the screen on again must not happen: kernel without the fix, unknown exclusion list, or the power
#     button excluded by the user.
held() {
  [ "$GBOS_T2_SLEEP_BOOT" = "    write /sys/power/wake_lock gbos_t2_nosleep" ] || fail "$1: rc line '$GBOS_T2_SLEEP_BOOT'"
  grep -qx 'gbos_t2_nosleep' "$T/sys/power/wake_lock" || fail "$1: no wake lock"
  grep -q 'NOT applied' "$T/log" || fail "$1 log: $(cat "$T/log")"
}
for m in auto s3; do
  setup_sysfs
  add_pci 0000:01:00.1 0x106b 0x1801
  T2_SLEEP=$m run
  held "$m, kernel without user_wake_only"
  grep -q '"Power Button"' "$XML" || fail "$m: power button un-ignored although every clock alarm would then light the screen"
  setup_sysfs
  add_pci 0000:01:00.1 0x106b 0x1801
  add_s3_fix
  echo '<devices><device name="Power Button"/></devices>' > "$XML"
  T2_SLEEP=$m run
  held "$m, unknown exclusion list"
  setup_sysfs
  add_pci 0000:01:00.1 0x106b 0x1801
  add_s3_fix
  T2_SLEEP=$m IGNORE_INPUT_DEVICES='Power Button' run
  held "$m, power button excluded by the user"
done
ok "auto and s3 fall back to screen_off when nothing could turn the screen on again"

# 5d. Any other mode, and any other machine, leaves the switch and Google's list alone.
for m in screen_off s2idle bogus; do
  setup_sysfs
  add_pci 0000:01:00.1 0x106b 0x1801
  add_s3_fix
  T2_SLEEP=$m run
  [ "$(wake_switch)" = N ] && grep -q '"Power Button"' "$XML" || fail "$m changed the wake handling"
done
for m in unset s3; do
  setup_sysfs
  add_pci 0000:00:02.0 0x8086 0x9a49
  add_s3_fix
  if [ $m = unset ]; then unset T2_SLEEP || true; run; else T2_SLEEP=$m run; fi
  [ "$(wake_switch)" = N ] && grep -q '"Power Button"' "$XML" && [ -z "$GBOS_T2_SLEEP_BOOT" ] && [ ! -s "$T/log" ] || fail "non-T2 PC touched by T2_SLEEP=$m"
done
ok "other modes and other machines: wake handling untouched"

# 5e. SLEEP_DIAG=1 on a T2 Mac: timings on, ACPI tables saved. Not without it.
for d in 1 0; do
  setup_sysfs
  add_pci 0000:01:00.1 0x106b 0x1801
  add_s3_fix
  echo 0 > "$T/sys/power/pm_print_times"; echo 0 > "$T/sys/power/pm_debug_messages"
  mkdir -p "$T/sys/firmware/acpi/tables/data"
  for t in DSDT SSDT1 SSDT2 FACP; do echo $t > "$T/sys/firmware/acpi/tables/$t"; done
  T2_SLEEP=s3 SLEEP_DIAG=$d run
  [ "$(cat "$T/sys/power/pm_print_times")$(cat "$T/sys/power/pm_debug_messages")" = $d$d ] || fail "SLEEP_DIAG=$d timings"
  [ "$(ls "$L/acpi" 2>/dev/null | tr '\n' ' ')" = "$([ $d = 0 ] || echo 'DSDT SSDT1 SSDT2 ')" ] || fail "SLEEP_DIAG=$d tables: $(ls "$L/acpi")"
done
ok "SLEEP_DIAG=1: suspend timings and ACPI tables"

# 5f. In every mode a T2 Mac's devices sleep and wake one after another (pm_async=0), on any other PC as the kernel does it.
for m in unset auto screen_off s2idle off bogus; do
  for d in 0x106b:0x1801:0 0x8086:0x9a49:1; do
    setup_sysfs
    add_pci 0000:01:00.1 "${d%%:*}" "$(echo "$d" | cut -d: -f2)"
    add_s3_fix
    if [ $m = unset ]; then unset T2_SLEEP || true; run; else T2_SLEEP=$m run; fi
    [ "$(cat "$T/sys/power/pm_async")" = "${d##*:}" ] || fail "$m on $d: pm_async=$(cat "$T/sys/power/pm_async")"
  done
done
setup_sysfs; add_pci 0000:01:00.1 0x106b 0x1801; rm "$T/sys/power/pm_async"; run
[ ! -e "$T/sys/power/pm_async" ] || fail "pm_async created on a kernel without it"
ok "devices one after another, only on T2 Macs"

# 6. Unknown T2_SLEEP value -> screen_off, also on a kernel that could sleep.
setup_sysfs
add_pci 0000:01:00.1 0x106b 0x1801
add_s3_fix
T2_SLEEP=bogus run
[ "$GBOS_T2_SLEEP_BOOT" = "    write /sys/power/wake_lock gbos_t2_nosleep" ] || fail "bogus rc line"
grep -qx 'gbos_t2_nosleep' "$T/sys/power/wake_lock" || fail "bogus did not write wake_lock"
grep -q "T2_SLEEP='bogus' unknown, using screen_off" "$T/log" || fail "bogus log: $(cat "$T/log")"
ok "Apple T2 unknown T2_SLEEP falls back safely to screen_off"

# 7. Unwritable/missing /sys/power/wake_lock at stage0 still queues init.rc write.
setup_sysfs
add_pci 0000:01:00.1 0x106b 0x1801
rm -f "$T/sys/power/wake_lock"
T2_SLEEP=screen_off run
[ "$GBOS_T2_SLEEP_BOOT" = "    write /sys/power/wake_lock gbos_t2_nosleep" ] || fail "missing wake_lock skipped rc line"
ok "missing wake_lock in stage0 still queues init.rc write"

# 8. No "$" in emitted init.rc line (init treats $ as property expansion).
case "$GBOS_T2_SLEEP_BOOT" in *'$'*) fail "init.rc line contains \$" ;; esac

# 9. hook.sh wiring & gbos.cfg documentation.
H=$ROOT/usb/hook.sh
grep -q '^  gbos_t2_sleep_config$' "$H" || fail "gbos_t2_sleep_config not called in hook.sh"
awk '/^gbos_t2_s3_wake$/ { a = NR } /^gbos_ignore_input_devices$/ { b = NR } END { exit !(a && b && a < b) }' "$H" \
  || fail "gbos_t2_s3_wake must run before gbos_ignore_input_devices"
awk '/^on boot$/ { b=1; next } /^on / { b=0 } b && /^\$GBOS_T2_SLEEP_BOOT$/ { f=1 } END { exit !f }' "$H" \
  || fail "\$GBOS_T2_SLEEP_BOOT not wired under 'on boot'"
grep -q '^#T2_SLEEP=auto$' "$ROOT/usb/gbos.cfg" || fail "T2_SLEEP=auto not documented as the default in usb/gbos.cfg"
sh -n "$H" || fail "hook.sh syntax error"
sh -n "$ROOT/usb/gbos.cfg" || fail "gbos.cfg syntax error"
ok "hook.sh wiring, gbos.cfg documentation, and sh -n syntax"

echo "T2_SLEEP_TEST_PASS"
