#!/bin/sh
# Test of tools/install_dualboot.sh's partition part (issue 145) against a fake disk: no real disk, no root needed, nothing on the
# machine is touched. The script runs as a copy with "[ -b" turned into "[ -e" so plain files stand in for the disk and its
# partitions, and with stubs on PATH for sgdisk, lsblk, blkid, mkfs.*, partprobe, udevadm, findmnt, id, mount and umount.
# The mount stub fails, so every run ends right after formatting (before the EFI, NVRAM and GRUB steps).
#   - first install: sgdisk's new partitions are found by their GPT name, although they have no filesystem label yet
#   - the same without udev (lsblk reports no LABEL/PARTTYPE, as under WSL): the ESP is found by its GPT type code EF00
#   - a second run on a finished install: nothing is created or formatted, and no serial is asked for
#   - the three empty partitions an aborted run left: found by GPT name, formatted (after the serial), no new ones created
#   - a leftover GBOSSYS alone: three new partitions, the leftover is not touched
#   - a wrong serial: nothing is written; --reformat asks for the serial and formats all three
#   - a second GBOSSYS filesystem (this disk or another): stopped before anything is written, since stage0 boots the first it finds
# Run: sh tools/test_install_dualboot.sh
ROOT=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
FAIL=0; N=0
ok() { N=$((N + 1)); echo "ok   $1"; }
bad() { N=$((N + 1)); FAIL=$((FAIL + 1)); echo "FAIL $1"; }

mkdir -p "$W/tools" "$W/bin"
sed 's/\[ -b /[ -e /g' "$ROOT/tools/install_dualboot.sh" > "$W/tools/install_dualboot.sh"
grep -q '\[ -b ' "$W/tools/install_dualboot.sh" && bad "copy still has [ -b"

# Stubs. State of the fake disk in $S (set per case): gpt (number start end code name...), fs/<part> (filesystem label),
# log (every write). UDEV=0 makes lsblk report no labels and no partition types.
cat > "$W/bin/sgdisk" <<'EOF'
#!/bin/sh
eval "disk=\${$#}"; d=${disk##*/}
if [ "$1" = -p ]; then
  echo "Disk $disk: 1000215216 sectors, 476.9 GiB"
  echo "Number  Start (sector)    End (sector)  Size       Code  Name"
  sort -n "$S/gpt" | while read -r n s e c name; do printf '%4s %15s %15s   1.0 GiB    %s  %s\n' "$n" "$s" "$e" "$c" "$name"; done
  exit 0
fi
echo "sgdisk $*" >> "$S/log"
while [ $# -gt 1 ]; do
  case "$1" in
    -c) name=${2#0:}; n=1; while grep -q "^$n " "$S/gpt"; do n=$((n + 1)); done
        echo "$n 0 0 $code $name" >> "$S/gpt"; : > "$S/dev/$d$n"; shift 2 ;;
    -t) code=${2#0:}; shift 2 ;;
    *) shift ;;
  esac
done
EOF
cat > "$W/bin/lsblk" <<'EOF'
#!/bin/sh
eval "disk=\${$#}"; d=${disk##*/}
# names that the installer turns into /dev/NAME = /dev/../<fake disk dir>/NAME, i.e. the fake partition files
pre=../${S#/}/dev/
case "$*" in
  *-dno\ SERIAL*) echo "S123 456"; exit 0 ;;
  *NAME,LABEL*) col=label ;;
  *NAME,PARTTYPE*) col=type ;;
  *) sort -n "$S/gpt" | while read -r n s e c name; do echo "$pre$d$n $name"; done; exit 0 ;;
esac
echo "$pre$d "
sort -n "$S/gpt" | while read -r n s e c name; do
  v=
  if [ "${UDEV:-1}" = 1 ]; then
    if [ $col = label ]; then v=$(cat "$S/fs/$d$n" 2>/dev/null); elif [ "$c" = EF00 ]; then v=c12a7328-f81f-11d2-ba4b-00a0c93ec93b; fi
  fi
  echo "$pre$d$n $v"
done
EOF
cat > "$W/bin/blkid" <<'EOF'
#!/bin/sh
case "$*" in
  *-t\ LABEL=*) l=${*#*-t LABEL=}; l=${l%% *}; r=2
    for f in "$S/fs/"*; do [ -f "$f" ] && [ "$(cat "$f")" = "$l" ] && { echo "$S/dev/${f##*/}"; r=0; }; done
    [ -f "$S/otherfs" ] && while read -r d dl; do [ "$dl" = "$l" ] && { echo "$d"; r=0; }; done < "$S/otherfs"
    exit $r ;;
esac
eval "p=\${$#}"; [ -f "$S/fs/${p##*/}" ] || exit 2; cat "$S/fs/${p##*/}"
EOF
cat > "$W/bin/mkfs.vfat" <<'EOF'
#!/bin/sh
eval "p=\${$#}"; while [ $# -gt 1 ]; do [ "$1" = -n ] && l=$2; shift; done
echo "mkfs.vfat $p $l" >> "$S/log"; echo "$l" > "$S/fs/${p##*/}"
EOF
cat > "$W/bin/mkfs.ext4" <<'EOF'
#!/bin/sh
eval "p=\${$#}"; v=; while [ $# -gt 1 ]; do [ "$1" = -L ] && l=$2; [ "$1" = verity ] && v=" verity"; shift; done
echo "mkfs.ext4 $p $l$v" >> "$S/log"; echo "$l" > "$S/fs/${p##*/}"
EOF
printf '#!/bin/sh\necho "mount $*" >> "$S/log"; exit 1\n' > "$W/bin/mount"
printf '#!/bin/sh\nexit 0\n' > "$W/bin/umount"
printf '#!/bin/sh\nexit 0\n' > "$W/bin/partprobe"
printf '#!/bin/sh\nexit 0\n' > "$W/bin/udevadm"
printf '#!/bin/sh\necho /dev/nvme9n1p2\n' > "$W/bin/findmnt"
printf '#!/bin/sh\necho 0\n' > "$W/bin/id"
chmod +x "$W/bin/"*

# newdisk CASE: the reporter's disk (issue 145): ESP, MSR, Windows, four recovery partitions, free space
newdisk() {
  S=$W/$1; export S; mkdir -p "$S/dev" "$S/fs"; : > "$S/log"
  cat > "$S/gpt" <<'EOF'
1 2048 526335 EF00 EFI system partition
2 526336 559103 0C01 Microsoft reserved partition
3 559104 607000000 0700 Basic data partition
4 607000001 607500000 2700 Basic data partition
5 607500001 608000000 2700 Basic data partition
6 608000001 608500000 2700 Basic data partition
7 608500001 609000000 2700 Basic data partition
EOF
  : > "$S/dev/sde"; for n in 1 2 3 4 5 6 7; do : > "$S/dev/sde$n"; done
  echo SYSTEM > "$S/fs/sde1"
}
# leftover NUMBER NAME: a partition with this GPT name and no filesystem
leftover() { echo "$1 0 0 8300 $2" >> "$S/gpt"; : > "$S/dev/sde$1"; }
# run ANSWER [ARGS]: the installer on the fake disk; ANSWER is typed at the serial prompt
run() {
  _ans=$1; shift
  echo "$_ans" | PATH="$W/bin:$PATH" sh "$W/tools/install_dualboot.sh" --target "$S/dev/sde" --data-size 128G --allow-internal "$@" > "$S/out" 2>&1
}
has() { grep -q -- "$1" "$S/log"; }   # patterns match the path end: /dev/sdeN, or /dev/../<dir>/dev/sdeN through lsblk

# 1. first install with udev: the new partitions have a GPT name but no filesystem label yet
newdisk c1; run "S123456"
grep -q 'Could not resolve' "$S/out" && bad "first install: $(tail -2 "$S/out")" || ok "first install: new partitions resolved"
has "mkfs.vfat .*/dev/sde8 GBOSSYS" && has "mkfs.ext4 .*/dev/sde9 GBOS_META" && has "mkfs.ext4 .*/dev/sde10 GBOS_DATA verity" &&
  ok "first install: sde8/9/10 formatted as GBOSSYS, GBOS_META, GBOS_DATA (verity)" || bad "first install mkfs: $(cat "$S/log")"
has "mount .*/dev/sde8" && ok "first install: reaches mounting GBOSSYS" || bad "first install did not reach mount: $(tail -3 "$S/out")"
grep -q 'EFI partition: .*/sde1$' "$S/out" && ok "ESP found (PARTTYPE)" || bad "ESP: $(grep -i efi "$S/out")"

# 2. a second run on that disk: nothing to create or format, no serial asked for
run ""
[ "$(grep -c 'sgdisk -n' "$S/log")" = 1 ] && [ "$(grep -c "mount .*/dev/sde8" "$S/log")" = 2 ] && ok "second run: no new partitions, GBOSSYS mounted again" ||
  bad "second run: $(cat "$S/log")"
[ "$(grep -c '^mkfs' "$S/log")" = 3 ] && ok "second run: nothing formatted" || bad "second run formatted: $(grep '^mkfs' "$S/log")"
grep -q 'serial number' "$S/out" && bad "second run asked for the serial" || ok "second run: no serial prompt"
grep -q 'Found existing gbOS86 partitions' "$S/out" && ok "second run: existing partitions found" || bad "second run: $(tail -3 "$S/out")"

# 3. without udev (WSL): no LABEL, no PARTTYPE from lsblk
newdisk c3; UDEV=0 run "S123456"; export UDEV=1
grep -q 'EFI partition: .*/sde1$' "$S/out" && ok "no udev: ESP found by GPT code EF00" || bad "no udev ESP: $(tail -2 "$S/out")"
has "mkfs.ext4 .*/dev/sde10 GBOS_DATA verity" && has "mount .*/dev/sde8" && ok "no udev: partitions resolved and formatted" ||
  bad "no udev: $(tail -2 "$S/out") $(cat "$S/log")"
UDEV=0 run ""; export UDEV=1
[ "$(grep -c '^mkfs' "$S/log")" = 3 ] && ! grep -q 'serial number' "$S/out" && ok "no udev, second run: found by GPT name and label, not formatted" ||
  bad "no udev second run: $(grep '^mkfs' "$S/log") $(tail -2 "$S/out")"

# 4. the state the reporter's first run left: three named partitions without a filesystem
newdisk c4; leftover 9 GBOSSYS; leftover 10 GBOS_META; leftover 11 GBOS_DATA; run "S123456"
has "mount .*/dev/sde9" && ! has "sgdisk -n" && ok "leftovers: no new partitions, GBOSSYS sde9 mounted" ||
  bad "leftovers: $(tail -2 "$S/out") $(cat "$S/log")"
has "mkfs.vfat .*/dev/sde9 GBOSSYS" && has "mkfs.ext4 .*/dev/sde10 GBOS_META" && has "mkfs.ext4 .*/dev/sde11 GBOS_DATA verity" &&
  ok "leftovers: sde9/10/11 formatted" || bad "leftovers mkfs: $(cat "$S/log")"
grep -q 'This formats the gbOS86 partition(s) .*sde9 .*sde10 .*sde11' "$S/out" && grep -q 'serial number' "$S/out" &&
  ok "leftovers: serial asked, the partitions to erase are named" || bad "leftovers prompt: $(grep -i 'formats\|serial' "$S/out")"

# 5. only a GBOSSYS leftover: three new partitions, the leftover untouched
newdisk c5; leftover 9 GBOSSYS; run "S123456"
has "sgdisk -n" && ok "one leftover: partitions created" || bad "one leftover: no sgdisk"
has "mkfs.vfat .*/dev/sde8 GBOSSYS" && has "mkfs.ext4 .*/dev/sde10 GBOS_META" && has "mkfs.ext4 .*/dev/sde11 GBOS_DATA verity" &&
  ok "one leftover: the new sde8/10/11 formatted" || bad "one leftover mkfs: $(cat "$S/log")"
has "mount .*/dev/sde8" && ! has ".*/dev/sde9 " && ok "one leftover: the old sde9 untouched, the new sde8 mounted" ||
  bad "one leftover: $(tail -2 "$S/out") $(cat "$S/log")"

# 6. a wrong serial writes nothing; --reformat asks for the serial and formats all three
newdisk c6; run "wrong"
grep -q 'Cancelled. Nothing was written' "$S/out" && [ ! -s "$S/log" ] && ok "wrong serial: nothing written" || bad "wrong serial: $(cat "$S/log")"
run "S123456"; : > "$S/log"; run "wrong" --reformat
grep -q 'Cancelled' "$S/out" && [ ! -s "$S/log" ] && ok "--reformat with a wrong serial: nothing written" || bad "--reformat wrong serial: $(cat "$S/log")"
run "S123456" --reformat
[ "$(grep -c '^mkfs' "$S/log")" = 3 ] && ok "--reformat: all three formatted" || bad "--reformat: $(cat "$S/log")"

# 7. a formatted GBOSSYS without GBOS_META/GBOS_DATA (an earlier attempt): a new set would make two GBOSSYS, so stop before writing
newdisk c7; leftover 9 GBOSSYS; echo GBOSSYS > "$S/fs/sde9"; run "S123456"
grep -q 'Another filesystem is already labelled GBOSSYS: .*sde9' "$S/out" && [ ! -s "$S/log" ] &&
  ok "second GBOSSYS on the disk: stopped, nothing written" || bad "second GBOSSYS on the disk: $(tail -2 "$S/out") $(cat "$S/log")"

# 8. a finished install, and another disk with a GBOSSYS filesystem: the second run stops too; alone it goes on
newdisk c8; run "S123456"; echo "/dev/nvme0n1p5 GBOSSYS" > "$S/otherfs"; : > "$S/log"; run ""
grep -q 'labelled GBOSSYS: /dev/nvme0n1p5\.' "$S/out" && ! grep -q 'sde8\.' "$S/out" && [ ! -s "$S/log" ] &&
  ok "GBOSSYS on another disk: stopped, only that one named" || bad "GBOSSYS on another disk: $(tail -2 "$S/out") $(cat "$S/log")"

sh -n "$ROOT/tools/install_dualboot.sh" && ok "sh -n" || bad "syntax"
echo "$N checks, $FAIL failed"
[ $FAIL = 0 ] && echo INSTALL_DUALBOOT_TEST_PASS
[ $FAIL = 0 ]
