#!/bin/sh
# Boot-time cuts from NVMe boot 30 (Latitude 7320): stage0's find_part reads the system disk's own partitions instead of findfs over
# every block device; hwdetect rewrites its ~1 s report on the second call only when the loaded modules changed; hook.sh polls for the
# fake boot disk's partitions instead of a fixed "sleep 1". Runs the scripts' own functions on a fake sysfs/dev tree.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail=0
ok() { echo "ok $1"; }
bad() { echo "FAIL $1"; fail=1; }

# --- stage0 find_part ---
sed -n '/^blk() {/p; /^ext4_label() {/p; /^find_part() {/,/^}/p' "$ROOT/usb/stage0_init.sh" > "$T/fp.sh"
grep -q '^find_part() {' "$T/fp.sh" && grep -q '^ext4_label() {' "$T/fp.sh" || { echo "FAIL: functions not found in stage0_init.sh"; exit 1; }
. "$T/fp.sh"
blk() { [ -f "$1" ]; }
FINDFS_CALLS=0; findfs() { FINDFS_CALLS=$((FINDFS_CALLS+1)); echo "$FINDFS_CALLS" > "$T/findfs.calls"; [ "$1" = LABEL=GBOS_DATA ] && [ -n "${FINDFS_DATA:-}" ] && echo "$FINDFS_DATA"; return 0; }
S=$T/sys; D=$T/dev; G=$T/gbos; mkdir -p "$S/class/block" "$S/devices/nvme0n1" "$D" "$G"
mkpart() { # name partname [ext4-label]
  mkdir -p "$S/devices/nvme0n1/$1"; echo 1 > "$S/devices/nvme0n1/$1/partition"
  printf 'MAJOR=259\nDEVNAME=%s\nDEVTYPE=partition\nPARTNAME=%s\n' "$1" "$2" > "$S/devices/nvme0n1/$1/uevent"
  ln -s "$S/devices/nvme0n1/$1" "$S/class/block/$1"
  head -c 4096 /dev/zero > "$D/$1"
  if [ -n "${3:-}" ]; then
    printf '\123\357' | dd of="$D/$1" bs=1 seek=1080 conv=notrunc 2>/dev/null
    printf '%s' "$3" | dd of="$D/$1" bs=1 seek=1144 conv=notrunc 2>/dev/null
  fi
}
ln -s "$S/devices/nvme0n1" "$S/class/block/nvme0n1"
mkpart nvme0n1p3 "Basic data partition"   # Windows
mkpart nvme0n1p5 GBOSSYS
mkpart nvme0n1p6 GBOS_DATA GBOS_DATA
export GBOS_SYSFS_ROOT=$S GBOS_DEV_ROOT=$D
DEV=/dev/nvme0n1p5
r=$(find_part GBOS_DATA); [ "$r" = "$D/nvme0n1p6 label" ] && ok "data by ext4 label on the system disk" || bad "data by label: '$r'"
[ -f "$T/findfs.calls" ] && bad "findfs was called for a partition on the system disk" || ok "no findfs scan for it"
: > "$G/metadata.img"
r=$(find_part GBOS_META); [ -z "$r" ] && [ ! -f "$T/findfs.calls" ] && ok "dual boot: no GBOS_META, metadata.img, no findfs scan" || bad "meta with image: '$r'"
rm -f "$G/metadata.img"
r=$(find_part GBOS_META); [ -z "$r" ] && [ -f "$T/findfs.calls" ] && ok "no GBOS_META and no image: findfs fallback runs" || bad "meta fallback: '$r'"
rm -f "$T/findfs.calls"
# A re-made partition: GPT name kept, no ext4 label.
head -c 4096 /dev/zero > "$D/nvme0n1p6"
r=$(find_part GBOS_DATA); [ "$r" = "$D/nvme0n1p6 GPT name" ] && ok "data by GPT name" || bad "data by GPT name: '$r'"
# Not on the system disk: findfs (all devices) finds it elsewhere.
sed -i 's/^PARTNAME=GBOS_DATA$/PARTNAME=other/' "$S/devices/nvme0n1/nvme0n1p6/uevent"
FINDFS_DATA=/dev/sda2; r=$(find_part GBOS_DATA); [ "$r" = "/dev/sda2 label (other disk)" ] && ok "other disk via findfs" || bad "other disk: '$r'"
FINDFS_DATA=; r=$(find_part GBOS_DATA); [ -z "$r" ] && ok "nothing found: empty" || bad "nothing: '$r'"
# A non-ext4 partition whose bytes at 1144 happen to spell the label is not taken (no EF53 magic).
printf 'GBOS_DATA' | dd of="$D/nvme0n1p3" bs=1 seek=1144 conv=notrunc 2>/dev/null
r=$(find_part GBOS_DATA); [ -z "$r" ] && ok "label without ext4 magic ignored" || bad "magic check: '$r'"
unset GBOS_SYSFS_ROOT GBOS_DEV_ROOT

# --- hwdetect report only when modules changed ---
sed -n '/^gbos_hwdetect() {/,/^}/p' "$ROOT/usb/hwdetect.sh" > "$T/hw.sh"
. "$T/hw.sh"
HWDETECT=1; GBOS_FWPATH=$T/fwpath; G=$T/nog
log() { echo "$*" >> "$T/log"; }
gbos_modules_mount() { return 1; }
REPORTS=0; gbos_hw_report() { REPORTS=$((REPORTS+1)); }
printf 'i915 1 0 - Live\nbtusb 1 0 - Live\n' > "$T/modules"; export GBOS_PROC_MODULES=$T/modules
GBOS_HW_REPORTED=
gbos_hwdetect 5;  [ $REPORTS = 1 ] && ok "first call writes the report" || bad "first call: $REPORTS reports"
gbos_hwdetect 15; [ $REPORTS = 1 ] && grep -q "report kept" "$T/log" && ok "second call, same modules: report kept" || bad "second call: $REPORTS"
printf 'btusb 1 0 - Live\ni915 1 0 - Live\n' > "$T/modules"
gbos_hwdetect 15; [ $REPORTS = 1 ] && ok "same modules in another order: kept" || bad "order: $REPORTS"
printf 'i915 1 0 - Live\nbtusb 1 0 - Live\niwlmvm 1 0 - Live\n' > "$T/modules"
gbos_hwdetect 15; [ $REPORTS = 2 ] && ok "a new module: report rewritten" || bad "new module: $REPORTS"

# --- hook.sh bootdisk: no fixed sleep ---
grep -q 'losetup -P /dev/loop6 $_bdi; sleep 1' "$ROOT/usb/hook.sh" && bad "hook.sh still sleeps 1 s after losetup -P" || ok "hook.sh bootdisk: no fixed sleep"
grep -q 'while \[ ! -e /sys/class/block/loop6p3 \] && \[ $_w -lt 40 \]; do sleep 0.05' "$ROOT/usb/hook.sh" && ok "hook.sh bootdisk: polls for loop6p3" || bad "bootdisk poll missing"

[ $fail = 0 ] && echo "test_boot_speed: PASS"
exit $fail
