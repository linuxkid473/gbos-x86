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

# 2e) SLEEP_TEST: N sleeps in a row. The fake sleep moves the fake clock (ms) and plays the kernel: once the lock is released, the system sleeps
# until the alarm, unless $S/busy is 1 (something else keeps it awake). The screen goes off at $S/off and on again after $S/opened sleeps.
mkdir -p "$T/tb"
cat > "$T/tb/date" <<'EOF'
#!/bin/sh
ms=$(cat "$S/clock")
case "$1" in +%S%N) printf '%02d%09d\n' $((ms / 1000 % 60)) $((ms % 1000 * 1000000)) ;; *) echo "t=$ms" ;; esac
EOF
cat > "$T/tb/sleep" <<'EOF'
#!/bin/sh
ms=$(cat "$S/clock"); P=$S/sys/power
if [ "$(cat "$P/wake_unlock")" = gbos_sleeptest ]; then
  echo "$ms released $((ms % 20000)) minute $((ms % 60000 / 20000)) alarm $(cat "$S/sys/class/rtc/rtc0/wakealarm") lock $(cat "$P/wake_lock")" >> "$S/trace"
  echo none > "$P/wake_unlock"; echo none > "$P/wake_lock"
  if [ "$(cat "$S/busy")" = 0 ]; then ms=$((ms + 12400)); n=$(cat "$P/suspend_stats/success"); echo $((n + 1)) > "$P/suspend_stats/success"; fi
fi
echo "$ms $1" | awk '{ printf "%d\n", $1 + $2 * 1000 + 0.5 }' > "$S/clock.new"; mv "$S/clock.new" "$S/clock"
EOF
cat > "$T/tb/dumpsys" <<'EOF'
#!/bin/sh
w=Awake
if [ "$(cat "$S/clock")" -ge "$(cat "$S/off")" ] && [ "$(cat "$S/sys/power/suspend_stats/success")" -lt "$(cat "$S/opened")" ]; then w=Dozing; fi
echo "  mWakefulness=$w"
EOF
printf '#!/bin/sh\ncat "$S/kernel"\n' > "$T/tb/uname"
chmod +x "$T"/tb/*
sleeps() { # sleeps NAME N KERNEL BUSY OPENED: a test of N sleeps in a new folder. It starts at second 3.21, the lid is closed 100 s later.
  S=$T/$1; export S
  mkdir -p "$S/sys/power/suspend_stats" "$S/sys/class/rtc/rtc0" "$S/sys/class/wakeup" "$S/log"
  cp -R "$T/sys/class/wakeup/wakeup1" "$S/sys/class/wakeup/"
  echo 3210 > "$S/clock"; echo 103210 > "$S/off"; echo "$3" > "$S/kernel"; echo "$4" > "$S/busy"; echo "$5" > "$S/opened"; echo start > "$S/trace"
  echo 0 > "$S/sys/power/suspend_stats/success"
  for f in power/wake_lock power/wake_unlock class/rtc/rtc0/wakealarm; do echo none > "$S/sys/$f"; done
  printf '6,1,1;ACPI: PM: Too late to cancel S3. Pending Wakeup Sources: [timerfd]\n6,2,2;x\n6,3,3;ACPI: PM: Too late to cancel S3. P\n' > "$S/log/kmsg.log"
  PATH="$T/tb:$PATH" GBOS_SYSFS_ROOT="$S/sys" GBOS_SLEEP_LOOPS=20 sh "$ROOT/usb/sleepdiag.sh" "$S/log/sleep-test.txt" "$2"
  cat "$S/log/sleep-test.txt" "$S/trace" > "$T/out"
}
sleeps test80 7 '#80 SMP' 0 999
[ "$(grep -c released "$S/trace")" = 7 ] || fail "expected 7 sleeps"
[ "$(grep -c ' released 18[5-7][0-9][0-9] minute [012] alarm +10 lock gbos_sleeptest 90000000000$' "$S/trace")" = 7 ] ||
  fail "a sleep at the wrong time, without its alarm, or without the lock before it"
[ "$(grep -c ' minute 2 ' "$S/trace")" -ge 2 ] || fail "no sleep across a full minute"
[ "$(awk '/released/ { print $1; exit }' "$S/trace")" -gt 103210 ] || fail "began before the screen was off"
[ "$(cat "$S/sys/class/rtc/rtc0/wakealarm")" = 0 ] && [ "$(cat "$S/sys/power/wake_unlock")" = gbos_sleeptest ] || fail "alarm or lock left behind"
grep -q "sleep test: ended after 7 sleeps in 7 tries. Timers that came too late to cancel one: 2" "$T/out" || fail "summary"
# the lid is opened after 2 sleeps
sleeps test81 7 '#81 SMP' 0 2
grep -q "sleep test: ended after 2 sleeps in 2 tries" "$T/out" || fail "did not stop when the screen came on"
# something else keeps the system awake: no endless test, and the log names it
sleeps test82 2 '#82 SMP' 1 999
grep -q "sleep test: ended after 0 sleeps in 4 tries" "$T/out" || fail "busy system"
grep -q "sleep test: try 1 did not sleep" "$T/out" && grep -q "eventpoll active_for_ms=4200" "$T/out" || fail "the reason is not logged"

# 3) wiring
grep -q 'service gbos_sleeptest /system/bin/sh /postinstall/gbos/sleepdiag.sh /postinstall/gbos/logs/boot-$N/sleep-test.txt $GBOS_SLEEP_TEST$' \
  "$ROOT/usb/hook.sh" || fail "test service"
grep -q '^\$GBOS_SLEEPTEST_START$' "$ROOT/usb/hook.sh" || fail "test start line"
sed -n '/^service gbos_sleeptest/,/^$/p' "$ROOT/usb/hook.sh" > "$T/service"
grep -q 'seclabel u:r:shell:s0' "$T/service" && grep -q '^    disabled$' "$T/service" || fail "test service: seclabel or disabled"
# the hook's own lines: only a whole number above 0 starts the test, and only if no earlier boot has begun one with this kernel
sed -n '/^  # SLEEP_TEST=N/,/^  esac$/p' "$ROOT/usb/hook.sh" > "$T/part.sh"; [ -s "$T/part.sh" ] || fail "no SLEEP_TEST in hook.sh"
mkdir -p "$T/g/logs/boot-1" "$T/g/logs/boot-2"
queued() { (log() { :; }; PATH="$T/tb:$PATH"; S=$T/$1; export S; SLEEP_TEST=$2; G=$T/g; . "$T/part.sh"; echo "$GBOS_SLEEP_TEST:$GBOS_SLEEPTEST_START"); }
for v in '' 0 00 45x '4 5' -3; do [ "$(queued test80 "$v")" = 0: ] || fail "SLEEP_TEST='$v' starts a test"; done
yes45='45:    start gbos_sleeptest'
[ "$(queued test80 45)" = "$yes45" ] || fail "the test does not start"
head -n 1 "$T/test80/log/sleep-test.txt" > "$T/g/logs/boot-1/sleep-test.txt"
[ "$(queued test80 45)" = "$yes45" ] || fail "no test although the lid was never closed in the earlier boot"
head -n 2 "$T/test80/log/sleep-test.txt" > "$T/g/logs/boot-2/sleep-test.txt"	# crashed in the first sleep
[ "$(queued test80 45)" = 0: ] || fail "a second test of the same kernel"
[ "$(queued test81 45)" = "$yes45" ] || fail "no test of a new kernel"
grep -q '^#SLEEP_TEST=45$' "$ROOT/usb/gbos.cfg" || fail "gbos.cfg does not explain SLEEP_TEST, or it is on by default"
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
