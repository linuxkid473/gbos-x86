#!/bin/sh
# Host test for usb/sleepdiag.sh (what keeps the system awake after a screen-off) and its wiring in usb/hook.sh.
# A fake dumpsys plays a timeline (one wakefulness per poll); fake /proc/uptime and /sys advance with it.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT HUP INT TERM
fail() { echo "FAIL: $*" >&2; [ -f "$T/out" ] && sed 's/^/  | /' "$T/out" >&2; exit 1; }

mkdir -p "$T/bin" "$T/sys/power/suspend_stats" "$T/sys/devices/system/cpu/cpuidle" "$T/dbg/pmc_core" "$T/sys/class/wakeup/wakeup0" "$T/sys/class/wakeup/wakeup1" "$T/tmp"
echo 0 > "$T/sys/power/suspend_stats/success"; echo 0 > "$T/sys/power/suspend_stats/fail"
echo ec_dev > "$T/sys/class/wakeup/wakeup0/name"; echo 0 > "$T/sys/class/wakeup/wakeup0/active_since"
echo eventpoll > "$T/sys/class/wakeup/wakeup1/name"; echo 4200 > "$T/sys/class/wakeup/wakeup1/active_since"
echo 9000 > "$T/sys/class/wakeup/wakeup1/total_time"; echo 4100 > "$T/sys/class/wakeup/wakeup1/prevent_suspend_time"

# timeline: poll number -> wakefulness and uptime; "sleep" advances the poll
cat > "$T/bin/sleep" <<EOF
#!/bin/sh
n=\$(cat "$T/poll"); echo \$((n + 1)) > "$T/poll"
EOF
cat > "$T/bin/dumpsys" <<EOF
#!/bin/sh
svc=\${1:-}
n=\$(cat "$T/poll")
set -- \$(sed -n "\$((n + 1))p" "$T/timeline")
echo "\$2 0.00" > "$T/uptime"
[ -n "\${3:-}" ] && echo "\$3" > "$T/sys/power/suspend_stats/success"
[ -n "\${4:-}" ] && echo "\$4" > "$T/sys/devices/system/cpu/cpuidle/low_power_idle_system_residency_us"
[ -n "\${5:-}" ] && echo "\$5" > "$T/dbg/pmc_core/slp_s0_residency_usec"
case "\$svc" in
  power)
    echo "POWER MANAGER (dumpsys power)"
    echo "  mWakefulness=\$1"
    echo ""
    echo "Wake Locks: size=1"
    echo "  PARTIAL_WAKE_LOCK 'job/DownloadManager:com.android.providers.downloads' ACQ=-61s uid=1000 ws=WorkSource{10073}"
    echo ""
    echo "Suspend Blockers: size=2"
    echo "  PowerManagerService.WakeLocks: ref count=1"
    echo "  PowerManagerService.Display: ref count=0"
    echo "" ;;
  jobscheduler)
    echo "  Active jobs:"
    echo "    Slot #0(ID=1): JobStatus{fbe3c3b #u0a73/117 DownloadManager:com.android.providers.downloads}"
    echo "      Running for: +1m0s" ;;
  suspend_control_internal)
    echo "  Wakelock: PowerManagerService.WakeLocks ACTIVE"
    echo "  Wakelock: radio-interface INACTIVE" ;;
esac
EOF
chmod +x "$T/bin/sleep" "$T/bin/dumpsys"

run() {
  echo 0 > "$T/poll"; : > "$T/out"; echo 0 > "$T/sys/power/suspend_stats/success"
  echo 0 > "$T/sys/devices/system/cpu/cpuidle/low_power_idle_system_residency_us"; echo 0 > "$T/dbg/pmc_core/slp_s0_residency_usec"
  PATH="$T/bin:$PATH" GBOS_SYSFS_ROOT="$T/sys" GBOS_DEBUGFS="$T/dbg" GBOS_SLEEP_NO_MOUNT=1 GBOS_PROC_UPTIME="$T/uptime" GBOS_SLEEP_TMP="$T/tmp" \
    GBOS_SLEEP_FIRST=60 GBOS_SLEEP_EVERY=300 GBOS_SLEEP_MAX_DUMPS=2 GBOS_SLEEP_LOOPS=$(wc -l < "$T/timeline") \
    sh "$ROOT/usb/sleepdiag.sh" "$T/out"
}

# 1) screen off at 100 s, no suspend: records at 160 s and 460 s (max 2), not at 760 s; screen on at 800 s
cat > "$T/timeline" <<'EOF'
Awake 90
Asleep 100
Asleep 150
Asleep 160
Asleep 170
Asleep 460
Asleep 760
Awake 800
EOF
run
grep -q "screen off (Asleep); kernel suspends so far: 0" "$T/out" || fail "screen-off line"
[ "$(grep -c -- '---- screen off' "$T/out")" = 2 ] || fail "expected 2 records"
grep -q -- "---- screen off 60 s, no kernel suspend yet" "$T/out" || fail "first record at 60 s"
grep -q -- "---- screen off 360 s, no kernel suspend yet" "$T/out" || fail "second record at 360 s"
grep -q "PARTIAL_WAKE_LOCK 'job/DownloadManager" "$T/out" || fail "PowerManager wake lock"
grep -q "Suspend Blockers: size=2" "$T/out" || fail "suspend blockers"
grep -q "eventpoll active_for_ms=4200 total_ms=9000 prevent_suspend_ms=4100" "$T/out" || fail "kernel source"
grep -q "ec_dev" "$T/out" && fail "inactive kernel source listed"
grep -q "u0a73/117 DownloadManager" "$T/out" || fail "running job"
grep -q "PowerManagerService.WakeLocks ACTIVE" "$T/out" || fail "native wake lock"
grep -q "radio-interface INACTIVE" "$T/out" && fail "inactive native wake lock listed"
grep -q "suspend stats: success=0 fail=0" "$T/out" || fail "suspend stats"
grep -q "screen on after 700 s off; kernel suspends meanwhile: 0" "$T/out" || fail "screen-on line"

# 2) the kernel suspends before 60 s: no record; screen on reports the suspend
cat > "$T/timeline" <<'EOF'
Awake 90
Dozing 100
Dozing 130 1
Dozing 170 1
Awake 900 1
EOF
run
grep -q -- "----" "$T/out" && fail "recorded although the kernel suspended"
grep -q "screen on after 800 s off; kernel suspends meanwhile: 1" "$T/out" || fail "suspend counted"
grep -q "S0ix meanwhile: LPIT system residency +0 ms, pmc_core SLP_S0 +0 ms" "$T/out" || fail "no residency"
grep -q "suspended without reaching S0ix" "$T/out" || fail "no-S0ix warning"
grep -q "no $T/dbg/pmc_core/substate_requirements" "$T/out" || fail "missing requirements file noted"

# 2b) suspended with S0ix (counters past 2^31 us: mksh's 32-bit arithmetic): residency reported, no warning
printf 'Name\tLPM\nPMC0:SPI\tRequired\n' > "$T/dbg/pmc_core/substate_requirements"
cat > "$T/timeline" <<'EOF2'
Awake 90 0 2100000000 2100000000
Dozing 100 0 2100000000 2100000000
Dozing 170 1 2100000000 2100000000
Awake 4000 1 5700000000 5600500000
EOF2
run
grep -q "S0ix meanwhile: LPIT system residency +3600000 ms, pmc_core SLP_S0 +3500500 ms" "$T/out" || fail "residency deltas"
grep -q "suspended without reaching S0ix" "$T/out" && fail "warning although S0ix was reached"

# 2c) S0ix not reached, requirements recorded; no pmc_core counter = n/a
rm -f "$T/dbg/pmc_core/slp_s0_residency_usec"
cat > "$T/timeline" <<'EOF2'
Awake 90 0 500
Dozing 100 0 500
Awake 900 2 500
EOF2
echo 0 > "$T/sys/devices/system/cpu/cpuidle/low_power_idle_system_residency_us"
echo 0 > "$T/poll"; : > "$T/out"; echo 0 > "$T/sys/power/suspend_stats/success"
PATH="$T/bin:$PATH" GBOS_SYSFS_ROOT="$T/sys" GBOS_DEBUGFS="$T/dbg" GBOS_SLEEP_NO_MOUNT=1 GBOS_PROC_UPTIME="$T/uptime" GBOS_SLEEP_TMP="$T/tmp" \
  GBOS_SLEEP_LOOPS=3 sh "$ROOT/usb/sleepdiag.sh" "$T/out"
grep -q "S0ix meanwhile: LPIT system residency +0 ms, pmc_core SLP_S0 n/a" "$T/out" || fail "n/a counter"
grep -q "PMC0:SPI" "$T/out" || fail "substate requirements not recorded"

# 2d) the kernel's per-device suspend timings (pm_print_times, turned on by hook.sh) stop after 5 suspends: thousands of lines each
for n in 4 5; do
  echo 1 > "$T/sys/power/pm_print_times"
  printf 'Awake 90 0\nDozing 100 2\nDozing 170 %s\nAwake 900\n' $n > "$T/timeline"
  run
  [ "$(cat "$T/sys/power/pm_print_times")" = "$([ $n = 4 ] && echo 1 || echo 0)" ] || fail "pm_print_times after $n suspends: $(cat "$T/sys/power/pm_print_times")"
done
grep -q "per-device suspend timings off after 5 suspends" "$T/out" || fail "not logged"
rm -f "$T/sys/power/pm_print_times"

# 3) wiring
grep -q 'service gbos_sleepdiag /system/bin/sh /postinstall/gbos/sleepdiag.sh /postinstall/gbos/logs/boot-$N/sleep.txt' "$ROOT/usb/hook.sh" || fail "hook service"
grep -q '^\$GBOS_SLEEPDIAG_START$' "$ROOT/usb/hook.sh" || fail "hook start line"
grep -q 'SLEEP_DIAG:-${DEBUG_LOGS:-0}}" = 1 ]' "$ROOT/usb/hook.sh" || fail "SLEEP_DIAG switch (default = DEBUG_LOGS)"
for f in usb/install.sh tools/deploy_stick.sh tools/make_gbos86_image.sh tools/install_dualboot.sh; do
  grep -q 'sleepdiag.sh' "$ROOT/$f" || fail "sleepdiag.sh missing from $f"
done
sed -n '/^service gbos_sleepdiag/,/^$/p' "$ROOT/usb/hook.sh" | grep -q 'seclabel u:r:shell:s0' || fail "seclabel"
sh -n "$ROOT/usb/sleepdiag.sh"
# Android's /system/bin/sh is mksh: a "|" inside a ${var%pattern} is alternation there (boot 28)
! grep -nE '\$\{[A-Za-z_][A-Za-z0-9_]*(%%?|##?)[^}]*\|' "$ROOT/usb/sleepdiag.sh" || fail "a | inside a \${...} pattern (mksh alternation)"
echo SLEEPDIAG_TEST_PASS
