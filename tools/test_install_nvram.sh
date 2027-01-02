#!/bin/sh
# usb/install.sh's startup entry in the firmware (efibootmgr): made on a PC with the loader of the install mode, never on an Apple
# machine (Intel Macs: docs/apple-t2.md). And the closing text, which says how to start gbOS86: a Mac has no F12 and no GRUB, next to
# macOS it needs one more step first, and after a clean install there is no macOS for that step. Runs install.sh's own blocks with a
# fake /sys and /proc/mounts and a stub for the bundled tools.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
L=$T/log; I=$T/installer; mkdir -p "$L" "$I/bin" "$T/sys/class/dmi/id" "$T/sys/firmware/efi"; : > "$I/bin/efibootmgr"
echo "efivarfs $T/sys/firmware/efi/efivars efivarfs rw 0 0" > "$T/mounts"
{ grep '^on_apple() {.*}$' "$ROOT/usb/install.sh"
  sed -n '/^# Register Googlebook OS/,/^fi$/p' "$ROOT/usb/install.sh"
  sed -n '/^umount \/mnt\/nefi \/mnt\/nsys/,/^say "  2) Power off system"/p' "$ROOT/usb/install.sh"; } | sed "s#/sys/#$T/sys/#g; s#/proc/mounts#$T/mounts#g" > "$T/block.sh"
grep -q 'tool efibootmgr -c' "$T/block.sh" || { echo "FAIL: the efibootmgr block was not found in usb/install.sh"; exit 1; }
grep -q 'successfully installed' "$T/block.sh" && grep -q 'Power off system' "$T/block.sh" || { echo "FAIL: the closing text was not found in usb/install.sh"; exit 1; }
say() { echo "$*" >> "$T/said"; }
tool() { echo "$*" >> "$T/calls"; }
modprobe() { :; }; mount() { :; }; umount() { :; }; sync() { :; }; log() { :; }
fail=0
# run NAME VENDOR MODE EXPECTED_CALLS PATTERN HOW_TO_START
run() {
  : > "$T/said"; : > "$T/calls"
  if [ "$2" = - ]; then rm -f "$T/sys/class/dmi/id/sys_vendor"; else echo "$2" > "$T/sys/class/dmi/id/sys_vendor"; fi
  ( TD=/dev/nvme0n1; TARGET_EFI=/dev/nvme0n1p1; INSTALL_MODE=$3; . "$T/block.sh" )
  if [ "$(grep -c '^efibootmgr -c' "$T/calls")" != "$4" ]; then echo "FAIL $1: $(cat "$T/calls")"; fail=1; return; fi
  cat "$T/said" "$T/calls" | grep -qF -- "$5" || { echo "FAIL $1: no '$5' in: $(cat "$T/said" "$T/calls")"; fail=1; return; }
  how=$(grep -i -o 'F12 / F9 / Esc\|GRUB or UEFI (F12)\|docs/apple-t2.md\|hold Option\|Reboot into gbOS86 now\|Reboot now' "$T/said" | tr 'H\n' 'h;')
  [ "$how" = "$6;" ] || { echo "FAIL $1: the closing text has '$how', expected '$6;'"; fail=1; return; }
  echo "ok $1"
}
run "PC, next to another system" "Dell Inc." dualboot 1 '-d /dev/nvme0n1 -p 1 -L Googlebook OS (gbOS86) -l \EFI\gbos86\BOOTX64.EFI' 'GRUB or UEFI (F12);Reboot into gbOS86 now'
run "PC, clean install"          "LENOVO"    clean    1 '-l \EFI\BOOT\BOOTX64.EFI' 'F12 / F9 / Esc;Reboot into gbOS86 now'
run "unknown vendor"             -           dualboot 1 '\EFI\gbos86\BOOTX64.EFI' 'GRUB or UEFI (F12);Reboot into gbOS86 now'
run "Mac, next to macOS"         "Apple Inc." dualboot 0 'no startup entry is made' 'docs/apple-t2.md;hold Option;Reboot now'
run "Mac, clean install"         "Apple Inc." clean    0 'no startup entry is made' 'hold Option;Reboot now'
[ $fail = 0 ] && echo "test_install_nvram: PASS"
exit $fail
