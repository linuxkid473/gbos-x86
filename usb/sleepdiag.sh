#!/system/bin/sh
# What keeps the system awake after the screen goes off (log logs/boot-N/sleep.txt). hook.sh starts it (service
# gbos_sleepdiag) at boot_completed; SLEEP_DIAG=0 in gbos.cfg turns it off.
#   sleepdiag.sh LOG
# Every GBOS_SLEEP_POLL s (10) it reads PowerManager's wakefulness. While the screen is off and the kernel has not
# suspended since it went off (/sys/power/suspend_stats/success unchanged), it records, GBOS_SLEEP_FIRST s (60) after
# the screen-off and then every GBOS_SLEEP_EVERY s (300), at most GBOS_SLEEP_MAX_DUMPS (8) times per screen-off:
#   PowerManager's wake locks and suspend blockers (dumpsys power), the native wake locks held (dumpsys
#   suspend_control_internal), the active kernel wakeup sources (/sys/class/wakeup), the running jobs (dumpsys
#   jobscheduler: a job holds JobScheduler's wake lock until it finishes or times out, boot-43's 30 min) and the
#   kernel's suspend statistics. Screen on again: how long it was off and how many kernel suspends happened.
# Android's shell is mksh: no "|" inside ${...} patterns here.

SD_OUT=${1:-/postinstall/gbos/logs/sleep.txt}
SD_SYS=${GBOS_SYSFS_ROOT:-/sys}
SD_POLL=${GBOS_SLEEP_POLL:-10}
SD_FIRST=${GBOS_SLEEP_FIRST:-60}
SD_EVERY=${GBOS_SLEEP_EVERY:-300}
SD_MAX=${GBOS_SLEEP_MAX_DUMPS:-8}
SD_LOOPS=${GBOS_SLEEP_LOOPS:-0}		# tests: stop after this many polls (0 = never)

sd_log() { echo "$(date '+%H:%M:%S') $*" >> "$SD_OUT"; }

# Seconds since boot, suspended time included (/proc/uptime is CLOCK_BOOTTIME).
sd_now() { awk '{ printf "%d\n", $1 }' "${GBOS_PROC_UPTIME:-/proc/uptime}" 2>/dev/null; }

sd_wakefulness() {
  dumpsys power 2>/dev/null | sed -n 's/^ *mWakefulness=\([A-Za-z]*\).*/\1/p' | head -n 1
}

sd_suspends() {
  _s=$(cat "$SD_SYS/power/suspend_stats/success" 2>/dev/null)
  echo "${_s:-0}"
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

[ "${GBOS_SLEEPDIAG_LIB:-0}" = 1 ] && return 0 2>/dev/null

sd_log "sleep diagnostics: first record ${SD_FIRST} s after a screen-off without a kernel suspend, then every ${SD_EVERY} s (max ${SD_MAX})"
sd_state=Awake; sd_off=0; sd_s0=0; sd_next=0; sd_dumps=0; sd_loop=0
while :; do
  sd_w=$(sd_wakefulness)
  [ -n "$sd_w" ] || sd_w=$sd_state
  sd_t=$(sd_now)
  if [ "$sd_w" != Awake ] && [ "$sd_state" = Awake ]; then
    sd_off=$sd_t; sd_s0=$(sd_suspends); sd_next=$SD_FIRST; sd_dumps=0
    sd_log "screen off ($sd_w); kernel suspends so far: $sd_s0"
  elif [ "$sd_w" = Awake ] && [ "$sd_state" != Awake ]; then
    sd_log "screen on after $((sd_t - sd_off)) s off; kernel suspends meanwhile: $(( $(sd_suspends) - sd_s0 ))"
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
