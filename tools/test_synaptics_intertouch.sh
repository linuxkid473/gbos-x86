#!/bin/sh
# Host test for gbos_synaptics_intertouch (usb/hwdetect.sh): on the ThinkPad X1 Extreme Gen 2 psmouse's built-in
# synaptics_intertouch parameter is set to 0 in sysfs before coldplug (rmi_smbus Oopses on its touchpad, HANDOFF.md
# 2026-12-09); MODOPTS="psmouse.synaptics_intertouch=N" wins on any laptop; other laptops are left alone.
# Fake sysfs tree, no root, nothing touches the machine. Prints SYNAPTICS_INTERTOUCH_TEST_PASS.
#   sh tools/test_synaptics_intertouch.sh        (also: busybox sh tools/test_synaptics_intertouch.sh)
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }

log() { printf '%s\n' "$*" >> "$T/hwlog"; }
. "$ROOT/usb/hwdetect.sh"
log() { printf '%s\n' "$*" >> "$T/hwlog"; }
GBOS_SYSFS_ROOT=$T/sys
P=$T/sys/module/psmouse/parameters/synaptics_intertouch
mkdir -p "$T/sys/class/dmi/id" "${P%/*}"
dmi() { echo "$1" > "$T/sys/class/dmi/id/sys_vendor"; echo "$2" > "$T/sys/class/dmi/id/product_version"; }
run() { echo -1 > "$P"; : > "$T/hwlog"; gbos_synaptics_intertouch; }

MODOPTS=
dmi LENOVO "ThinkPad X1 Extreme 2nd"
run
[ "$(cat "$P")" = 0 ] || fail "X1 Extreme Gen 2: synaptics_intertouch not set to 0"
grep -q 'psmouse synaptics_intertouch=0 (ThinkPad X1 Extreme Gen 2' "$T/hwlog" || fail "X1 Extreme Gen 2: not logged"

MODOPTS="mt7921_common.disable_clc=1 psmouse.synaptics_intertouch=1"
run
[ "$(cat "$P")" = 1 ] || fail "MODOPTS override not respected on the X1 Extreme Gen 2"
grep -q 'synaptics_intertouch=1 (from MODOPTS)' "$T/hwlog" || fail "MODOPTS override not logged"

dmi LENOVO "ThinkPad T480"
MODOPTS="mt7921_common.disable_clc=1"
run
[ "$(cat "$P")" = -1 ] || fail "parameter written on another ThinkPad"
[ ! -s "$T/hwlog" ] || fail "logged on another ThinkPad"

dmi "Dell Inc." "ThinkPad X1 Extreme 2nd"
run
[ "$(cat "$P")" = -1 ] || fail "parameter written for another vendor"

MODOPTS="psmouse.synaptics_intertouch=0"
run
[ "$(cat "$P")" = 0 ] || fail "MODOPTS not applied on another laptop"

rm -f "$P"; rmdir "${P%/*}"
MODOPTS=; dmi LENOVO "ThinkPad X1 Extreme 2nd"; : > "$T/hwlog"
gbos_synaptics_intertouch
grep -q 'psmouse has no such parameter' "$T/hwlog" || fail "missing parameter not logged"

# Runs after gbos_modopts and before coldplug (the re-probe that hands the touchpad to rmi_smbus comes from coldplug's i2c_i801).
sed -n '/^gbos_hwdetect() {/,/^}/p' "$ROOT/usb/hwdetect.sh" | awk '
  /gbos_modopts; then/ { m=NR } /gbos_synaptics_intertouch$/ { s=NR } /gbos_coldplug;/ { c=NR }
  END { exit !(m && s && c && m < s && s < c) }' || fail "gbos_synaptics_intertouch not called between gbos_modopts and gbos_coldplug"

echo SYNAPTICS_INTERTOUCH_TEST_PASS
