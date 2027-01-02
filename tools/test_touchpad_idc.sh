#!/bin/sh
# Host tests for the touchpad settings files (IDC) that hook.sh has Android's init put into /data/system/devices/idc (TOUCHPAD_FLICK):
# - Apple T2 Mac: its own trackpad (on USB inside the T2) gets one file that only switches the gesture library's drumroll filter off.
#   While the camera runs, the T2 delivers trackpad reports in bunches, and that filter drops most of the movement.
# - init writes that file itself: its "copy" refuses every file of the gbos volume (mounted umask=000, "Skipping insecure file")
# - no file for other USB touchpads, nor for the same trackpad without a T2; other laptops' touchpads are left as they were
# - TOUCHPAD_FLICK=0 takes the Mac's file away again (it lives in /data and would stay)
#   sh tools/test_touchpad_idc.sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }

for f in gbos_t2_mac gbos_touchpads gbos_t2_trackpad_rc; do
  sed -n "/^$f() {/,/^}/p" "$ROOT/usb/hook.sh" > "$T/fn.sh"
  [ -s "$T/fn.sh" ] || fail "$f missing"
  . "$T/fn.sh"
done
# the part of hook.sh that collects init's lines, as it stands there
sed -n '/^  IDCRC=$/,/^  # Google.s power HAL/p' "$ROOT/usb/hook.sh" | sed '$d' > "$T/block.sh"
grep -q 'mkdir /data/system/devices/idc' "$T/block.sh" || fail "the IDC block of hook.sh was not found"

log() { echo "$*" >> "$T/log"; }
SYSFS=$T/sys
INPUTS=$T/devices
G=$T/gbos
L=$T/logs
N=7
MAC=/data/system/devices/idc/Vendor_05ac_Product_027a.idc

dev() { printf 'I: Bus=%s Vendor=%s Product=%s Version=0101\nN: Name="%s"\nP: Phys=\nH: Handlers=event%s\n\n' "$1" "$2" "$3" "$4" "$5" >> "$INPUTS"; }
machine() { # machine t2|pc: empty list of input devices
  rm -rf "$SYSFS" "$G" "$L" "$T/log"; : > "$INPUTS"; : > "$T/log"; mkdir -p "$SYSFS/bus/pci/devices/0000:01:00.1" "$G" "$L"
  echo 0x106b > "$SYSFS/bus/pci/devices/0000:01:00.1/vendor"
  [ "$1" = t2 ] && echo 0x1801 > "$SYSFS/bus/pci/devices/0000:01:00.1/device" || echo 0x2001 > "$SYSFS/bus/pci/devices/0000:01:00.1/device"
}
mac_inputs() { dev 0003 05ac 027a 'Apple Inc. Apple Internal Keyboard / Trackpad' 6; dev 0003 05ac 027a 'Apple Inc. Apple Internal Keyboard / Trackpad' 7; }
run() { . "$T/block.sh"; printf '%s\n' "$IDCRC" > "$T/rc"; }
lines() { grep -c -- "$1" "$T/rc" || true; }

# 1. The MacBook: one file, written by init, with the one setting; directories first, then owner and mode.
unset TOUCHPAD_FLICK || true
machine t2; mac_inputs; run
[ "$(lines "Product_027a.idc")" = 3 ] || fail "MacBook: expected write, chown and chmod once each: $(cat "$T/rc")"
grep -qxF "    write $MAC \"gestureProp.Drumroll_Suppression_Enable = 0\"" "$T/rc" || fail "MacBook: the file is not written by init: $(cat "$T/rc")"
grep -qxF "    chown system system $MAC" "$T/rc" && grep -qxF "    chmod 0644 $MAC" "$T/rc" || fail "MacBook: owner or mode missing"
awk '/mkdir \/data\/system\/devices\/idc /{d=NR} /write /{w=NR} /chown/{c=NR} END{exit !(d && d<w && w<c)}' "$T/rc" || fail "MacBook: wrong order: $(cat "$T/rc")"
ok "the T2 trackpad's file is written by init, with the drumroll filter off"
[ "$(lines 'device.internal')" = 0 ] || fail "MacBook: device.internal would also apply to the keyboard (same ids)"
[ "$(lines '\$')" = 0 ] || fail "a \$ in an init line is a property reference"
grep -q '05ac:027a' "$T/log" || fail "MacBook: nothing in the log"
ok "nothing else is set, and the log names it"

# 2. A USB trackpad of the user's own on that Mac is left alone.
dev 0003 05ac 0265 'Apple Inc. Magic Trackpad 2' 9; dev 0003 046d c52b 'Logitech USB Touchpad' 10; run
[ "$(lines 'write ')" = 1 ] && [ "$(lines 'Product_0265\|046d')" = 0 ] || fail "external USB trackpads got a file: $(cat "$T/rc")"
ok "external USB trackpads get none"

# 3. The same trackpad without a T2: nothing at all.
machine pc; mac_inputs; run
[ -z "$IDCRC" ] && [ ! -s "$T/log" ] || fail "no T2: $(cat "$T/rc" "$T/log")"
ok "nothing without a T2"

# 4. Another laptop's touchpad keeps the file and the lines it had.
machine pc; dev 0018 27C6 0D53 'GXTP7863:00 27C6:0D53 Touchpad' 5; run
grep -qx 'gestureProp.Change_Timeout = 0.02' "$L/Vendor_27c6_Product_0d53.idc" || fail "I2C touchpad: file changed"
[ "$(lines 'Vendor_27c6_Product_0d53.idc')" = 3 ] && [ "$(lines 'write ')" = 0 ] || fail "I2C touchpad: lines changed: $(cat "$T/rc")"
ok "other laptops' touchpads are as before"

# 5. TOUCHPAD_FLICK=0: the Mac's file goes, nothing is written; a PC gets no lines.
TOUCHPAD_FLICK=0
machine t2; mac_inputs; run
grep -qxF "    rm $MAC" "$T/rc" && [ "$(lines 'write \|chown\|chmod')" = 0 ] || fail "TOUCHPAD_FLICK=0 on the Mac: $(cat "$T/rc")"
machine pc; dev 0018 27C6 0D53 'GXTP7863:00 27C6:0D53 Touchpad' 5; run
[ -z "$IDCRC" ] || fail "TOUCHPAD_FLICK=0 on a PC: $(cat "$T/rc")"
ok "TOUCHPAD_FLICK=0 removes the Mac's file"

# 6. The switch's text in gbos.cfg says what it does on a Mac.
sed -n '/^#@option TOUCHPAD_FLICK/,/^#TOUCHPAD_FLICK=0/p' "$ROOT/usb/gbos.cfg" | grep -q 'T2' || fail "gbos.cfg does not say what TOUCHPAD_FLICK does on a T2 Mac"
ok "documented in gbos.cfg"
echo TOUCHPAD_IDC_TEST_PASS
