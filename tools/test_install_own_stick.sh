#!/bin/sh
# usb/install.sh must not take the stick it runs from for an installed system, nor a boot manager on it for the kernel. Runs install.sh's own
# lines on a fake /sys, /dev and stick, with stubs for the disk tools:
#   - a stick made from the persistent image (own GBOS_EFI, GBOS_META, GBOS_DATA): dual-boot goes ahead and makes metadata.img, Update accepts the laptop's disk
#   - an install on the internal disk, or in the free space of the stick's own disk, still counts as one
#   - Update can enlarge GBOSSYS next to the laptop's GBOS_DATA although the stick has a GBOS_DATA too
#   - the EFI partition is taken from the target disk, never from the stick, for a dual-boot as well as for an Update: by its GPT type, and
#     only without one by its label. An Update looks on the other internal disks when its own has none
#   - with gbOS86 on two internal disks, Update accepts the EFI partition of either
#   - when blkid doesn't run, an install is still noticed
#   - the kernel is a Linux kernel, not rEFInd or shim in EFI/BOOT
# Usage: tools/test_install_own_stick.sh
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd); I=$ROOT/usb/install.sh
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

# install.sh's lines, with the system's folders moved into $W (/dev/$... only: /dev/null stays)
part() { sed -n "$1" "$I" | sed -e "s#/sys/class/block#$W/sys/class/block#g" -e "s#/mnt/#$W/mnt/#g" -e "s#/gbos/EFI#$W/gbos/EFI#g" -e "s#/dev/\\\$#$W/dev/\$#g" -e 's#\[ -b #[ -e #g'; }
{ part '/^# >>> grow_gbossys/,/^# <<< grow_gbossys/p' | sed "s#/sys/block/#$W/sys/class/block/#g"; part '/^installed_parts() {/,/^}/p'; part '/^efi_on() {/,/^}/p'; part '/^internal_efi() {/,/^}/p'; part '/^is_kernel() {/p'; } > "$W/fn.sh"
part '/^KERNEL=""$/,/^\[ -f "\$KERNEL" \]/p' > "$W/kernel.sh"
part '/is not a gbOS86 EFI partition/p' > "$W/update.sh"
part '/^  say "Dual-boot on \$TD/,/no EFI system partition found/p' > "$W/dual.sh"
part '/^# If physical GBOS_META is absent/,/^fi$/p' > "$W/meta.sh"
for f in kernel update dual meta; do [ -s "$W/$f.sh" ] || { echo "FAIL: install.sh's $f lines not found"; exit 1; }; done

# stubs: $W/parts has one line per partition: node disk GPT-type file-system-label GPT-name
node() { echo "$W/dev/$1"; }
tool() {
  case "$1" in
    blkid) [ -z "${NOBLKID:-}" ] || return 127
           eval "_n=\${$#}"; while read -r p d t l n; do [ "$W/dev/$p" = "$_n" ] && echo "$_n: LABEL_FATBOOT=\"$l\" LABEL=\"$l\" TYPE=\"vfat\" PART_ENTRY_NAME=\"$n\""; done < "$W/parts" ;;
    sfdisk) echo "label: gpt"; while read -r p d t l n; do [ "$W/dev/$d" = "$3" ] && echo "$W/dev/$p : start= 1, size= 1, type=$t, name=\"$n\""; done < "$W/parts" ;;
    mke2fs) echo "$*" >> "$W/log" ;;
  esac
}
findfs() { while read -r p d t l n; do [ "LABEL=$l" = "$1" ] && { echo "$W/dev/$p"; return 0; }; done < "$W/parts"; return 1; }   # the first one
say() { echo "$*" >> "$W/log"; }
ask() { echo "ASK $1" >> "$W/log"; REPLY=no; }
die() { echo "DIED: $*"; exit 9; }
. "$W/fn.sh"
ESP=C12A7328-F81F-11D2-BA4B-00A0C93EC93B
machine() { # stdin: the partitions. Makes /sys/class/block and /dev like the kernel and mdev do
  rm -rf "$W/sys" "$W/dev" "$W/mnt" "$W/log"; mkdir -p "$W/sys/class/block" "$W/dev" "$W/mnt/nsys/gbos"; grep -v '^$' > "$W/parts"
  while read -r p d t l n; do
    mkdir -p "$W/sys/devices/$d/$p"; echo 1 > "$W/sys/devices/$d/$p/partition"; : > "$W/dev/$p"; : > "$W/dev/$d"
    echo 2048 > "$W/sys/devices/$d/$p/start"; echo 16777216 > "$W/sys/devices/$d/$p/size"; echo 999999999 > "$W/sys/devices/$d/size"   # 8 GiB
    ln -s "../../devices/$d/$p" "$W/sys/class/block/$p"; [ -e "$W/sys/class/block/$d" ] || ln -s "../../devices/$d" "$W/sys/class/block/$d"
  done < "$W/parts"
}
# dual TARGET: the dual-boot checks on that disk; prints the EFI partition they chose, or why they stopped
dual() { ( L=$W/log.d; mkdir -p "$L"; T=$1; TD=$(node "$1"); TARGET_EFI=; . "$W/dual.sh"; echo "EFI ${TARGET_EFI##*/}" ); }
meta() { ( L=$W/log.d; T=$1; rm -f "$W/mnt/nsys/gbos/metadata.img"; . "$W/meta.sh"; [ -f "$W/mnt/nsys/gbos/metadata.img" ] && echo made || echo none ) 2>/dev/null; }
grow() { ( L=$W/log.d; GROW_PSU=$W/none; rm -f "$W/log"; grow_gbossys "$(node "$1")"; grep -o "Type GROW\|not grown" "$W/log" | head -n 1 ) 2>/dev/null; }
update() { ( T=; NEFI=$(node "$1"); SHARED_EFI=0; . "$W/update.sh"; echo accepted ); }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', expected '$3'"; fi; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1: got '$2', expected '$3'" ;; esac; }

PERSISTENT="sda1 sda $ESP GBOS_EFI GBOS_EFI
sda2 sda X GBOS GBOSSYS
sda3 sda X GBOS_META GBOS_META
sda4 sda X GBOS_DATA GBOS_DATA"
STICKDISK=sda; DEV=$(node sda2)

machine <<E
$PERSISTENT
nvme0n1p1 nvme0n1 $ESP EFI EFI
nvme0n1p2 nvme0n1 X Windows Basic
E
expect "persistent stick, no install: dual-boot goes ahead" "$(dual nvme0n1)" "EFI nvme0n1p1"
expect "persistent stick: the new install gets its metadata.img" "$(meta nvme0n1)" made
has "persistent stick's own disk as the target: refused" "$(dual sda)" "already exists"

machine <<E
$PERSISTENT
nvme0n1p1 nvme0n1 $ESP GBOS_EFI GBOS_EFI
nvme0n1p2 nvme0n1 X GBOSSYS GBOSSYS
nvme0n1p3 nvme0n1 X GBOS_META GBOS_META
nvme0n1p4 nvme0n1 X GBOS_DATA GBOS_DATA
E
expect "persistent stick, clean install on the laptop: Update accepts its EFI partition" "$(update nvme0n1p1)" accepted
expect "persistent stick: Update offers to enlarge the laptop's GBOSSYS" "$(grow nvme0n1p2)" "Type GROW"
has "persistent stick: some other EFI partition is still refused" "$(update sda1)" "is not a gbOS86 EFI partition"
has "an install on the internal disk: no second dual-boot" "$(dual nvme0n1)" "already exists"
has "the same when blkid doesn't run" "$(NOBLKID=1 dual nvme0n1)" "already exists"
expect "an install with GBOS_META needs no metadata.img" "$(meta nvme0n1)" none

machine <<E
sda1 sda $ESP EFI EFI
sda2 sda X GBOS gbOS86
sda3 sda X GBOSSYS GBOSSYS
sda4 sda X GBOS_DATA GBOS_DATA
nvme0n1p1 nvme0n1 $ESP EFI EFI
E
has "an install in the free space of the stick's disk: no second dual-boot" "$(dual nvme0n1)" "already exists"

machine <<E
$PERSISTENT
nvme0n1p1 nvme0n1 $ESP EFI EFI
nvme0n1p2 nvme0n1 X GBOSSYS GBOSSYS
E
expect "only the stick has a GBOS_DATA: nothing to enlarge from" "$(grow nvme0n1p2)" "not grown"

machine <<E
sda1 sda $ESP EFI EFI
sda2 sda X GBOS gbOS86
nvme0n1p1 nvme0n1 X Data EFI
E
has "no EFI partition on the target: the stick's is not used instead" "$(dual nvme0n1)" "no EFI system partition found"
machine <<E
sda1 sda $ESP EFI EFI
sda2 sda X GBOS gbOS86
nvme0n1p1 nvme0n1 X SYSTEM Basic
E
expect "an EFI partition without the GPT type is found by its label on the target" "$(dual nvme0n1)" "EFI nvme0n1p1"
machine <<E
sda1 sda $ESP EFI EFI
sda2 sda X GBOS gbOS86
nvme0n1p1 nvme0n1 X SYSTEM Basic
nvme0n1p2 nvme0n1 X GBOSSYS GBOSSYS
E
update_efi() { efi=$(internal_efi "$(node "$1")"); echo "EFI ${efi##*/}"; }
expect "the same for an Update of that install" "$(update_efi nvme0n1p2)" "EFI nvme0n1p1"
machine <<E
sda1 sda $ESP EFI EFI
sda2 sda X GBOS gbOS86
nvme0n1p1 nvme0n1 X EFI Data
nvme0n1p2 nvme0n1 $ESP NO_NAME Basic
E
expect "the GPT type decides, not the label: dual-boot" "$(dual nvme0n1)" "EFI nvme0n1p2"
machine <<E
sda1 sda $ESP EFI EFI
sda2 sda X GBOS gbOS86
nvme0n1p1 nvme0n1 X EFI Data
nvme0n1p2 nvme0n1 $ESP NO_NAME Basic
nvme0n1p3 nvme0n1 X GBOSSYS GBOSSYS
nvme1n1p1 nvme1n1 $ESP GBOS_EFI GBOS_EFI
nvme1n1p2 nvme1n1 X Data GBOSSYS2
E
expect "the GPT type decides, not the label: Update" "$(update_efi nvme0n1p3)" "EFI nvme0n1p2"
expect "no EFI partition on the disk with GBOSSYS: Update takes the one of another internal disk" "$(rm -f "$W/parts.2"; grep -v '^nvme0n1p[12] ' "$W/parts" > "$W/parts.2"; cp "$W/parts.2" "$W/parts"; update_efi nvme0n1p3)" "EFI nvme1n1p1"

machine <<E
sda1 sda $ESP EFI EFI
sda2 sda X GBOS gbOS86
nvme0n1p1 nvme0n1 $ESP GBOS_EFI GBOS_EFI
nvme0n1p2 nvme0n1 X GBOSSYS GBOSSYS
nvme1n1p1 nvme1n1 $ESP GBOS_EFI GBOS_EFI
nvme1n1p2 nvme1n1 X GBOSSYS GBOSSYS
E
expect "gbOS86 on two internal disks: Update accepts the first one's EFI partition" "$(update nvme0n1p1)" accepted
expect "gbOS86 on two internal disks: and the second one's" "$(update nvme1n1p1)" accepted

# kernels: a bzImage has "HdrS" at 0x202
linux() { mkdir -p "$(dirname "$1")"; { head -c 514 /dev/zero; printf 'HdrS%s' "$2"; } > "$1"; }
manager() { mkdir -p "$(dirname "$1")"; { printf MZ; head -c 2000 /dev/zero; } > "$1"; }
pick() { ( G=$W/gbos/gbos; . "$W/kernel.sh"; echo "${KERNEL#$W}" ); }
stick() { rm -rf "$W/mnt/stickefi" "$W/gbos"; mkdir -p "$W/mnt/stickefi" "$W/gbos/gbos"; }
stick; linux "$W/mnt/stickefi/EFI/BOOT/BOOTX64.EFI" a; linux "$W/gbos/EFI/BOOT/BOOTX64.EFI" a
expect "kernel of an ordinary stick" "$(pick)" /mnt/stickefi/EFI/BOOT/BOOTX64.EFI
stick; linux "$W/mnt/stickefi/EFI/gbos/vmlinuz.efi" a; manager "$W/mnt/stickefi/EFI/BOOT/BOOTX64.EFI"; linux "$W/gbos/EFI/gbos86/BOOTX64.EFI" b
expect "kernel of a Secure Boot stick: the signed one" "$(pick)" /mnt/stickefi/EFI/gbos/vmlinuz.efi
stick; manager "$W/mnt/stickefi/EFI/BOOT/BOOTX64.EFI"; manager "$W/gbos/EFI/BOOT/BOOTX64.EFI"; linux "$W/gbos/EFI/gbos86/BOOTX64.EFI" b
expect "rEFInd in EFI/BOOT, the kernel in EFI/gbos86 of the GBOS volume" "$(pick)" /gbos/EFI/gbos86/BOOTX64.EFI
stick; manager "$W/mnt/stickefi/EFI/BOOT/BOOTX64.EFI"; linux "$W/gbos/EFI/BOOT/BOOTX64.EFI" b
expect "rEFInd on the EFI partition only" "$(pick)" /gbos/EFI/BOOT/BOOTX64.EFI
stick; manager "$W/mnt/stickefi/EFI/BOOT/BOOTX64.EFI"
has "only a boot manager: stops" "$(pick)" DIED

[ $fail = 0 ] && echo "test_install_own_stick: PASS"
exit $fail
