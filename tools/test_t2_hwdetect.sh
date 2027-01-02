#!/bin/sh
# Host tests for what usb/hwdetect.sh and usb/stage0_init.sh do only on Apple T2 Macs and with Broadcom Wi-Fi:
# - gbos_t2_wifi_opts: brcmfmac feature_disable=0x82000 on a T2 Mac, nothing on any other PC, and MODOPTS wins
# - gbos_load_t2bce: t2bce_core first, then (once it has bound the T2) vhci, audio and ave; nothing without a T2
# - stage0_init.sh: t2bce_core and vhci (the keyboard) before the boot menu, and hwdetect.sh does call gbos_load_t2bce
# - gbos_preload_brcm_wifi: the firmware vendor modules, only for a Broadcom Wi-Fi card, before coldplug
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }

for f in gbos_t2_bce gbos_t2_wifi_opts gbos_load_t2bce gbos_preload_brcm_wifi; do
  sed -n "/^$f() {/,/^}/p" "$ROOT/usb/hwdetect.sh" > "$T/fn.sh"
  [ -s "$T/fn.sh" ] || fail "$f missing in usb/hwdetect.sh"
  . "$T/fn.sh"
done
log() { echo "$*" >> "$T/log"; }
sleep() { echo s >> "$T/slept"; }
# A loaded module shows up in /proc/modules; t2bce_core binds the T2, unless NOBIND is set.
modprobe() {
  [ "$1" = -q ] && shift
  echo "$1" >> "$T/mods"; echo "$(echo "$1" | tr - _) 1 0 - Live 0x0" >> "$T/proc"
  if [ "$1" = t2bce_core ] && [ -z "${NOBIND:-}" ]; then : > "$T/sys/bus/pci/devices/0000:02:00.1/driver"; fi
}
GBOS_SYSFS_ROOT=$T/sys GBOS_PROC_MODULES=$T/proc
reset() { rm -rf "$T/sys"; : > "$T/mods"; : > "$T/proc"; : > "$T/log"; : > "$T/slept"; MODOPTS=; }
pci() { mkdir -p "$T/sys/bus/pci/devices/$1"; echo "$2" > "$T/sys/bus/pci/devices/$1/vendor"; echo "$3" > "$T/sys/bus/pci/devices/$1/device"; echo "$4" > "$T/sys/bus/pci/devices/$1/class"; }
mac() { reset; pci 0000:01:00.0 0x14e4 0x43dc 0x028000; pci 0000:02:00.0 0x106b 0x2005 0x010802; pci 0000:02:00.1 0x106b 0x1801 0x088000; }
pc() { reset; pci 0000:01:00.0 0x14e4 0x43ec 0x028000; pci 0000:00:02.0 0x8086 0x5917 0x030000; }   # a PC with a Broadcom card
mods() { tr '\n' ' ' < "$T/mods"; }

# --- the Wi-Fi option
mac; [ "$(gbos_t2_wifi_opts 2>/dev/null)" = 'options brcmfmac feature_disable=0x82000' ] || fail "T2 Mac: option not written"
mac; MODOPTS="mt7921_common.disable_clc=1 brcmfmac.feature_disable=0"
[ -z "$(gbos_t2_wifi_opts 2>/dev/null)" ] || fail "MODOPTS does not win"
mac; MODOPTS="mt7921_common.disable_clc=1 brcmfmac.debug=1"
[ -n "$(gbos_t2_wifi_opts 2>/dev/null)" ] || fail "another brcmfmac option in MODOPTS switched it off"
pc; [ -z "$(gbos_t2_wifi_opts 2>/dev/null)" ] || fail "written on a PC with Broadcom Wi-Fi"
[ ! -s "$T/log" ] || fail "logged on a PC"
sed -n '/^gbos_modopts() {/,/^}/p' "$ROOT/usb/hwdetect.sh" | awk '
  /gbos_t2_wifi_opts >> \/etc\/modprobe.d\/gbos.conf/ { t = NR } /\[ -n "\$MODOPTS" \] \|\|/ { m = NR } END { exit !(t && m && t < m) }' ||
  fail "gbos_modopts does not write it before MODOPTS"
grep '^MODOPTS=' "$ROOT/usb/gbos.cfg" | grep -q brcmfmac && fail "gbos.cfg sets a brcmfmac option for every PC"
echo "ok: brcmfmac option only on T2 Macs"

# --- the T2's drivers
mac; gbos_load_t2bce
[ "$(mods)" = "t2bce_core t2bce_vhci t2bce_audio t2bce_ave " ] || fail "T2 Mac: loaded '$(mods)'"
: > "$T/mods"; gbos_load_t2bce; [ -z "$(mods)" ] || fail "second run loaded them again: '$(mods)'"
mac; NOBIND=1; gbos_load_t2bce; NOBIND=
[ "$(mods)" = "t2bce_core " ] || fail "went on although t2bce_core has not bound the T2: '$(mods)'"
[ "$(wc -l < "$T/slept")" -le 20 ] || fail "waits longer than 2 s"
pc; gbos_load_t2bce; [ -z "$(mods)" ] || fail "loaded on a PC: '$(mods)'"
sed -n '/^gbos_coldplug_pass() {/,/^}/p' "$ROOT/usb/hwdetect.sh" | grep -qx '  gbos_load_t2bce' || fail "hwdetect.sh does not call gbos_load_t2bce"
echo "ok: T2 drivers in order, only on T2 Macs"

# --- the keyboard in the boot menu and the installer: stage0's own lines
mdev() { :; }
sed -n '/^# Apple T2 Macs (PCI 106b:1801)/,/^done$/p' "$ROOT/usb/stage0_init.sh" | sed "s#/sys/#$T/sys/#g" > "$T/stage0.sh"
[ -s "$T/stage0.sh" ] || fail "the T2 lines are missing in usb/stage0_init.sh"
mac; . "$T/stage0.sh"; [ "$(mods)" = "t2bce_core t2bce_vhci " ] || fail "stage0 on a T2 Mac: loaded '$(mods)'"
pc; . "$T/stage0.sh"; [ -z "$(mods)" ] || fail "stage0 on a PC: loaded '$(mods)'"
awk '/^# Apple T2 Macs \(PCI 106b:1801\)/ { k = NR } /boot_menu;;/ { m = NR } END { exit !(k && m && k < m) }' "$ROOT/usb/stage0_init.sh" ||
  fail "stage0 loads them after the boot menu"
echo "ok: keyboard driver before the boot menu, only on T2 Macs"

# --- Broadcom's firmware vendor modules
mac; gbos_preload_brcm_wifi
[ "$(mods)" = "brcmfmac-wcc brcmfmac-bca brcmfmac-cyw " ] || fail "Broadcom Wi-Fi: loaded '$(mods)'"
: > "$T/mods"; gbos_preload_brcm_wifi; [ -z "$(mods)" ] || fail "second run loaded them again: '$(mods)'"
reset; pci 0000:01:00.0 0x14e4 0x1682 0x020000; gbos_preload_brcm_wifi; [ -z "$(mods)" ] || fail "loaded for Broadcom Ethernet"
reset; pci 0000:01:00.0 0x8086 0x2723 0x028000; gbos_preload_brcm_wifi; [ -z "$(mods)" ] || fail "loaded for Intel Wi-Fi"
sed -n '/^gbos_coldplug() {/,/^}/p' "$ROOT/usb/hwdetect.sh" | awk '
  /gbos_preload_brcm_wifi/ { b = NR } /gbos_coldplug_pass/ && !c { c = NR } END { exit !(b && c && b < c) }' || fail "not called before coldplug"
echo "ok: Broadcom vendor modules, only for Broadcom Wi-Fi"
echo T2_HWDETECT_TEST_PASS
