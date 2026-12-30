#!/bin/sh
# Linux 6.19 Intel Core Ultra / Lunar Lake power, scheduler, NPU, Wi-Fi 7, and battery backports:
#   - intel_pstate: Linux 6.19 Intel Hybrid CPU Energy Model registration (CONFIG_ENERGY_MODEL=y)
#     for SMT-less hybrid CPUs (Lunar Lake / Arrow Lake mobile).
#   - accel/ivpu: Linux 6.19 Intel NPU (37xx/40xx/50xx) D0i3 idle power gating, IPC/MMU/JSM recovery.
#   - iwlwifi/mld: Linux 6.19 Intel Wi-Fi 7 (BE200/BE201) MLO, link, and station power-save fixes.
#   - dell-laptop / dell-wmi-sysman / power_supply_sysfs: Dell custom charge thresholds via
#     power_supply_register_extension + NULL-slot guard on AOSP's sparse POWER_SUPPLY_CHARGE_TYPE_TEXT.
#
# Applied to /build/src inside gbos-kbuild. Idempotent via .gbos-lunar_lake/.
set -e
P=${P:-/host/kernel/lunar_lake}
SRC=${SRC:-/build/src}
cd "$SRC"

STAMP=.gbos-lunar_lake
mkdir -p "$STAMP"
apply_once() {
  n=$(basename "$1")
  if [ -f "$STAMP/$n" ]; then
    echo "lunar_lake: already applied $n"
  else
    git apply -p1 "$1"
    : > "$STAMP/$n"
    echo "lunar_lake: applied $n"
  fi
}
apply_once "$P/0001-lnl-619-backports-and-power-fixes.patch"
