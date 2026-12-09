#!/bin/sh
# test_grow_gbossys.sh: run install.sh's grow_gbossys block (Update growing an 8 GiB GBOSSYS to 12 GiB) on a sparse disk image with
# loop devices, using the stick's own partitioning tools (usb/installer). Needs docker with --privileged (loop devices) and ~1 GB of
# real disk space. Prints GROW_GBOSSYS_TEST_PASS.
#   case 1: EFI | GBOSSYS 8 GiB | GBOS_META | GBOS_DATA 30 GiB  -> new 12 GiB GBOSSYS after GBOS_DATA, old one removed, files equal,
#           GBOS_DATA's files intact and e2fsck clean, the old GBOSSYS's GPT attributes carried over
#   case 2: run it again: nothing happens (already 12 GiB)
#   case 3: power cut after the labels started to swap (GBOSOLD + GBOSNEW, no GBOSSYS): grow_resume finishes it
#   case 4: on battery: not grown
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
W=${TMPDIR:-/tmp}/gbos-grow-test.$$
mkdir -p "$W"
trap 'rm -rf "$W"' EXIT
sed -n '/^# >>> grow_gbossys/,/^# <<< grow_gbossys/p' "$ROOT/usb/install.sh" > "$W/grow.sh"
[ -s "$W/grow.sh" ] || { echo "grow_gbossys block not found in usb/install.sh"; exit 1; }
cat > "$W/run.sh" <<'EOS'
set -u
I=/i; L=/w/log; mkdir -p $L; : > $L/install.log
tool() { $I/lib/ld-musl-x86_64.so.1 --library-path $I/lib $I/bin/"$@"; }
say() { echo "$*"; }
log() { echo "LOG $*"; }
ask() { echo "$1"; REPLY=GROW; }
die() { echo "DIE: $*"; tail -20 $L/install.log; exit 9; }
fail=0
ok() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }
. /w/grow.sh
# busybox findfs and losetup, as on the stick (util-linux findfs answers from a label cache)
IMG=/w/disk.img; rm -f $IMG; truncate -s 48G $IMG
tool sfdisk -q $IMG <<EOF
label: gpt
size=64MiB, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="GBOS_EFI"
size=8GiB, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, name="GBOSSYS", attrs="GUID:63"
size=64MiB, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="GBOS_META"
size=30GiB, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="GBOS_DATA"
EOF
LD=$(losetup -f); losetup -P $LD $IMG; D=$LD; sleep 1; mdev -s
[ -b ${D}p4 ] || { echo "setup: no ${D}p4 (loop partitions)"; losetup -d $LD; exit 9; }
tool mkfs.fat -F 32 -n GBOS_EFI ${D}p1 >/dev/null
tool mkfs.fat -F 32 -n GBOSSYS ${D}p2 >/dev/null
tool mke2fs -q -t ext4 -L GBOS_DATA -O verity ${D}p4
mkdir -p /mnt/nsys /mnt/d
mount -t vfat ${D}p2 /mnt/nsys; mkdir -p /mnt/nsys/gbos/logs/boot-1 /mnt/nsys/gbos/update
head -c 50000000 /dev/urandom > /mnt/nsys/gbos/super.img; echo cfg > /mnt/nsys/gbos/gbos.cfg; echo log > /mnt/nsys/gbos/logs/boot-1/kmsg.log
(cd /mnt/nsys && find . -type f -exec md5sum {} + | sort -k2) > /w/sys.sum; umount /mnt/nsys
mount ${D}p4 /mnt/d; mkdir -p /mnt/d/media/0; head -c 30000000 /dev/urandom > /mnt/d/media/0/a.bin; echo data > /mnt/d/b.txt
(cd /mnt/d && find . -type f -exec md5sum {} + | sort -k2) > /w/data.sum; umount /mnt/d
OLD_ATTR=$(tool sfdisk --part-attrs $D 2)

echo "== case 4: on battery"
mkdir -p /w/psu/BAT0; echo Battery > /w/psu/BAT0/type; echo Discharging > /w/psu/BAT0/status
mount -t vfat ${D}p2 /mnt/nsys; NSYS=${D}p2; GROW_PSU=/w/psu grow_gbossys $NSYS; umount /mnt/nsys
ok "on battery: GBOSSYS not grown" '[ "$(cat /sys/class/block/$(basename ${D}p2)/size)" = 16777216 ]'

echo "== case 1: grow"
echo Charging > /w/psu/BAT0/status
mount -t vfat ${D}p2 /mnt/nsys; NSYS=${D}p2; GROW_PSU=/w/psu grow_gbossys $NSYS
ok "NSYS is a new partition" '[ "$NSYS" != "${D}p2" ] && [ -b "$NSYS" ]'
ok "new GBOSSYS is 12 GiB" '[ "$(cat /sys/class/block/$(basename $NSYS)/size)" = 25165824 ]'
ok "new GBOSSYS mounted at /mnt/nsys" 'grep -q "^$NSYS /mnt/nsys " /proc/mounts'
(cd /mnt/nsys && find . -type f -exec md5sum {} + | sort -k2) > /w/sys2.sum; umount /mnt/nsys
ok "every GBOSSYS file copied" 'cmp -s /w/sys.sum /w/sys2.sum'
ok "label GBOSSYS on the new one" '[ "$(tool fatlabel $NSYS)" = GBOSSYS ]'
ok "old partition removed" '! tool sfdisk -d $D | grep -q "^${D}p2 "'
ok "only one partition named GBOSSYS" '[ "$(tool sfdisk -d $D | grep -c name=\"GBOSSYS\")" = 1 ]'
ok "GPT attributes carried over ($OLD_ATTR)" '[ "$(tool sfdisk --part-attrs $D $(cat /sys/class/block/$(basename $NSYS)/partition))" = "$OLD_ATTR" ]'
ok "GBOS_DATA partition 18 GiB" '[ "$(cat /sys/class/block/$(basename ${D}p4)/size)" = 37748736 ]'
ok "GBOS_DATA e2fsck clean" 'tool e2fsck -fn ${D}p4 >/dev/null 2>&1'
mount ${D}p4 /mnt/d; (cd /mnt/d && find . -type f -exec md5sum {} + | sort -k2) > /w/data2.sum; umount /mnt/d
ok "GBOS_DATA files intact" 'cmp -s /w/data.sum /w/data2.sum'
ok "fsck.fat clean" 'tool fsck.fat -n $NSYS >/dev/null 2>&1'

echo "== case 2: again"
mount -t vfat $NSYS /mnt/nsys; N0=$NSYS; grow_gbossys $NSYS > /w/again.txt; umount /mnt/nsys
ok "second run does nothing" '[ "$NSYS" = "$N0" ] && ! grep -q GROW /w/again.txt'

echo "== case 3: power cut while swapping labels"
tool sfdisk --force --no-reread --append $D >/dev/null 2>&1 <<EOF
size=8GiB, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, name="GBOSSYS"
EOF
gp_rescan $D
O=$(tool sfdisk -d $D | grep -E "size= *16777216," | cut -d' ' -f1)
tool mkfs.fat -F 32 -n GBOSOLD $O >/dev/null; tool fatlabel $NSYS GBOSNEW
grow_resume
ok "resume: new one is GBOSSYS again" '[ "$(tool fatlabel $NSYS)" = GBOSSYS ]'
ok "resume: GBOSOLD removed" '[ -z "$(findfs LABEL=GBOSOLD 2>/dev/null)" ] && ! tool sfdisk -d $D | grep -q "^$O "'

losetup -d $LD
chown -R ${HOST_UID:-0} /w
[ $fail = 0 ] && echo GROW_GBOSSYS_TEST_PASS || { echo GROW_GBOSSYS_TEST_FAIL; tail -30 $L/install.log; chown -R ${HOST_UID:-0} /w; exit 1; }
EOS
# Never bind the host's /dev: install.sh runs `mdev -s`, which would re-create the host's device nodes root-only (/dev/null too).
# The container's own /dev gets the loop partition nodes from mdev, as stage0 does on the stick.
docker run --rm --privileged -e HOST_UID=$(id -u) -v "$W":/w -v "$ROOT/usb/installer":/i:ro alpine:latest sh /w/run.sh
