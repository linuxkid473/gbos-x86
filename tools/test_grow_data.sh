#!/bin/sh
# Shell unit test of gbos_grow_data (usb/hook.sh): a persistent stick's GBOS_DATA grows to the end of a USB disk, and nothing
# else is ever touched (internal disks, a GBOS_DATA that is not last, too little free space, DATA_GROW=0).
# Fake sysfs and stub tools (they only record their arguments), no root.   sh tools/test_grow_data.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/growdata.XXXXXX"); trap 'rm -rf "$T"' EXIT
sed -n '/^# --- grow data/,/^# --- end grow data ---/p' "$HERE/../usb/hook.sh" > "$T/block.sh"
[ -s "$T/block.sh" ] || { echo "FAIL: marker block not found in hook.sh"; exit 1; }
fails=0
log() { echo "$*" >> "$T/log"; }
GBOS_SYSFS_ROOT=$T/sys; X=$T/x; L=$T/L; G=$T/G; mkdir -p "$X" "$L"
for t in sfdisk partx e2fsck resize2fs; do
  printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\nexit ${RC_%s:-0}\n' "$t" "$T" "$t" > "$X/$t"; chmod +x "$X/$t"
done
. "$T/block.sh"

# $1 = bus path (usb or nvme), $2 = disk size in sectors, $3.. = "name:start:size:partname"
mk() {
  rm -rf "$T/sys" "$T/log" "$T/calls"; _bus=$1; _size=$2; shift 2
  _dd=$T/sys/devices/pci0000:00/$_bus/block/sdb; mkdir -p "$_dd" "$T/sys/class/block"
  echo "$_size" > "$_dd/size"; ln -s "$_dd" "$T/sys/class/block/sdb"
  _i=0
  for _p in "$@"; do
    _i=$((_i+1)); IFS=: read -r _n _st _sz _pn <<P
$_p
P
    mkdir -p "$_dd/$_n"; echo "$_i" > "$_dd/$_n/partition"; echo "$_st" > "$_dd/$_n/start"; echo "$_sz" > "$_dd/$_n/size"
    printf 'DEVNAME=%s\nPARTNAME=%s\n' "$_n" "$_pn" > "$_dd/$_n/uevent"; ln -s "$_dd/$_n" "$T/sys/class/block/$_n"
  done
}
check() { if eval "$2"; then echo "ok - $1"; else echo "FAIL: $1"; sed 's/^/  /' "$T/log" "$T/calls" 2>/dev/null; fails=$((fails+1)); fi; }
calls() { cat "$T/calls" 2>/dev/null; }
DEV=/dev/sdb2
# looper layout: EFI 512M, GBOSSYS 12G, META 64M, DATA 8G = ends at sector 42076160; a 64 GB stick has 125045424 sectors
LOOPER="sdb1:2048:1048576:GBOS_EFI sdb2:1050624:25165824:GBOSSYS sdb3:26216448:131072:GBOS_META sdb4:26347520:15728640:GBOS_DATA"

unset DATA_GROW
mk usb1/1-1/1-1:1.0/host0/target0:0:0/0:0:0:0 125045424 $LOOPER; gbos_grow_data
check "USB stick with free space: relocate backup GPT, grow partition 4, check, resize" \
  '[ "$(calls | tr "\n" ";")" = "sfdisk --relocate gpt-bak-std /dev/sdb;sfdisk --no-reread --no-tell-kernel -N 4 /dev/sdb;partx -u -n 4 /dev/sdb;e2fsck -f -p /dev/sdb4;resize2fs /dev/sdb4;" ]'
check "it logs the free space" 'grep -q "grow data: sdb4 on USB disk sdb: 40512 MiB free after it, growing" "$T/log"'
mk nvme0/nvme0n1 125045424 $LOOPER; gbos_grow_data
check "an internal (non-USB) disk is never touched" '[ -z "$(calls)" ]'
mk usb1/1-1 42076160 $LOOPER; gbos_grow_data
check "a stick the image's size (nothing free) is left alone" '[ -z "$(calls)" ]'
mk usb1/1-1 $((42076160 + 33 + 2097152 - 1)) $LOOPER; gbos_grow_data
check "less than 1 GiB free is left alone" '[ -z "$(calls)" ]'
mk usb1/1-1 125045424 sdb1:2048:1048576:GBOS_EFI sdb2:1050624:25165824:GBOSSYS sdb4:26347520:15728640:GBOS_DATA sdb5:42076160:2048:OTHER; gbos_grow_data
check "GBOS_DATA that is not the last partition is left alone" '[ -z "$(calls)" ] && grep -q "not the last partition" "$T/log"'
mk usb1/1-1 125045424 sdb1:2048:1048576:EFI sdb2:1050624:12582912:gbOS86; gbos_grow_data
check "a live stick (no GBOS_DATA) is left alone" '[ -z "$(calls)" ]'
DATA_GROW=0; mk usb1/1-1 125045424 $LOOPER; gbos_grow_data
check "DATA_GROW=0 does nothing" '[ -z "$(calls)" ]'
unset DATA_GROW
export RC_sfdisk=1; mk usb1/1-1 125045424 $LOOPER; gbos_grow_data; unset RC_sfdisk
check "an sfdisk failure stops before e2fsck/resize2fs" '! calls | grep -q "resize2fs\|e2fsck" && grep -q "sfdisk FAILED" "$T/log"'
export RC_e2fsck=4; mk usb1/1-1 125045424 $LOOPER; gbos_grow_data; unset RC_e2fsck
check "an e2fsck error (rc 4) stops before resize2fs" '! calls | grep -q resize2fs && grep -q "e2fsck rc=4" "$T/log"'
export RC_e2fsck=1; mk usb1/1-1 125045424 $LOOPER; gbos_grow_data; unset RC_e2fsck
check "e2fsck rc 1 (fixed something) still resizes" 'calls | grep -q "^resize2fs /dev/sdb4"'
X= ; mkdir -p "$G/installer/bin"; mk usb1/1-1 125045424 $LOOPER; gbos_grow_data; X=$T/x
check "missing installer tools: logged, nothing run" '[ -z "$(calls)" ] && grep -q "gbos/installer/bin/sfdisk is missing" "$T/log"'
check "hook.sh calls it only on a system-volume start (FROM=nvme)" 'grep -qx "\[ \"\${FROM:-}\" = nvme \] && gbos_grow_data" "$HERE/../usb/hook.sh"'
check "fetch_installer_tools.sh fetches resize2fs" 'grep -q "resize2fs" "$HERE/fetch_installer_tools.sh"'

[ "$fails" = 0 ] && echo GROW_DATA_TEST_PASS || { echo "$fails check(s) failed"; exit 1; }
