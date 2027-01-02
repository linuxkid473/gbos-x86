#!/bin/sh
# Shell unit test of the CPU power / temperature pieces (ported from itakosu55/gbos-x86-dynabook cba560b, HANDOFF.md 2026-11-30), against fake sysfs trees (no root, nothing touches the machine):
#   gbos_long_modaliases (usb/hwdetect.sh)   modules that busybox modprobe cannot match on a long modalias (x86_pkg_temp_thermal, dell_laptop)
#   gbos_cpu_power       (usb/optimize.sh)   governor/EPP hand-back to Google's powertool, software-rendering "performance"
#   gbos_thermal_config  (usb/hook.sh)       the thermal HAL config, only with an x86_pkg_temp zone
# plus the packaging and gbos.rc wiring around them.
#   sh tools/test_power.sh        (also: busybox sh tools/test_power.sh)
# Each function is pulled out of its script between its marker comments, so what is tested is what boots. Prints POWER_TEST_PASS.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
U=$HERE/../usb
T=$(mktemp -d "${TMPDIR:-/tmp}/power.XXXXXX"); trap 'rm -rf "$T"' EXIT
fails=0; n=0
ok()  { n=$((n+1)); echo "ok   $1"; }
bad() { n=$((n+1)); fails=$((fails+1)); echo "FAIL $1"; }
block() { # file start-marker end-marker
  sed -n "/^# --- $2/,/^# --- $3 ---/p" "$1" > "$T/block.sh"
  [ -s "$T/block.sh" ] || { echo "FAIL: marker block '$2' not found in $1"; exit 1; }
  . "$T/block.sh"
}

# ---------------------------------------------------------------- long modaliases
block "$U/hwdetect.sh" "long modaliases" "end long modaliases"
# Alias lines as depmod writes them for kernel 6.18.21-gbos-whl (usb/modules/.../modules.alias).
cat > "$T/modules.alias" <<'EOF'
alias cpu:type:x86,ven0000fam*mod*:feature:*01C6* x86_pkg_temp_thermal
alias cpu:type:x86,ven0000fam0006mod00BA:feature:* intel_rapl_common
alias cpu:type:x86,ven0000fam0006mod008C:feature:* intel_rapl_common
alias dmi:*:[bs]vnD[Ee][Ll][Ll]*:* dcdbas
alias dmi*:svn*DellInc.*:ct*10*: dell_laptop
alias dmi*:svn*DellInc.*:ct*31*: dell_laptop
alias pci:v00008086d0000A0E8sv*sd*bc*sc*i* intel_lpss_pci
alias acpi*:INT3400:* int3400_thermal
EOF
MODALIASES_FILE=$T/modules.alias
feat=",0000"; i=1; while [ $i -lt 120 ]; do feat="$feat,$(printf '%04X' $i)"; i=$((i+1)); done
CPU_RPL="cpu:type:x86,ven0000fam0006mod00BA:feature:$feat,01C6,01C7,"   # Raptor Lake-P, ~650 characters
CPU_NOPTS="cpu:type:x86,ven0000fam0006mod008C:feature:$feat,"           # Tiger Lake without package thermal status (test only)
DMI_DELL="dmi:bvnDellInc.:bvr1.31.0:bd06/05/2024:br1.31:svnDellInc.:pnVostro3400:pvr:rvnDellInc.:rn0ABCDE:rvrA00:cvnDellInc.:ct10:cvr:sku0A20:"
PCI="pci:v00008086d0000A0E8sv00001179sd00000001bc0Csc80i00"
ACPI="acpi:INT3400:"
got=$(printf '%s\n' "$CPU_RPL" "$DMI_DELL" "$PCI" "$ACPI" | gbos_long_modaliases | tr '\n' ' ')
[ "$got" = "intel_rapl_common x86_pkg_temp_thermal " ] && ok "long CPU modalias -> $got(DMI left to gbos_dmi_modules)" || bad "long CPU + DMI modaliases: got '$got'"
got=$(printf '%s\n' "$CPU_NOPTS" | gbos_long_modaliases | tr '\n' ' ')
[ "$got" = "intel_rapl_common " ] && ok "CPU without feature 01C6 -> $got(no x86_pkg_temp_thermal)" || bad "CPU without 01C6: got '$got'"
got=$(printf '%s\n' "$PCI" "$ACPI" | gbos_long_modaliases)
[ -z "$got" ] && ok "short modaliases are left to busybox modprobe" || bad "short modaliases: got '$got'"
[ ${#PCI} -le 55 ] && [ ${#CPU_RPL} -gt 55 ] && ok "fixture lengths (pci ${#PCI}, cpu ${#CPU_RPL} characters)" || bad "fixture lengths"
grep -q 'gbos_long_modaliases' "$U/hwdetect.sh" && grep -q 'modprobe -a -q -b \$GBOS_LONG_MODS' "$U/hwdetect.sh" \
  && ok "gbos_coldplug_pass loads them by name, blacklist applied (-b)" || bad "gbos_coldplug_pass does not use gbos_long_modaliases"
# gbos_hwdetect runs "gbos_coldplug && gbos_wait_devices": a trailing "[ -n ... ] && log" would return 1 when nothing matched.
for fn in gbos_coldplug; do
  sed -n "/^$fn() {/,/^}/p" "$U/hwdetect.sh" | tail -n 2 | head -n 1 | grep -q '^  return 0$' \
    && ok "$fn ends with return 0" || bad "$fn does not end with return 0 (gbos_wait_devices would be skipped)"
done

# ---------------------------------------------------------------- CPU governor / EPP
block "$U/optimize.sh" "cpu power" "end cpu power"
KMSG=$T/kmsg
# fake cpufreq: $1 = driver, $2 = governor, $3 = EPP ("-" = the driver has no EPP), $4 = available governors, $5 = number of policies
mkcpu() {
  rm -rf "$T/cpufreq" "$KMSG"; i=0
  while [ $i -lt ${5:-4} ]; do
    p=$T/cpufreq/policy$i; mkdir -p "$p"
    echo "$1" > "$p/scaling_driver"; echo "$2" > "$p/scaling_governor"; echo "$4" > "$p/scaling_available_governors"
    [ "$3" = - ] || echo "$3" > "$p/energy_performance_preference"
    i=$((i+1))
  done
  CPUFREQ=$T/cpufreq
}
state() { # every policy's governor/EPP, de-duplicated
  for p in "$T"/cpufreq/policy*; do echo "$(cat "$p/scaling_governor")/$(cat "$p/energy_performance_preference" 2>/dev/null || echo -)"; done | sort -u | tr '\n' ' '
}
cpu() { # name mode driver gov epp avail expected
  mkcpu "$3" "$4" "$5" "$6"
  gbos_cpu_power "$2"
  got=$(state)
  if [ "$got" = "$7 " ]; then ok "$1: $2 -> $got"; else bad "$1: $2: wanted '$7', got '$got'"; fi
}
PST="performance powersave"; ACPIG="conservative ondemand userspace powersave performance schedutil"
cpu "intel_pstate after boot"       balanced    intel_pstate performance performance         "$PST"   "powersave/balance_performance"
cpu "intel_pstate already balanced" balanced    intel_pstate powersave   balance_power       "$PST"   "powersave/balance_power"
cpu "intel_pstate, EPP only"        balanced    intel_pstate powersave   performance         "$PST"   "powersave/balance_performance"
cpu "intel_pstate after powertool"  guard       intel_pstate powersave   balance_performance "$PST"   "powersave/balance_performance"
cpu "intel_pstate, user chose perf" guard       intel_pstate performance performance         "$PST"   "performance/performance"
cpu "software rendering"            performance intel_pstate powersave   balance_performance "$PST"   "performance/performance"
cpu "amd-pstate-epp after boot"     balanced    amd-pstate-epp performance performance       "$PST"   "powersave/balance_performance"
cpu "acpi-cpufreq after boot"       balanced    acpi-cpufreq performance -                   "$ACPIG" "schedutil/-"
cpu "acpi-cpufreq, powersave"       guard       acpi-cpufreq powersave   -                   "$ACPIG" "schedutil/-"
cpu "acpi-cpufreq, performance"     guard       acpi-cpufreq performance -                   "$ACPIG" "performance/-"
cpu "acpi-cpufreq, no schedutil"    balanced    acpi-cpufreq performance -                   "ondemand powersave performance" "ondemand/-"
cpu "intel_cpufreq (passive)"       balanced    intel_cpufreq powersave  -                   "$ACPIG" "schedutil/-"
cpu "intel_cpufreq HWP + EPP"       guard       intel_cpufreq powersave  balance_performance "$ACPIG" "schedutil/balance_performance"
cpu "intel_cpufreq HWP perf EPP"    balanced    intel_cpufreq powersave  performance         "$ACPIG" "schedutil/balance_performance"
cpu "acpi-cpufreq, software"        performance acpi-cpufreq schedutil   -                   "$ACPIG" "performance/-"
# ---------------------------------------------------------------- hybrid EAS (SMT-less Intel hybrid)
block "$U/optimize.sh" "hybrid eas" "end hybrid eas"
mkeas() { # smt_active cap0 cap1 driver
  rm -rf "$T/proc" "$T/eascpu" "$KMSG"
  mkdir -p "$T/proc/sys/kernel" "$T/eascpu/smt" "$T/eascpu/cpu0" "$T/eascpu/cpu4" "$T/eascpu/cpufreq/policy0" "$T/eascpu/cpufreq/policy4"
  echo 1 > "$T/proc/sys/kernel/sched_energy_aware"
  echo "$1" > "$T/eascpu/smt/active"
  echo "$2" > "$T/eascpu/cpu0/cpu_capacity"
  echo "$3" > "$T/eascpu/cpu4/cpu_capacity"
  if [ "$4" = intel ]; then
    mkdir -p "$T/eascpu/intel_pstate"
    echo active > "$T/eascpu/intel_pstate/status"
  fi
  for p in "$T/eascpu/cpufreq"/policy*; do
    echo powersave > "$p/scaling_governor"
    echo performance > "$p/energy_performance_preference"
  done
  PROCFS=$T/proc; CPUROOT=$T/eascpu
}
mkeas 0 1024 629 intel; gbos_hybrid_eas
{ [ "$(cat "$T/eascpu/intel_pstate/status")" = passive ] &&
  [ "$(cat "$T/eascpu/cpufreq/policy0/scaling_governor")" = schedutil ] &&
  [ "$(cat "$T/eascpu/cpufreq/policy0/energy_performance_preference")" = balance_performance ] &&
  grep -q '^gbos-eas: intel_cpufreq/schedutil active' "$KMSG"; } \
  && ok "hybrid EAS: SMT=0 multi-capacity Intel switches to passive/schedutil" || bad "hybrid EAS SMT=0 failed"
mkeas 1 1024 512 intel; gbos_hybrid_eas
[ "$(cat "$T/eascpu/intel_pstate/status")" = active ] && [ ! -e "$KMSG" ] \
  && ok "hybrid EAS: SMT=1 hybrid Intel (Alder/Raptor Lake) left on active intel_pstate" || bad "hybrid EAS touched SMT=1"
mkeas 0 1024 1024 intel; gbos_hybrid_eas
[ "$(cat "$T/eascpu/intel_pstate/status")" = active ] && [ ! -e "$KMSG" ] \
  && ok "hybrid EAS: symmetric Intel CPU left on active intel_pstate" || bad "hybrid EAS touched symmetric CPU"
mkeas 0 1024 629 amd; gbos_hybrid_eas
[ "$(cat "$T/eascpu/cpufreq/policy0/scaling_governor")" = powersave ] && [ ! -e "$KMSG" ] \
  && ok "hybrid EAS: AMD (no intel_pstate) untouched" || bad "hybrid EAS touched AMD"
mkcpu intel_pstate performance performance "$PST" 16; gbos_cpu_power balanced
grep -q '^gbos-cpu: balanced: 16 cpufreq policies: intel_pstate powersave/balance_performance$' "$KMSG" \
  && ok "kernel log line: $(cat "$KMSG")" || bad "kernel log line: '$(cat "$KMSG" 2>/dev/null)'"
# hybrid CPU with one policy left alone (EPP changed by someone else): both settings named
mkcpu intel_pstate performance performance "$PST" 3; echo power > "$T/cpufreq/policy2/energy_performance_preference"; echo powersave > "$T/cpufreq/policy2/scaling_governor"
gbos_cpu_power balanced
grep -q '^gbos-cpu: balanced: 3 cpufreq policies: intel_pstate powersave/balance_performance, intel_pstate powersave/power$' "$KMSG" \
  && ok "kernel log line, mixed policies: $(cat "$KMSG")" || bad "kernel log line, mixed: '$(cat "$KMSG" 2>/dev/null)'"
rm -rf "$T/cpufreq"; mkdir -p "$T/cpufreq"; gbos_cpu_power balanced
grep -q '^gbos-cpu: balanced: 0 cpufreq policies' "$KMSG" && ok "no cpufreq at all: nothing written, logged" || bad "no cpufreq: '$(cat "$KMSG")'"

# ---------------------------------------------------------------- thermal HAL config
block "$U/hook.sh" "thermal HAL config" "end thermal HAL config"
mktz() { rm -rf "$T/thermal"; i=0; for t in "$@"; do mkdir -p "$T/thermal/thermal_zone$i"; echo "$t" > "$T/thermal/thermal_zone$i/type"; i=$((i+1)); done; THERMAL=$T/thermal; }
mktz acpitz acpitz iwlwifi_1 x86_pkg_temp
if gbos_thermal_config > "$T/tc.json"; then
  if command -v python3 >/dev/null 2>&1; then
    chk=$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); s=d["Sensors"]; assert len(s)==1, s; s=s[0]
assert s["Name"]=="x86_pkg_temp" and s["Type"]=="CPU" and s["Multiplier"]==0.001 and s["Monitor"] is False, s
assert s["HotThreshold"]==["NAN"]*7, s["HotThreshold"]; print("valid JSON, 1 sensor, 7 NAN thresholds")' "$T/tc.json" 2>&1) \
      && ok "x86_pkg_temp zone present: $chk" || bad "thermal config: $chk"
  else
    grep -q '"Name": "x86_pkg_temp"' "$T/tc.json" && ok "x86_pkg_temp zone present: config written (no python3 for the JSON check)" || bad "thermal config content"
  fi
else bad "x86_pkg_temp zone present but no config"; fi
mktz acpitz iwlwifi_1
gbos_thermal_config > "$T/tc.json" && bad "no x86_pkg_temp zone, but a config was written" || { [ -s "$T/tc.json" ] && bad "output without the zone" || ok "no x86_pkg_temp zone (AMD, old kernel): nothing, Google's file kept"; }
rm -rf "$T/thermal"; mkdir -p "$T/thermal"
gbos_thermal_config > /dev/null && bad "no thermal zones at all, but a config" || ok "no thermal zones at all: nothing"

# ---------------------------------------------------------------- power save
block "$U/optimize.sh" "power save" "end power save"
mkpm() {
  rm -rf "$T/sys" "$KMSG"
  mkdir -p "$T/sys/module/pcie_aspm/parameters" \
           "$T/sys/module/snd_hda_intel/parameters" \
           "$T/sys/bus/pci/devices/0000:00:02.0/power" \
           "$T/sys/bus/pci/devices/0000:00:15.2/power" \
           "$T/sys/bus/pci/devices/0000:00:15.2/i2c_designware.1/power" \
           "$T/sys/bus/pci/devices/0000:01:00.0/power" \
           "$T/sys/bus/pci/drivers/xe" "$T/sys/bus/pci/drivers/intel-lpss" "$T/sys/bus/pci/drivers/ath11k_pci" \
           "$T/sys/bus/usb/devices/3-2/power"
  echo default > "$T/sys/module/pcie_aspm/parameters/policy"
  echo 0 > "$T/sys/module/snd_hda_intel/parameters/power_save"
  echo N > "$T/sys/module/snd_hda_intel/parameters/power_save_controller"
  echo on > "$T/sys/bus/pci/devices/0000:00:02.0/power/control"
  echo on > "$T/sys/bus/pci/devices/0000:00:15.2/power/control"
  echo 1000 > "$T/sys/bus/pci/devices/0000:00:15.2/i2c_designware.1/power/autosuspend_delay_ms"
  echo on > "$T/sys/bus/pci/devices/0000:01:00.0/power/control"
  ln -s ../../../drivers/xe "$T/sys/bus/pci/devices/0000:00:02.0/driver"
  ln -s ../../../drivers/intel-lpss "$T/sys/bus/pci/devices/0000:00:15.2/driver"
  ln -s ../../../drivers/ath11k_pci "$T/sys/bus/pci/devices/0000:01:00.0/driver"
  echo on > "$T/sys/bus/usb/devices/3-2/power/control"
  SYSFS=$T/sys
}
mkpm; POWER_SAVE_FORCE=0 gbos_power_save
[ "$(cat "$T/sys/module/pcie_aspm/parameters/policy")" = default ] && [ ! -e "$KMSG" ] \
  && ok "power_save off by default: nothing touched" || bad "power_save touched sysfs when off"
mkpm; POWER_SAVE_FORCE=1 gbos_power_save
[ "$(cat "$T/sys/module/pcie_aspm/parameters/policy")" = powersupersave ] \
  && [ "$(cat "$T/sys/bus/pci/devices/0000:00:02.0/power/control")" = auto ] \
  && [ "$(cat "$T/sys/bus/pci/devices/0000:00:15.2/power/control")" = auto ] \
  && [ "$(cat "$T/sys/bus/pci/devices/0000:00:15.2/i2c_designware.1/power/autosuspend_delay_ms")" = 15000 ] \
  && [ "$(cat "$T/sys/bus/pci/devices/0000:01:00.0/power/control")" = on ] \
  && [ "$(cat "$T/sys/bus/usb/devices/3-2/power/control")" = auto ] \
  && [ "$(cat "$T/sys/module/snd_hda_intel/parameters/power_save")" = 1 ] \
  && [ "$(cat "$T/sys/module/snd_hda_intel/parameters/power_save_controller")" = Y ] \
  && grep -q '^gbos-power-save: aspm=powersupersave pci_auto=2 usb_auto=1 lpss_delay_15s=1 hda_ps=1 skipped=1$' "$KMSG" \
  && ok "power_save=1: powersupersave, PCI/USB auto, intel-lpss i2c_designware delay=15000ms, hda_ps=1, ath11k_pci skipped" || bad "power_save=1: $(cat "$KMSG" 2>/dev/null)"
grep -q 'echo "ro.gbos.power_save=1"' "$U/hook.sh" && grep -q 'getprop ro.gbos.power_save' "$U/optimize.sh" \
  && ok "ro.gbos.power_save: written by hook.sh, read by optimize.sh" || bad "ro.gbos.power_save wiring"

# ---------------------------------------------------------------- wiring
if grep -q 'cpu[0-9]/cpufreq/scaling_governor performance' "$U/hook.sh"; then bad "gbos.rc still writes performance at boot_completed"; else ok "gbos.rc no longer forces performance at boot_completed"; fi
grep -q '^    \$CPURC$' "$U/hook.sh" && grep -q 'CPURC="exec u:r:shell:s0 root root -- /system/bin/sh /postinstall/gbos/optimize.sh cpu balanced"' "$U/hook.sh" \
  && ok "gbos.rc: hand-back is an exec with a seclabel at boot_completed" || bad "gbos.rc: CPURC wiring missing"
grep -q 'echo "ro.gbos.cpu_performance=1"' "$U/hook.sh" && grep -q 'getprop ro.gbos.cpu_performance' "$U/optimize.sh" \
  && ok "ro.gbos.cpu_performance: written by hook.sh, read by optimize.sh" || bad "ro.gbos.cpu_performance wiring"
grep -q '^    start gbos_powerdiag$' "$U/hook.sh" && grep -q '^service gbos_powerdiag ' "$U/hook.sh" && ok "gbos_powerdiag defined and started" || bad "gbos_powerdiag wiring"
if sed -n '/^service gbos_powerdiag /p' "$U/hook.sh" | sed 's/boot-\$N//' | grep -q '[$`\\]'; then bad "gbos_powerdiag: \$, \` or \\ in the rc line besides boot-\$N"; else ok "gbos_powerdiag: no runtime shell variable in the rc line"; fi
for f in "$U/install.sh:^FILES=" "$HERE/deploy_stick.sh:^for f in hook.sh" "$HERE/make_gbos86_image.sh:^for f in hook.sh" "$HERE/install_dualboot.sh:^for f in hook.sh"; do
  file=${f%%:*}; pat=${f#*:}
  grep "$pat" "$file" | grep -qw optimize.sh && ok "optimize.sh shipped by ${file##*/}" || bad "optimize.sh missing from ${file##*/} ($pat)"
done

echo "$n checks, $fails failed"
[ $fails = 0 ] && echo POWER_TEST_PASS || exit 1
