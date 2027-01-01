#!/bin/sh
# Shell unit test of hwdetect.sh's device wait (HANDOFF.md 2026-12-01): which classes a machine has (gbos_wait_needed) and the
# one-time Wi-Fi reset + re-probe after a failed probe (gbos_wifi_recover), against fake sysfs trees and a fake kernel log.
#   sh tools/test_wait_devices.sh        Prints WAIT_DEVICES_TEST_PASS.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/waitdev.XXXXXX"); trap 'rm -rf "$T"' EXIT
sed -n '/^# --- device wait/,/^# --- end device wait ---/p' "$HERE/../usb/hwdetect.sh" > "$T/block.sh"
[ -s "$T/block.sh" ] || { echo "FAIL: device wait block not found in usb/hwdetect.sh"; exit 1; }
. "$T/block.sh"
fails=0; n=0
ok()  { n=$((n+1)); echo "ok   $1"; }
bad() { n=$((n+1)); fails=$((fails+1)); echo "FAIL $1"; }
log() { echo "$*" >> "$T/log"; }
GBOS_WIFI_RESET_SETTLE=0

S=$T/sys; GBOS_SYSFS_ROOT=$S; GBOS_DMESG_FILE=$T/dmesg; GBOS_WIFI_RETRY_DIR=$T/retry
reset_tree() {
  rm -rf "$S" "$T/retry" "$T/log"; mkdir -p "$S/bus/pci/devices" "$S/bus/usb/devices" "$S/bus/pci/drivers/iwlwifi" "$T/retry"; : > "$T/dmesg"
  : > "$S/bus/pci/drivers_probe"
}
pci() { # addr class [bound] [vendor:device]
  mkdir -p "$S/bus/pci/devices/$1"; echo "$2" > "$S/bus/pci/devices/$1/class"
  [ "${3:-}" = bound ] && ln -s ../../drivers/iwlwifi "$S/bus/pci/devices/$1/driver"
  if [ -n "${4:-}" ]; then
    echo "${4%:*}" > "$S/bus/pci/devices/$1/vendor"
    echo "${4#*:}" > "$S/bus/pci/devices/$1/device"
  fi
  : > "$S/bus/pci/devices/$1/reset"
}
usbif() { mkdir -p "$S/bus/usb/devices/$1"; echo "$2" > "$S/bus/usb/devices/$1/bInterfaceClass"; echo "$3" > "$S/bus/usb/devices/$1/bInterfaceSubClass"; echo "$4" > "$S/bus/usb/devices/$1/bInterfaceProtocol"; }

# Latitude 7320, good boot: CNVi Wi-Fi bound, Intel BT on USB, SOF audio
reset_tree; pci 0000:00:14.3 0x028000 bound; pci 0000:00:1f.3 0x040100; usbif 3-10:1.0 e0 01 01; usbif 3-10:1.1 e0 01 01
[ "$(gbos_wait_needed)" = "wifi sound bt" ] && ok "7320 good boot: waits for wifi sound bt" || bad "7320 good boot: '$(gbos_wait_needed)'"

# 7320 after Windows Fast Startup: probe failed (boot-1 on the NVMe)
reset_tree; pci 0000:00:14.3 0x028000; pci 0000:00:1f.3 0x040100; usbif 3-10:1.0 e0 01 01
echo '[    6.559813][  T360] iwlwifi 0000:00:14.3: probe with driver iwlwifi failed with error -110' > "$T/dmesg"
[ "$(gbos_wait_needed)" = "sound bt" ] && ok "failed Wi-Fi probe: not waited for" || bad "failed probe: '$(gbos_wait_needed)'"

# not probed yet (driver still loading): waited for
reset_tree; pci 0000:00:14.3 0x028000
[ "$(gbos_wait_needed)" = "wifi" ] && ok "Wi-Fi card not probed yet: waited for" || bad "unprobed: '$(gbos_wait_needed)'"

# desktop without Wi-Fi/BT, HDA audio
reset_tree; pci 0000:00:1f.3 0x040300; pci 0000:00:02.0 0x030000
[ "$(gbos_wait_needed)" = "sound" ] && ok "no Wi-Fi, no BT: only sound" || bad "desktop: '$(gbos_wait_needed)'"
# Apple T2 Mac: T2 Audio is PCI 106b:1803 (class 0x048000, not HDA/SOF)
reset_tree; pci 0000:01:00.3 0x048000 "" 0x106b:0x1803
[ "$(gbos_wait_needed)" = "sound" ] && ok "Apple T2 Audio (106b:1803): waits for sound" || bad "Apple T2 Audio: '$(gbos_wait_needed)'"
reset_tree; usbif 1-1:1.0 03 01 01; usbif 1-2:1.0 e0 01 02
[ -z "$(gbos_wait_needed)" ] && ok "nothing of the three (HID, non-HCI e0): nothing to wait for" || bad "none: '$(gbos_wait_needed)'"

# recovery: probe failed, reset + new probe binds the driver
reset_tree; pci 0000:00:14.3 0x028000
echo 'iwlwifi 0000:00:14.3: probe with driver iwlwifi failed with error -110' > "$T/dmesg"
# fake drivers_probe: a write binds the device (the "it worked" case)
probe_binds() { ln -s ../../drivers/iwlwifi "$S/bus/pci/devices/0000:00:14.3/driver"; }
gbos_wifi_recover
grep -qx 1 "$S/bus/pci/devices/0000:00:14.3/reset" && ok "recover: PCI function reset written" || bad "recover: no reset"
grep -qx 0000:00:14.3 "$S/bus/pci/drivers_probe" && ok "recover: new probe requested through drivers_probe" || bad "recover: no drivers_probe write"
grep -q "new probe failed too: no Wi-Fi this boot" "$T/log" && ok "recover: still unbound -> logged, with the Fast Startup hint" || bad "recover log: $(cat "$T/log")"
: > "$S/bus/pci/devices/0000:00:14.3/reset"; : > "$S/bus/pci/drivers_probe"; : > "$T/log"
gbos_wifi_recover
[ ! -s "$S/bus/pci/devices/0000:00:14.3/reset" ] && [ ! -s "$T/log" ] && ok "recover: only one try per card per boot" || bad "recover: tried again"
[ "$(gbos_wait_needed)" = "" ] && ok "after a failed retry: Wi-Fi not waited for" || bad "after retry: '$(gbos_wait_needed)'"

# recovery that works: drivers_probe binds (emulated by binding before the check)
reset_tree; pci 0000:00:14.3 0x028000
echo 'iwlwifi 0000:00:14.3: probe with driver iwlwifi failed with error -110' > "$T/dmesg"
sleep() { [ -e "$S/bus/pci/devices/0000:00:14.3/driver" ] || probe_binds; }
gbos_wifi_recover
unset -f sleep
grep -q "driver bound now" "$T/log" && ok "recover: bound after the retry -> logged" || bad "recover ok log: $(cat "$T/log")"
[ "$(gbos_wait_needed)" = "wifi" ] && ok "bound after retry: Wi-Fi waited for again" || bad "bound after retry: '$(gbos_wait_needed)'"

# bound cards and non-Wi-Fi devices are never touched
reset_tree; pci 0000:00:14.3 0x028000 bound; pci 0000:00:1f.3 0x040100
echo 'snd_sof 0000:00:1f.3: probe with driver x failed with error -2' > "$T/dmesg"
gbos_wifi_recover
[ ! -s "$S/bus/pci/devices/0000:00:14.3/reset" ] && [ ! -s "$S/bus/pci/devices/0000:00:1f.3/reset" ] && ok "bound Wi-Fi and audio left alone" || bad "touched a device it should not"

grep -q '^  gbos_wifi_recover$' "$HERE/../usb/hwdetect.sh" && grep -q '_wd_need=$(gbos_wait_needed)' "$HERE/../usb/hwdetect.sh" \
  && ok "gbos_wait_devices uses both" || bad "gbos_wait_devices wiring"

echo "$n checks, $fails failed"
[ $fails = 0 ] && echo WAIT_DEVICES_TEST_PASS || exit 1
