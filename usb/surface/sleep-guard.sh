#!/system/bin/sh
# sleep-guard.sh: Lid & Sleep Guard + Power Profile Daemon for Surface Laptop 7 (Intel Lunar Lake) on gbOS86
# Manages lid close / open events, prevents unhandled s2idle sleep freezes,
# and dynamically optimizes Intel P-state / EPP power profiles.

# Exit immediately on non-Surface hardware
if ! grep -qi 'Surface' /sys/class/dmi/id/product_name 2>/dev/null; then
    exit 0
fi

PROFILE_FILE="/data/local/tmp/gbos_surface_power_profile"
KSU_PROFILE_FILE="/data/adb/modules/gbos_surface_touchpad_fix/active_profile"

if [ -f "$KSU_PROFILE_FILE" ]; then
    PROFILE_FILE="$KSU_PROFILE_FILE"
elif [ ! -f "$PROFILE_FILE" ]; then
    echo "balance_performance" > "$PROFILE_FILE" 2>/dev/null
fi
chmod 0666 "$PROFILE_FILE" 2>/dev/null

# Ensure sysfs nodes are readable by non-root Android apps
chmod 0644 /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference 2>/dev/null
chmod 0644 /sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq 2>/dev/null
chmod 0644 /sys/devices/system/cpu/cpu*/cpufreq/scaling_max_freq 2>/dev/null
chmod 0644 /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor 2>/dev/null
chmod 0644 /sys/devices/system/cpu/intel_pstate/* 2>/dev/null
chmod 0644 /sys/firmware/acpi/platform_profile 2>/dev/null
chmod 0644 /sys/class/power_supply/*/capacity /sys/class/power_supply/*/status /sys/class/power_supply/*/power_now /sys/class/power_supply/*/current_now /sys/class/power_supply/*/voltage_now 2>/dev/null

IS_SP9_HYBRID=0
P_CORES=""
E_CORES=""
E_CPUSET=""
ALL_CPUSET=""
if grep -qx 'Surface Pro 9' /sys/class/dmi/id/product_name 2>/dev/null; then
  _min_h=99999999; _max_h=0
  for _c in /sys/devices/system/cpu/cpu[0-9]*; do
    [ -r "$_c/cpufreq/cpuinfo_max_freq" ] || continue
    _h=$(cat "$_c/cpufreq/cpuinfo_max_freq" 2>/dev/null)
    [ -n "$_h" ] || continue
    [ "$_h" -lt "$_min_h" ] && _min_h=$_h
    [ "$_h" -gt "$_max_h" ] && _max_h=$_h
  done
  if [ "$_max_h" -gt "$_min_h" ]; then
    IS_SP9_HYBRID=1
    for _c in /sys/devices/system/cpu/cpu[0-9]*; do
      _id=${_c##*/cpu}
      _h=$(cat "$_c/cpufreq/cpuinfo_max_freq" 2>/dev/null)
      [ -n "$_h" ] || continue
      if [ "$_h" -eq "$_max_h" ]; then
        P_CORES="$P_CORES $_id"
      else
        E_CORES="$E_CORES $_id"
      fi
    done
    # Compute compact cpuset ranges (on SP9 i5-1235U: P=0-3, E=4-11, ALL=0-11)
    _e_lo=999; _e_hi=0
    for _i in $E_CORES; do
      [ "$_i" -lt "$_e_lo" ] && _e_lo=$_i
      [ "$_i" -gt "$_e_hi" ] && _e_hi=$_i
    done
    _a_hi=$(( $(echo $P_CORES $E_CORES | wc -w) - 1 ))
    E_CPUSET="${_e_lo}-${_e_hi}"
    ALL_CPUSET="0-${_a_hi}"
  fi
fi

EXPECTED_P_EPP=""
apply_cpu_profile() {
  mode="$1"
  if [ "$IS_SP9_HYBRID" = "1" ]; then
    case "$mode" in
      power)
        gov="powersave"; p_epp="power"; e_epp="power"
        p_max="1300000"; e_max="1800000"
        no_turbo="1"; max_pct="50"; plat="balanced"
        top_cs="$E_CPUSET"
        ;;
      balance_power)
        gov="powersave"; p_epp="balance_power"; e_epp="balance_power"
        p_max="3200000"; e_max="2600000"
        no_turbo="0"; max_pct="85"; plat="balanced"
        top_cs="$ALL_CPUSET"
        ;;
      performance)
        gov="performance"; p_epp="performance"; e_epp="performance"
        p_max="4400000"; e_max="3300000"
        no_turbo="0"; max_pct="100"; plat="performance"
        top_cs="$ALL_CPUSET"
        ;;
      *)
        gov="powersave"; p_epp="balance_performance"; e_epp="balance_power"
        p_max="3800000"; e_max="3300000"
        no_turbo="0"; max_pct="85"; plat="balanced"
        top_cs="$ALL_CPUSET"
        ;;
    esac
    EXPECTED_P_EPP="$p_epp"
    for _id in $P_CORES $E_CORES; do
      echo "$gov" > "/sys/devices/system/cpu/cpu${_id}/cpufreq/scaling_governor" 2>/dev/null
    done
    if [ "$no_turbo" = "0" ]; then
      echo 0 > /sys/devices/system/cpu/intel_pstate/no_turbo 2>/dev/null
      echo "$max_pct" > /sys/devices/system/cpu/intel_pstate/max_perf_pct 2>/dev/null
    fi
    for _id in $P_CORES; do
      echo "$p_max" > "/sys/devices/system/cpu/cpu${_id}/cpufreq/scaling_max_freq" 2>/dev/null
    done
    for _id in $E_CORES; do
      echo "$e_max" > "/sys/devices/system/cpu/cpu${_id}/cpufreq/scaling_max_freq" 2>/dev/null
    done
    if [ "$no_turbo" = "1" ]; then
      echo "$max_pct" > /sys/devices/system/cpu/intel_pstate/max_perf_pct 2>/dev/null
      echo 1 > /sys/devices/system/cpu/intel_pstate/no_turbo 2>/dev/null
    fi
    for _id in $P_CORES; do
      echo "$p_epp" > "/sys/devices/system/cpu/cpu${_id}/cpufreq/energy_performance_preference" 2>/dev/null
    done
    for _id in $E_CORES; do
      echo "$e_epp" > "/sys/devices/system/cpu/cpu${_id}/cpufreq/energy_performance_preference" 2>/dev/null
    done
    [ -w /sys/firmware/acpi/platform_profile ] && echo "$plat" > /sys/firmware/acpi/platform_profile 2>/dev/null
    # Route background/foreground to all E-cores (4-11); keep top-app on E-cores under battery/power modes.
    for _cs in background system-background restricted foreground foreground_window; do
      [ -w "/dev/cpuset/${_cs}/cpus" ] && echo "$E_CPUSET" > "/dev/cpuset/${_cs}/cpus" 2>/dev/null
    done
    for _cs in top-app camera-daemon; do
      [ -w "/dev/cpuset/${_cs}/cpus" ] && echo "$top_cs" > "/dev/cpuset/${_cs}/cpus" 2>/dev/null
    done
    return 0
  fi

  case "$mode" in
    power)
      gov="powersave"
      epp="power"
      max_freq="1200000"
      no_turbo="1"
      max_pct="30"
      plat="low-power"
      ;;
    balance_power)
      gov="powersave"
      epp="balance_power"
      max_freq="2200000"
      no_turbo="1"
      max_pct="55"
      plat="balanced"
      ;;
    balance_performance)
      gov="powersave"
      epp="balance_performance"
      max_freq="3800000"
      no_turbo="0"
      max_pct="85"
      plat="balanced"
      ;;
    performance)
      gov="performance"
      epp="performance"
      max_freq="4900000"
      no_turbo="0"
      max_pct="100"
      plat="performance"
      ;;
    *)
      gov="powersave"
      epp="balance_performance"
      max_freq="3800000"
      no_turbo="0"
      max_pct="85"
      plat="balanced"
      ;;
  esac

  # 1. Set scaling_governor
  for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
    echo "$gov" > "$g" 2>/dev/null
  done

  # 2. Set frequency cap and turbo state
  if [ "$no_turbo" = "0" ]; then
    echo 0 > /sys/devices/system/cpu/intel_pstate/no_turbo 2>/dev/null
    echo "$max_pct" > /sys/devices/system/cpu/intel_pstate/max_perf_pct 2>/dev/null
  fi
  for m in /sys/devices/system/cpu/cpu*/cpufreq/scaling_max_freq; do
    echo "$max_freq" > "$m" 2>/dev/null
  done
  if [ "$no_turbo" = "1" ]; then
    echo "$max_pct" > /sys/devices/system/cpu/intel_pstate/max_perf_pct 2>/dev/null
    echo 1 > /sys/devices/system/cpu/intel_pstate/no_turbo 2>/dev/null
  fi

  # 3. Set energy_performance_preference
  for e in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do
    echo "$epp" > "$e" 2>/dev/null
  done

  if [ -w /sys/firmware/acpi/platform_profile ]; then
    echo "$plat" > /sys/firmware/acpi/platform_profile 2>/dev/null
  fi
}

sync_app_desired_files() {
  target_prof="$1"
  for pkg_dir in /data/user/10/com.gbos.surfacepower /data/user/0/com.gbos.surfacepower; do
    [ -d "$pkg_dir" ] || continue
    app_dir="$pkg_dir/files"
    mkdir -p "$app_dir" 2>/dev/null
    owner=$(stat -c "%u:%g" "$pkg_dir" 2>/dev/null)
    req_file="$app_dir/desired_profile.txt"
    echo "$target_prof" > "$req_file" 2>/dev/null
    [ -n "$owner" ] && chown "$owner" "$app_dir" "$req_file" 2>/dev/null
    chcon --reference="$pkg_dir" "$app_dir" "$req_file" 2>/dev/null
    chmod 0777 "$app_dir" 2>/dev/null
    chmod 0666 "$req_file" 2>/dev/null
  done
}

sync_app_desired_refresh() {
  target_rr="$1"
  [ -n "$target_rr" ] || return 0
  for pkg_dir in /data/user/10/com.gbos.surfacepower /data/user/0/com.gbos.surfacepower; do
    [ -d "$pkg_dir" ] || continue
    app_dir="$pkg_dir/files"
    mkdir -p "$app_dir" 2>/dev/null
    owner=$(stat -c "%u:%g" "$pkg_dir" 2>/dev/null)
    rr_file="$app_dir/desired_refresh.txt"
    echo "$target_rr" > "$rr_file" 2>/dev/null
    [ -n "$owner" ] && chown "$owner" "$app_dir" "$rr_file" 2>/dev/null
    chcon --reference="$pkg_dir" "$app_dir" "$rr_file" 2>/dev/null
    chmod 0777 "$app_dir" 2>/dev/null
    chmod 0666 "$rr_file" 2>/dev/null
  done
}

clear_app_desired_refresh() {
  for pkg_dir in /data/user/10/com.gbos.surfacepower /data/user/0/com.gbos.surfacepower; do
    rm -f "$pkg_dir/files/desired_refresh.txt" 2>/dev/null
  done
}

current_android_user() {
  _u=$(am get-current-user 2>/dev/null | tr -d ' \r\n')
  case "$_u" in
    ''|*[!0-9]*) echo "10" ;;
    *) echo "$_u" ;;
  esac
}

apply_peak_refresh_rate() {
  _mode="$1"
  _au=$(current_android_user)
  _users="$_au"
  [ "$_au" = "0" ] || _users="$_au 0"
  for _u in $_users; do
    if [ "$_mode" = "unset" ]; then
      settings --user "$_u" delete system peak_refresh_rate 2>/dev/null
    else
      settings --user "$_u" put system peak_refresh_rate "${_mode}.0" 2>/dev/null
    fi
  done
}

# Safeguard: if SAM timed out (-ETIMEDOUT) on warm reboot, rebind unbound MSHW0084 serdev to surface_serial_hub
if [ -w /sys/bus/serial/drivers/surface_serial_hub/bind ]; then
  for _sdev in /sys/bus/serial/devices/*; do
    [ -e "$_sdev" ] || continue
    [ -e "$_sdev/driver" ] && continue
    case "$(cat "$_sdev/modalias" 2>/dev/null)" in
      acpi:MSHW0084:*)
        _sname=${_sdev##*/}
        for _sam_try in 1 2 3; do
          echo "$_sname" > /sys/bus/serial/drivers/surface_serial_hub/bind 2>/dev/null && break
          sleep 2
        done
        ;;
    esac
  done
fi

# Surface Pro 8 (Tiger Lake) and Surface Pro 9 (Alder Lake, with pcie_port_pm=off + balanced profile)
# support real s2idle suspend cleanly once ithc is hidraw-only;
# only hold gbos_nos2idle on other Surface models (e.g. Surface Laptop 7 Lunar Lake).
# Only with that driver loaded (kernel/surface/sp8-ithc-hidraw.patch): a kernel without it keeps the wake lock, as before.
ALLOW_S2IDLE=0
if grep -qx 'Surface Pro 8' /sys/class/dmi/id/product_name 2>/dev/null && [ -d /sys/module/ithc ]; then
  ALLOW_S2IDLE=1
elif grep -qx 'Surface Pro 9' /sys/class/dmi/id/product_name 2>/dev/null && [ -d /sys/module/ithc ] && grep -qw 'pcie_port_pm=off' /proc/cmdline 2>/dev/null; then
  ALLOW_S2IDLE=1
fi
if [ "$ALLOW_S2IDLE" = "1" ]; then
  echo "gbos_nos2idle" > /sys/power/wake_unlock 2>/dev/null
else
  echo "gbos_nos2idle" > /sys/power/wake_lock 2>/dev/null
fi
settings put global lid_behavior 1 2>/dev/null

# Check if User 10 already requested a profile before daemon restart (skip while Battery Saver is active)
_init_bs=$(settings get global low_power 2>/dev/null | tr -d ' \r\n')
if [ "$_init_bs" != "1" ] && [ -f /data/user/10/com.gbos.surfacepower/files/desired_profile.txt ]; then
  u10_prof=$(cat /data/user/10/com.gbos.surfacepower/files/desired_profile.txt 2>/dev/null | tr -d ' \r\n')
  case "$u10_prof" in
    power|balance_power|balance_performance|performance)
      echo "$u10_prof" > "$PROFILE_FILE" 2>/dev/null
      ;;
  esac
fi

active_profile=$(cat "$PROFILE_FILE" 2>/dev/null | tr -d ' \r\n')
if [ -z "$active_profile" ]; then
  if [ "$IS_SP9_HYBRID" = "1" ] && [ "$(cat /sys/class/power_supply/ADP1/online 2>/dev/null)" = "0" ]; then
    active_profile="balance_power"
  else
    active_profile="balance_performance"
  fi
fi
sync_app_desired_files "$active_profile"
apply_cpu_profile "$active_profile"
last_applied_profile="$active_profile"
last_ac_online=$(cat /sys/class/power_supply/ADP1/online 2>/dev/null | tr -d ' \r\n')

last_lid="open"
saved_brt=26786
last_applied_rr=""
bs_active=0
bs_saved_profile=""
bs_saved_rr=""

while true; do
  [ "$ALLOW_S2IDLE" = "0" ] && echo "gbos_nos2idle" > /sys/power/wake_lock 2>/dev/null

  # After s2idle resume, ithc tears down and recreates /dev/hidraw*; kill any iptsd still
  # blocked on a deleted hidraw fd immediately so iptsd-run.sh restarts it in <1s.
  for _p in $(pidof iptsd 2>/dev/null); do
    for _fd in "/proc/$_p/fd"/*; do
      case "$(readlink "$_fd" 2>/dev/null)" in
        /dev/hidraw*"(deleted)")
          kill -9 "$_p" 2>/dev/null
          break
          ;;
      esac
    done
  done

  # Link Android Battery Saver (low_power=1) to hardware low-power + 60 Hz.
  # Only transition on explicit "1" / "0" so transient settings failures never flap state.
  bs_now=$(settings get global low_power 2>/dev/null | tr -d ' \r\n')
  if [ "$bs_now" = "1" ] && [ "$bs_active" != "1" ]; then
    bs_saved_profile="$active_profile"
    bs_saved_rr="$last_applied_rr"
    if [ -z "$bs_saved_rr" ]; then
      _au=$(current_android_user)
      _cur_peak=$(settings --user "$_au" get system peak_refresh_rate 2>/dev/null | tr -d ' \r\n')
      case "$_cur_peak" in
        60|60.*) bs_saved_rr="60" ;;
        120|120.*) bs_saved_rr="120" ;;
        *) bs_saved_rr="unset" ;;
      esac
    fi
    bs_active=1
    active_profile="power"
    apply_cpu_profile "$active_profile"
    last_applied_profile="$active_profile"
    sync_app_desired_files "$active_profile"
    if [ "$last_applied_rr" != "60" ]; then
      apply_peak_refresh_rate "60"
      last_applied_rr="60"
    fi
    sync_app_desired_refresh "60"
  elif [ "$bs_now" = "0" ] && [ "$bs_active" = "1" ]; then
    bs_active=0
    active_profile="${bs_saved_profile:-balance_performance}"
    if [ "$last_lid" != "closed" ]; then
      apply_cpu_profile "$active_profile"
      last_applied_profile="$active_profile"
    fi
    sync_app_desired_files "$active_profile"
    if [ "$bs_saved_rr" = "unset" ] || [ -z "$bs_saved_rr" ]; then
      apply_peak_refresh_rate "unset"
      last_applied_rr=""
      clear_app_desired_refresh
    else
      apply_peak_refresh_rate "$bs_saved_rr"
      last_applied_rr="$bs_saved_rr"
      sync_app_desired_refresh "$bs_saved_rr"
    fi
  fi

  # Check if companion app requested a profile change
  for pkg_dir in /data/user/10/com.gbos.surfacepower /data/user/0/com.gbos.surfacepower; do
    [ -d "$pkg_dir" ] || continue
    app_dir="$pkg_dir/files"
    if [ ! -d "$app_dir" ]; then
      mkdir -p "$app_dir" 2>/dev/null
      owner=$(stat -c "%u:%g" "$pkg_dir" 2>/dev/null)
      [ -n "$owner" ] && chown "$owner" "$app_dir" 2>/dev/null
      chcon --reference="$pkg_dir" "$app_dir" 2>/dev/null
      chmod 0777 "$app_dir" 2>/dev/null
    fi
    rr_file="$app_dir/desired_refresh.txt"
    if [ -f "$rr_file" ]; then
      rr=$(tr -d ' \r\n' < "$rr_file" 2>/dev/null)
      case "$rr" in
        60|120)
          if [ "$rr" != "$last_applied_rr" ]; then
            apply_peak_refresh_rate "$rr"
            last_applied_rr="$rr"
            [ "$bs_active" = "1" ] && bs_saved_rr="$rr"
            sync_app_desired_refresh "$rr"
          fi
          ;;
      esac
    fi
    req_file="$app_dir/desired_profile.txt"
    if [ -f "$req_file" ]; then
      req=$(cat "$req_file" 2>/dev/null | tr -d ' \r\n')
      case "$req" in
        power|balance_power|balance_performance|performance)
          if [ "$req" != "$active_profile" ]; then
            active_profile="$req"
            [ "$bs_active" = "1" ] && bs_saved_profile="$req"
            echo "$active_profile" > "$PROFILE_FILE" 2>/dev/null
            sync_app_desired_files "$active_profile"
            break
          fi
          ;;
      esac
    else
      sync_app_desired_files "$active_profile"
    fi
  done

  lid_state="open"
  if grep -q "closed" /proc/acpi/button/lid/*/state 2>/dev/null; then
    lid_state="closed"
  fi
  dpms_state=$(cat /sys/class/drm/card*-eDP-*/dpms 2>/dev/null | head -n 1)
  cur_brt=$(cat /sys/class/backlight/intel_backlight/brightness 2>/dev/null)
  if [ -n "$cur_brt" ] && [ "$cur_brt" -gt 100 ] 2>/dev/null; then
    saved_brt=$cur_brt
  fi

  if [ "$lid_state" = "closed" ] || [ "$dpms_state" = "Off" ]; then
    if [ "$last_lid" != "closed" ]; then
      apply_cpu_profile "power"
      last_applied_profile="power"
      last_lid="closed"
    fi
  else
    if [ "$last_lid" = "closed" ]; then
      apply_cpu_profile "$active_profile"
      last_applied_profile="$active_profile"
      for inh in /sys/class/input/input*/inhibited; do
        [ -w "$inh" ] && echo 0 > "$inh" 2>/dev/null
      done
      cmd power wakeup 2>/dev/null
      echo 0 > /sys/class/backlight/intel_backlight/bl_power 2>/dev/null
      cur_brt=$(cat /sys/class/backlight/intel_backlight/brightness 2>/dev/null)
      if [ "$cur_brt" = "0" ]; then
        echo "$saved_brt" > /sys/class/backlight/intel_backlight/brightness 2>/dev/null
      fi
      last_lid="open"
    else
      cur_sys_epp=$(cat /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference 2>/dev/null | tr -d ' \r\n')
      if [ "$IS_SP9_HYBRID" = "1" ]; then
        _ac_now=$(cat /sys/class/power_supply/ADP1/online 2>/dev/null | tr -d ' \r\n')
        if [ -n "$_ac_now" ] && [ "$_ac_now" != "$last_ac_online" ]; then
          last_ac_online="$_ac_now"
          if [ "$bs_active" != "1" ] && [ "$active_profile" != "power" ] && [ "$active_profile" != "performance" ]; then
            if [ "$_ac_now" = "0" ]; then
              active_profile="balance_power"
            else
              active_profile="balance_performance"
            fi
            echo "$active_profile" > "$PROFILE_FILE" 2>/dev/null
            sync_app_desired_files "$active_profile"
          fi
        fi
        _want_epp="${EXPECTED_P_EPP:-$active_profile}"
      else
        _want_epp="$active_profile"
      fi
      if [ "$active_profile" != "$last_applied_profile" ] || [ "$cur_sys_epp" != "$_want_epp" ]; then
        apply_cpu_profile "$active_profile"
        last_applied_profile="$active_profile"
      fi
    fi
  fi

  # Live telemetry export (only pay the 12-core sysfs loop if com.gbos.surfacepower is installed)
  if [ -d /data/user/10/com.gbos.surfacepower/files ] || [ -d /data/user/0/com.gbos.surfacepower/files ]; then
  cur_epp=$(cat /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference 2>/dev/null | tr -d ' \r\n')
  cur_gov=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null | tr -d ' \r\n')
  cur_freq_khz=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq 2>/dev/null | tr -d ' \r\n')
  cur_max_khz=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_max_freq 2>/dev/null | tr -d ' \r\n')
  cur_freq_mhz=$(( ${cur_freq_khz:-0} / 1000 ))
  cap_freq_mhz=$(( ${cur_max_khz:-0} / 1000 ))
  max_freq_mhz=0
  sum_freq_mhz=0
  cnt_cores=0
  for f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq; do
    fk=$(cat "$f" 2>/dev/null | tr -d ' \r\n')
    fm=$(( ${fk:-0} / 1000 ))
    if [ "$fm" -gt 0 ] 2>/dev/null; then
      sum_freq_mhz=$(( sum_freq_mhz + fm ))
      cnt_cores=$(( cnt_cores + 1 ))
      [ "$fm" -gt "$max_freq_mhz" ] 2>/dev/null && max_freq_mhz=$fm
    fi
  done
  if [ "$cnt_cores" -gt 0 ]; then
    avg_freq_mhz=$(( sum_freq_mhz / cnt_cores ))
  else
    avg_freq_mhz=$cur_freq_mhz
  fi
  bat_cap=$(cat /sys/class/power_supply/BAT*/capacity 2>/dev/null | head -n 1 | tr -d ' \r\n')
  bat_stat=$(cat /sys/class/power_supply/BAT*/status 2>/dev/null | head -n 1 | tr -d ' \r\n')

  for pkg_dir in /data/user/10/com.gbos.surfacepower /data/user/0/com.gbos.surfacepower; do
    app_dir="$pkg_dir/files"
    [ -d "$app_dir" ] || continue
    owner=$(stat -c "%u:%g" "$pkg_dir" 2>/dev/null)
    stat_tmp="$app_dir/status.prop.tmp"
    stat_file="$app_dir/status.prop"
    cat << EOF_STAT > "$stat_tmp" 2>/dev/null
active_profile=$active_profile
applied_epp=$cur_epp
governor=$cur_gov
cpu0_freq_mhz=$avg_freq_mhz
max_core_freq_mhz=$max_freq_mhz
scaling_max_freq_mhz=$cap_freq_mhz
lid_state=$lid_state
sleep_guard=active
battery_capacity=${bat_cap:-100}
battery_status=${bat_stat:-Unknown}
EOF_STAT
    [ -n "$owner" ] && chown "$owner" "$stat_tmp" 2>/dev/null
    chcon --reference="$pkg_dir" "$stat_tmp" 2>/dev/null
    chmod 0666 "$stat_tmp" 2>/dev/null
    mv -f "$stat_tmp" "$stat_file" 2>/dev/null
  done
  fi

  sleep 3
done
