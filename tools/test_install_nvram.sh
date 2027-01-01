#!/bin/sh
# usb/install.sh's startup entry in the firmware (efibootmgr): made on a PC with the loader of the install mode, never on an Apple
# machine (Intel Macs: docs/apple-t2.md), where the installer says how to start instead. Runs install.sh's own block with a fake
# /sys and /proc/mounts and a stub for the bundled tools.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
L=$T/log; I=$T/installer; mkdir -p "$L" "$I/bin" "$T/sys/class/dmi/id" "$T/sys/firmware/efi"; : > "$I/bin/efibootmgr"
echo "efivarfs $T/sys/firmware/efi/efivars efivarfs rw 0 0" > "$T/mounts"
{ grep '^on_apple() {.*}$' "$ROOT/usb/install.sh"
  sed -n '/^# Register Googlebook OS/,/^fi$/p' "$ROOT/usb/install.sh"; } | sed "s#/sys/#$T/sys/#g; s#/proc/mounts#$T/mounts#g" > "$T/block.sh"
grep -q 'tool efibootmgr -c' "$T/block.sh" || { echo "FAIL: the efibootmgr block was not found in usb/install.sh"; exit 1; }
say() { echo "$*" >> "$T/said"; }
tool() { echo "$*" >> "$T/calls"; }
modprobe() { :; }; mount() { :; }
fail=0
# run NAME VENDOR MODE EXPECTED_CALLS PATTERN
run() {
  : > "$T/said"; : > "$T/calls"
  if [ "$2" = - ]; then rm -f "$T/sys/class/dmi/id/sys_vendor"; else echo "$2" > "$T/sys/class/dmi/id/sys_vendor"; fi
  ( TARGET_EFI=/dev/nvme0n1p1; INSTALL_MODE=$3; . "$T/block.sh" )
  if [ "$(grep -c '^efibootmgr -c' "$T/calls")" != "$4" ]; then echo "FAIL $1: $(cat "$T/calls")"; fail=1; return; fi
  cat "$T/said" "$T/calls" | grep -qF -- "$5" || { echo "FAIL $1: no '$5' in: $(cat "$T/said" "$T/calls")"; fail=1; return; }
  echo "ok $1"
}
run "PC, next to another system" "Dell Inc." dualboot 1 '-d /dev/nvme0n1 -p 1 -L Googlebook OS (gbOS86) -l \EFI\gbos86\BOOTX64.EFI'
run "PC, clean install"          "LENOVO"    clean    1 '-l \EFI\BOOT\BOOTX64.EFI'
run "unknown vendor"             -           dualboot 1 '\EFI\gbos86\BOOTX64.EFI'
run "Mac, next to macOS"         "Apple Inc." dualboot 0 'docs/apple-t2.md'
run "Mac, clean install"         "Apple Inc." clean    0 'docs/apple-t2.md'
[ $fail = 0 ] && echo "test_install_nvram: PASS"
exit $fail
