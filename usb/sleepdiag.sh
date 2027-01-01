#!/system/bin/sh
# What keeps the system awake after the screen goes off (log logs/boot-N/sleep.txt). hook.sh starts it (service
# gbos_sleepdiag) at boot_completed; SLEEP_DIAG=0 in gbos.cfg turns it off.
#   sleepdiag.sh LOG [SLEEPS]
# Every GBOS_SLEEP_POLL s (10) it reads PowerManager's wakefulness. While the screen is off and the kernel has not
# suspended since it went off (/sys/power/suspend_stats/success unchanged), it records, GBOS_SLEEP_FIRST s (60) after
# the screen-off and then every GBOS_SLEEP_EVERY s (300), at most GBOS_SLEEP_MAX_DUMPS (8) times per screen-off:
#   PowerManager's wake locks and suspend blockers (dumpsys power), the native wake locks held (dumpsys
#   suspend_control_internal), the active kernel wakeup sources (/sys/class/wakeup), the running jobs (dumpsys
#   jobscheduler: a job holds JobScheduler's wake lock until it finishes or times out, boot-43's 30 min) and the
#   kernel's suspend statistics. Screen on again: how long it was off and how many kernel suspends happened, and how
#   long the SoC was in S0ix meanwhile (ACPI LPIT system residency; pmc_core's SLP_S0 residency). Suspended without S0ix
#   time = something kept the SoC out of its deepest state: then pmc_core's per-IP substate requirements are recorded.
# On an Apple T2 Mac hook.sh also turns on the kernel's per-device suspend timings (pm_print_times, in kmsg.log). They are thousands of
# lines per sleep, so they are turned off here after GBOS_SLEEP_TIMES (5) suspends.
#
# With SLEEPS (SLEEP_TEST in gbos.cfg, service gbos_sleeptest, log sleep-test.txt) it runs a test instead, for a laptop that does not always
# survive its sleep (docs/apple-t2.md). Once the screen is off, the system sleeps that many times, three times a minute, and the clock chip
# wakes it each time. Every third sleep begins 1.5 s before a full minute, so that Android's clock tick comes while the devices are being
# switched off. Opening the lid ends the test.
# Android's shell is mksh: no "|" inside ${...} patterns here.

SD_OUT=${1:-/postinstall/gbos/logs/sleep.txt}
SD_SYS=${GBOS_SYSFS_ROOT:-/sys}
SD_POLL=${GBOS_SLEEP_POLL:-10}
SD_FIRST=${GBOS_SLEEP_FIRST:-60}
SD_EVERY=${GBOS_SLEEP_EVERY:-300}
SD_MAX=${GBOS_SLEEP_MAX_DUMPS:-8}
SD_TIMES=${GBOS_SLEEP_TIMES:-5}
SD_DBG=${GBOS_DEBUGFS:-/sys/kernel/debug}
SD_LOOPS=${GBOS_SLEEP_LOOPS:-0}		# tests: stop after this many polls (0 = never)
SD_TEST=${2:-0}

sd_log() { echo "$(date '+%H:%M:%S') $*" >> "$SD_OUT"; }

# Seconds since boot, suspended time included (/proc/uptime is CLOCK_BOOTTIME).
sd_now() { awk '{ printf "%d\n", $1 }' "${GBOS_PROC_UPTIME:-/proc/uptime}" 2>/dev/null; }

sd_stop_times() {
  [ "$(cat "$SD_SYS/power/pm_print_times" 2>/dev/null)" = 1 ] && [ "$(sd_suspends)" -ge "$SD_TIMES" ] || return 0
  echo 0 > "$SD_SYS/power/pm_print_times" && sd_log "per-device suspend timings off after $(sd_suspends) suspends"
}

sd_wakefulness() {
  dumpsys power 2>/dev/null | sed -n 's/^ *mWakefulness=\([A-Za-z]*\).*/\1/p' | head -n 1
}

sd_suspends() {
  _s=$(cat "$SD_SYS/power/suspend_stats/success" 2>/dev/null)
  echo "${_s:-0}"
}

# S0ix residency so far in microseconds: "LPIT SLP_S0" ("-" where the counter does not exist). LPIT comes from the ACPI
# table (no driver needed); SLP_S0 from intel_pmc_core (kernel #65+), in debugfs (mounted here if it is not yet).
sd_s0ix() {
  [ -d "$SD_DBG/pmc_core" ] || [ "${GBOS_SLEEP_NO_MOUNT:-0}" = 1 ] || mount -t debugfs debugfs "$SD_DBG" 2>/dev/null
  _l=$(cat "$SD_SYS/devices/system/cpu/cpuidle/low_power_idle_system_residency_us" 2>/dev/null)
  _p=$(cat "$SD_DBG/pmc_core/slp_s0_residency_usec" 2>/dev/null)
  echo "${_l:--} ${_p:--}"
}

# "+N ms" between two sd_s0ix values, or "n/a". awk: the microsecond counters pass 2^31 after 36 min, beyond
# mksh's 32-bit arithmetic.
sd_delta_ms() {
  case "$1$2" in *-*) echo "n/a" ;; *) awk -v a="$1" -v b="$2" 'BEGIN { printf "+%d ms\n", (b - a) / 1000 }' ;; esac
}

# "name active_for_ms total_ms prevent_suspend_ms" for each wakeup source active now (active_since is non-zero).
sd_kernel_active() {
  for _w in "$SD_SYS"/class/wakeup/wakeup*; do
    [ -r "$_w/active_since" ] || continue
    _a=$(cat "$_w/active_since" 2>/dev/null)
    [ -n "$_a" ] && [ "$_a" != 0 ] || continue
    echo "  $(cat "$_w/name" 2>/dev/null) active_for_ms=$_a total_ms=$(cat "$_w/total_time" 2>/dev/null) prevent_suspend_ms=$(cat "$_w/prevent_suspend_time" 2>/dev/null)"
  done
}

# A dumpsys section: from the line matching $2 to the first blank line, at most $3 lines.
sd_section() {
  awk -v start="$2" -v max="$3" '
    !on && index($0, start) { on = 1 }
    on { if ($0 ~ /^[ \t]*$/ || n >= max) exit; print; n++ }
  ' "$1"
}

sd_dump() {
  _t=${GBOS_SLEEP_TMP:-/dev/gbos-sleepdiag}
  mkdir -p "$_t" 2>/dev/null
  dumpsys power > "$_t/power" 2>&1
  dumpsys jobscheduler > "$_t/jobs" 2>&1
  {
    echo "$(date '+%H:%M:%S') ---- $1"
    echo " PowerManager:"
    sd_section "$_t/power" "Wake Locks: size=" 40
    sd_section "$_t/power" "Suspend Blockers: size=" 20
    echo " native wake locks (suspend_control_internal, active):"
    dumpsys suspend_control_internal 2>&1 | grep -i -E "active|blocker" | grep -v -i -E "inactive|active_count=0" | head -n 30
    echo " kernel wakeup sources active now:"
    sd_kernel_active
    echo " running jobs:"
    sd_section "$_t/jobs" "Active jobs:" 30
    echo " suspend stats: success=$(sd_suspends) fail=$(cat "$SD_SYS/power/suspend_stats/fail" 2>/dev/null) last_failed_dev=$(cat "$SD_SYS/power/suspend_stats/last_failed_dev" 2>/dev/null) last_failed_errno=$(cat "$SD_SYS/power/suspend_stats/last_failed_errno" 2>/dev/null)"
  } >> "$SD_OUT" 2>&1
  rm -f "$_t/power" "$_t/jobs"
}

# This lock keeps the system awake between the sleeps of the test. It expires after 90 s (in ns), in case the script dies.
sd_hold() { echo "gbos_sleeptest 90000000000" > "$SD_SYS/power/wake_lock"; }
sd_release() { echo gbos_sleeptest > "$SD_SYS/power/wake_unlock"; }

# Wait for second 18.5, 38.5 or 58.5 (at most 0.3 s late). 585 = tenths of a second in this minute; "1085 - 1000" because 085 would be octal.
sd_slot() {
  while :; do
    _t=$(date +%S%N); _t=$((1${_t%????????} - 1000)); _t=$(((385 - _t % 200) % 200))
    case "$_t" in 0|199|198) return ;; esac
    sleep "$((_t / 10)).$((_t % 10))"
  done
}

sd_test() {
  _rtc=$SD_SYS/class/rtc/rtc0/wakealarm; _n=0; _try=0
  sd_log "sleep test: begins when the screen goes off"
  while :; do
    sd_hold
    case "$(sd_wakefulness)" in Asleep|Dozing) break ;; esac
    sleep "$SD_POLL"
  done
  sd_log "sleep test: $SD_TEST sleeps, kernel $(uname -v)"	# hook.sh looks for this line
  while [ "$_n" -lt "$SD_TEST" ] && [ "$_try" -lt $((SD_TEST * 2)) ] && [ "$(sd_wakefulness)" != Awake ]; do
    _try=$((_try + 1)); _b=$(sd_suspends); _i=0
    sd_hold; sync; sd_slot
    echo 0 > "$_rtc"; echo +10 > "$_rtc"
    sd_release
    # At most 5 s awake (this loop stands still during the sleep). Then hold the lock at once: another sleep would have no alarm.
    while [ "$(sd_suspends)" = "$_b" ] && [ "$_i" -lt 100 ]; do sleep 0.05; _i=$((_i + 1)); done
    sd_hold
    if [ "$(sd_suspends)" != "$_b" ]; then
      _n=$((_n + 1))
    else
      sd_log "sleep test: try $_try did not sleep. Active kernel wakeup sources:"
      sd_kernel_active | grep -v gbos_sleeptest >> "$SD_OUT"
    fi
  done
  echo 0 > "$_rtc"; sd_release
  sd_log "sleep test: ended after $_n sleeps in $_try tries. Timers that came too late to cancel one: $(grep -c 'Too late to cancel S3' "${SD_OUT%/*}/kmsg.log")"
  sync
}

[ "${GBOS_SLEEPDIAG_LIB:-0}" = 1 ] && return 0 2>/dev/null
[ "$SD_TEST" = 0 ] || { sd_test; exit 0; }

sd_log "sleep diagnostics: first record ${SD_FIRST} s after a screen-off without a kernel suspend, then every ${SD_EVERY} s (max ${SD_MAX})"
sd_state=Awake; sd_off=0; sd_s0=0; sd_next=0; sd_dumps=0; sd_loop=0
while :; do
  sd_stop_times
  sd_w=$(sd_wakefulness)
  [ -n "$sd_w" ] || sd_w=$sd_state
  sd_t=$(sd_now)
  if [ "$sd_w" != Awake ] && [ "$sd_state" = Awake ]; then
    sd_off=$sd_t; sd_s0=$(sd_suspends); sd_next=$SD_FIRST; sd_dumps=0; sd_r0=$(sd_s0ix)
    sd_log "screen off ($sd_w); kernel suspends so far: $sd_s0"
  elif [ "$sd_w" = Awake ] && [ "$sd_state" != Awake ]; then
    sd_n=$(( $(sd_suspends) - sd_s0 ))
    sd_log "screen on after $((sd_t - sd_off)) s off; kernel suspends meanwhile: $sd_n"
    set -- ${sd_r0:-- -} $(sd_s0ix)
    sd_lpit=$(sd_delta_ms "$1" "$3"); sd_slp=$(sd_delta_ms "$2" "$4")
    sd_log "S0ix meanwhile: LPIT system residency $sd_lpit, pmc_core SLP_S0 $sd_slp"
    if [ "$sd_n" -gt 0 ] && { [ "$sd_lpit" = "+0 ms" ] || [ "$sd_slp" = "+0 ms" ]; }; then
      sd_log "suspended without reaching S0ix; pmc_core substate requirements (IP blocks not ready keep the SoC out):"
      if [ -r "$SD_DBG/pmc_core/substate_requirements" ]; then
        head -n 120 "$SD_DBG/pmc_core/substate_requirements" >> "$SD_OUT" 2>&1
      else
        echo "  (no $SD_DBG/pmc_core/substate_requirements)" >> "$SD_OUT"
      fi
    fi
  elif [ "$sd_w" != Awake ] && [ "$sd_dumps" -lt "$SD_MAX" ] && [ $((sd_t - sd_off)) -ge "$sd_next" ]; then
    if [ "$(sd_suspends)" = "$sd_s0" ]; then
      sd_dump "screen off $((sd_t - sd_off)) s, no kernel suspend yet"
      sd_dumps=$((sd_dumps + 1))
    fi
    sd_next=$((sd_next + SD_EVERY))
  fi
  sd_state=$sd_w
  sd_loop=$((sd_loop + 1))
  [ "$SD_LOOPS" != 0 ] && [ "$sd_loop" -ge "$SD_LOOPS" ] && break
  sleep "$SD_POLL"
done
