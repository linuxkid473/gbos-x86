#!/bin/sh
# gbos_nvidia_sleep (usb/hook.sh): only a driverless NVIDIA display device, on laptops unless forced.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0
ok() { echo "ok   $1"; }; bad() { echo "FAIL $1"; fails=$((fails+1)); }
sed -n '/^# --- driverless NVIDIA GPU/,/^# --- end driverless NVIDIA GPU/p' "$ROOT/usb/hook.sh" > "$T/nv.sh"
log() { :; }
. "$T/nv.sh"

mk() { # chassis, driver (yes|no)
  rm -rf "$T/sys" "$T/snd"; mkdir -p "$T/sys/class/dmi/id" "$T/snd" "$T/sys/bus/pci/devices" "$T/sys/devices/port/power" "$T/drv"
  echo "$1" > "$T/sys/class/dmi/id/chassis_type"; echo on > "$T/sys/devices/port/power/control"; : > "$T/drv/unbind"
  for fn in 0:0x030000 1:0x040300; do
    d=$T/sys/devices/port/0000:01:00.${fn%:*}; mkdir -p "$d/power"
    echo 0x10de > "$d/vendor"; echo "${fn#*:}" > "$d/class"; echo on > "$d/power/control"
    ln -s "$d" "$T/sys/bus/pci/devices/0000:01:00.${fn%:*}"
  done
  ln -s "$T/drv" "$T/sys/devices/port/0000:01:00.1/driver"; mkdir -p "$T/sys/devices/port/0000:01:00.1/sound/card1"
  : > "$T/snd/controlC1"; : > "$T/snd/pcmC1D3p"; : > "$T/snd/controlC0"
  [ "$2" = yes ] && ln -s "$T/drv" "$T/sys/devices/port/0000:01:00.0/driver"
}
state() { cat "$T/sys/devices/port/0000:01:00.0/power/control" "$T/sys/devices/port/0000:01:00.1/power/control" "$T/sys/devices/port/power/control" | tr '\n' ' '; }
run() { NVIDIA_SLEEP=$1 SYSFS="$T/sys" DEVSND="$T/snd" gbos_nvidia_sleep; }

mk 10 no; run auto
[ "$(state)" = "auto auto auto " ] && ok "laptop, no driver: both functions and the port sleep" || bad "laptop: $(state)"
[ "$(cat "$T/drv/unbind")" = 0000:01:00.1 ] && [ ! -e "$T/snd/controlC1" ] && [ ! -e "$T/snd/pcmC1D3p" ] && [ -e "$T/snd/controlC0" ] \
  && ok "its audio function is unbound and only its sound nodes removed" || bad "audio unbind"
mk 3 no; run auto; [ "$(state)" = "on on on " ] && ok "desktop left alone by default" || bad "desktop: $(state)"
mk 3 no; run 1; [ "$(state)" = "auto auto auto " ] && ok "NVIDIA_SLEEP=1 forces it" || bad "forced: $(state)"
mk 10 no; run 0; [ "$(state)" = "on on on " ] && ok "NVIDIA_SLEEP=0 leaves it" || bad "off: $(state)"
mk 10 yes; run auto; [ "$(state)" = "on on on " ] && ok "a GPU with a driver is left alone" || bad "driver bound: $(state)"

[ $fails = 0 ] && echo NVIDIA_SLEEP_TEST_PASS || { echo "$fails FAILED"; exit 1; }
