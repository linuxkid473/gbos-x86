#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
HOOK=$ROOT/usb/hook.sh
CFG=$ROOT/usb/gbos.cfg
BUILDER=$ROOT/tools/make_gbos86_image.sh
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

sed -n '/^gbos_configure_boot_debug() {/,/^}/p' "$HOOK" > "$TMP/functions.sh"
sed -n '/^gbos_configure_kvm_trace() {/,/^}/p' "$HOOK" >> "$TMP/functions.sh"
sed -n '/^gbos_hide_boot_usb_from_vold() {/,/^}/p' "$HOOK" >> "$TMP/functions.sh"
sed -n '/^gbos_vold_boot_disk() {/,/^}/p' "$HOOK" >> "$TMP/functions.sh"
sed -n '/^gbos_stage0_data_blk() {/,/^}/p' "$HOOK" >> "$TMP/functions.sh"
sed -n '/^gbos_stage0_fstab_overlay() {/,/^}/p' "$HOOK" >> "$TMP/functions.sh"
. "$TMP/functions.sh"

DEBUG_LOGS=0
gbos_configure_boot_debug
[ -z "$GBOS_LOGCAT_START" ] && [ -z "$GBOS_DEBUG_DIAGNOSTIC_START" ] && [ -z "$GBOS_DRM_DEBUG_STOP" ]
DEBUG_LOGS=1
gbos_configure_boot_debug
[ "$GBOS_LOGCAT_START" = '    start gbos_logcat
    start gbos_logcat_boot' ]
[ "$GBOS_LOGCAT_FILTER" = ' pixel-thermal:W keystore2:F' ]
LOGCAT_FULL=1
gbos_configure_boot_debug
[ -z "$GBOS_LOGCAT_FILTER" ]
unset LOGCAT_FULL
grep -q '^service gbos_logcat_boot /system/bin/timeout 600 /system/bin/logcat .*-f /postinstall/gbos/logs/boot-\$N/logcat-boot.txt\$GBOS_LOGCAT_FILTER$' "$HOOK"
grep -q '^service gbos_logcat /system/bin/logcat .*/logcat.txt\$GBOS_LOGCAT_FILTER$' "$HOOK"
case "$GBOS_DEBUG_DIAGNOSTIC_START" in
  *'start gbos_audiodiag'*'start gbos_displaydiag'*'start gbos_aidiag'*) ;;
  *) echo "DEBUG_LOGS did not enable the expected diagnostics" >&2; exit 1;;
esac
[ "$GBOS_DRM_DEBUG_STOP" = '    write /sys/module/drm/parameters/debug 0' ]

KVM_TRACE=0
gbos_configure_kvm_trace
[ -z "$GBOS_KVM_TRACE_SETUP" ] && [ -z "$GBOS_KVM_TRACE_ON" ] && [ -z "$GBOS_KVM_TRACE_STOP" ]
KVM_TRACE=1
gbos_configure_kvm_trace
case "$GBOS_KVM_TRACE_SETUP" in
  *'events/kvm/kvm_exit/enable 1'*'events/kvm/kvm_mmio/enable 1'*) ;;
  *) echo "KVM_TRACE did not enable the expected events" >&2; exit 1;;
esac
[ "$GBOS_KVM_TRACE_ON" = '    write /sys/kernel/tracing/tracing_on 1' ]
[ "$GBOS_KVM_TRACE_STOP" = '    write /sys/kernel/tracing/tracing_on 0' ]

cat > "$TMP/fstab" <<'EOF'
/dev/block/by-name/system /system erofs ro wait,first_stage_mount
/dev/block/by-name/userdata /data ext4 noatime,nosuid,nodev wait,check,encryptable=userdata
/dev/block/by-name/metadata /metadata ext4 noatime,nosuid,nodev wait,first_stage_mount
/devices/*/usb* auto auto defaults voldmanaged=usb:auto
EOF
cat > "$TMP/expected" <<'EOF'
/dev/block/by-name/system /system erofs ro wait,first_stage_mount
LABEL=gbos-data-mounted-by-stage0 /data ext4 noatime,nosuid,nodev wait,check,encryptable=userdata
/dev/block/by-name/metadata /metadata ext4 noatime,nosuid,nodev wait,first_stage_mount
EOF
gbos_stage0_fstab_overlay "$TMP/fstab" 0 > "$TMP/actual"
diff -u "$TMP/expected" "$TMP/actual"
cat > "$TMP/expected-usb" <<'EOF'
/dev/block/by-name/system /system erofs ro wait,first_stage_mount
LABEL=gbos-data-mounted-by-stage0 /data ext4 noatime,nosuid,nodev wait,check,encryptable=userdata
/dev/block/by-name/metadata /metadata ext4 noatime,nosuid,nodev wait,first_stage_mount
/devices/*/usb* auto auto defaults voldmanaged=usb:auto
EOF
gbos_stage0_fstab_overlay "$TMP/fstab" 1 > "$TMP/actual"
diff -u "$TMP/expected-usb" "$TMP/actual"
cat > "$TMP/expected-datablk" <<'EOF'
/dev/block/by-name/system /system erofs ro wait,first_stage_mount
/dev/block/nvme0n1p4 /data ext4 noatime,nosuid,nodev first_stage_mount,quota,reservedsize=128M
/dev/block/by-name/metadata /metadata ext4 noatime,nosuid,nodev wait,first_stage_mount
/devices/*/usb* auto auto defaults voldmanaged=usb:auto
EOF
gbos_stage0_fstab_overlay "$TMP/fstab" 1 0 /dev/block/nvme0n1p4 > "$TMP/actual"
diff -u "$TMP/expected-datablk" "$TMP/actual"
mkdir -p "$TMP/blksys/class/block/nvme0n1/nvme0n1p2" "$TMP/blksys/class/block/nvme0n1/nvme0n1p4" "$TMP/blksys/class/block/loop1"
ln -s nvme0n1/nvme0n1p2 "$TMP/blksys/class/block/nvme0n1p2"
ln -s nvme0n1/nvme0n1p4 "$TMP/blksys/class/block/nvme0n1p4"
: > "$TMP/blksys/class/block/nvme0n1/nvme0n1p2/partition"
: > "$TMP/blksys/class/block/nvme0n1/nvme0n1p4/partition"
printf 'PARTNAME=GBOS_DATA\n' > "$TMP/blksys/class/block/nvme0n1/nvme0n1p4/uevent"
printf '/dev/nvme0n1p4 /new/data ext4 rw,noatime 0 0\n' > "$TMP/mounts-nvme"
printf '/dev/loop1 /new/data ext4 rw,noatime 0 0\n' > "$TMP/mounts-loop"
printf 'tmpfs /new/data tmpfs rw,nosuid,nodev 0 0\n' > "$TMP/mounts-tmpfs"
: > "$TMP/mounts-empty"
[ "$(PROC_MOUNTS="$TMP/mounts-nvme" GBOS_SYSFS_ROOT="$TMP/blksys" SYS=/dev/nvme0n1p2 gbos_stage0_data_blk)" = /dev/block/nvme0n1p4 ]
[ "$(PROC_MOUNTS="$TMP/mounts-loop" GBOS_SYSFS_ROOT="$TMP/blksys" SYS=/dev/nvme0n1p2 gbos_stage0_data_blk)" = /dev/block/loop1 ]
[ -z "$(PROC_MOUNTS="$TMP/mounts-tmpfs" GBOS_SYSFS_ROOT="$TMP/blksys" SYS=/dev/nvme0n1p2 FROM=nvme DEV=/dev/nvme0n1p2 GBOS_DEV_ROOT="$TMP" GBOS_FINDFS=0 gbos_stage0_data_blk)" ]
[ "$(PROC_MOUNTS="$TMP/mounts-empty" GBOS_SYSFS_ROOT="$TMP/blksys" SYS=/dev/nvme0n1p2 FROM=nvme DEV=/dev/nvme0n1p2 GBOS_DEV_ROOT="$TMP" GBOS_FINDFS=0 gbos_stage0_data_blk)" = /dev/block/nvme0n1p4 ]
[ -z "$(PROC_MOUNTS="$TMP/mounts-empty" GBOS_SYSFS_ROOT="$TMP/blksys" SYS=/dev/nvme0n1p2 FROM=stick DEV=/dev/nvme0n1p2 GBOS_DEV_ROOT="$TMP" GBOS_FINDFS=0 gbos_stage0_data_blk)" ]

BOOT_PART_SYS=$TMP/sys/devices/pci0000:00/usb1/1-2/1-2:1.0/host0/target0:0:0/0:0:0:0/block/sda/sda2
EXTERNAL_PART_SYS=$TMP/sys/devices/pci0000:00/usb1/1-3/1-3:1.0/host1/target1:0:0/1:0:0:0/block/sdb/sdb1
mkdir -p "${BOOT_PART_SYS%/*}" "$BOOT_PART_SYS" "${EXTERNAL_PART_SYS%/*}" "$EXTERNAL_PART_SYS"
: > "$BOOT_PART_SYS/partition"
: > "$EXTERNAL_PART_SYS/partition"
readlink() {
  [ "$1" = -f ] || return 1
  case $2 in
    /sys/class/block/sda2) printf '%s\n' "$BOOT_PART_SYS";;
    /sys/class/block/sdb1) printf '%s\n' "$EXTERNAL_PART_SYS";;
    *) return 1;;
  esac
}
mkdir() {
  [ "$1" = -p ] && [ "$2" = /dev/gbos-vold-exclude ]
}
log() { :; }
mount() {
  [ "$1" = --bind ] && [ "$2" = /dev/gbos-vold-exclude ] || return 1
  printf '%s\n' "$3" > "$TMP/masked-device"
  [ "${FAIL_MASK:-0}" = 0 ]
}
VOLD_USB_OK=0
if gbos_hide_boot_usb_from_vold /dev/sda2; then VOLD_USB_OK=1; fi
[ "$VOLD_USB_OK" = 1 ]
[ "$(cat "$TMP/masked-device")" = "${BOOT_PART_SYS%/*}" ]
[ "${BOOT_PART_SYS%/*}" != "${EXTERNAL_PART_SYS%/*}" ]
gbos_stage0_fstab_overlay "$TMP/fstab" "$VOLD_USB_OK" > "$TMP/actual"
grep -Fqx '/devices/*/usb* auto auto defaults voldmanaged=usb:auto' "$TMP/actual"
[ -d "$EXTERNAL_PART_SYS" ]
VOLD_USB_OK=0
if FAIL_MASK=1 gbos_hide_boot_usb_from_vold /dev/sda2; then VOLD_USB_OK=1; fi
if [ "$VOLD_USB_OK" = 1 ]; then
  echo "FAIL: accepted failure to hide the GBOS boot disk" >&2
  exit 1
fi
if gbos_hide_boot_usb_from_vold /dev/unknown; then
  echo "FAIL: accepted an unresolved GBOS block device" >&2
  exit 1
fi
gbos_stage0_fstab_overlay "$TMP/fstab" "$VOLD_USB_OK" > "$TMP/actual"
if grep -q 'voldmanaged=usb' "$TMP/actual"; then
  echo "FAIL: retained the generic vold rule after boot-disk masking failed" >&2
  exit 1
fi
# which disk is hidden: the GBOS stick; else the mounted volume when it is on USB (persistent GBOSSYS stick); else none (NVMe)
NVME_PART_SYS=$TMP/sys/devices/pci0000:00/0000:00:06.0/nvme/nvme0/nvme0n1/nvme0n1p2
command mkdir -p "$NVME_PART_SYS"
readlink() {
  [ "$1" = -f ] || return 1
  case $2 in
    /sys/class/block/sda2) printf '%s\n' "$BOOT_PART_SYS";;
    /sys/class/block/sdb1) printf '%s\n' "$EXTERNAL_PART_SYS";;
    /sys/class/block/nvme0n1p2) printf '%s\n' "$NVME_PART_SYS";;
    *) return 1;;
  esac
}
[ "$(gbos_vold_boot_disk /dev/sdb1 /dev/sda2)" = /dev/sdb1 ] || { echo "FAIL: GBOS stick not preferred" >&2; exit 1; }
[ "$(gbos_vold_boot_disk '' /dev/sda2)" = /dev/sda2 ] || { echo "FAIL: GBOSSYS volume on USB not hidden from vold" >&2; exit 1; }
[ -z "$(gbos_vold_boot_disk '' /dev/nvme0n1p2)" ] || { echo "FAIL: an NVMe volume chosen for the vold USB mask" >&2; exit 1; }
[ -z "$(gbos_vold_boot_disk '' /dev/unknown)" ] && [ -z "$(gbos_vold_boot_disk '' '')" ] || { echo "FAIL: unresolved/empty DEV" >&2; exit 1; }
rm -f "$TMP/masked-device"; VOLD_USB_OK=0
if gbos_hide_boot_usb_from_vold "$(gbos_vold_boot_disk '' /dev/sda2)"; then VOLD_USB_OK=1; fi
[ "$VOLD_USB_OK" = 1 ] && [ "$(cat "$TMP/masked-device")" = "${BOOT_PART_SYS%/*}" ] || { echo "FAIL: persistent stick not masked" >&2; exit 1; }
awk 'BEGIN { exit !(length("gbos-data-mounted-by-stage0") > 16) }'
grep -q 'VOLD_BOOT_DISK=$(gbos_vold_boot_disk "${STICK:-}" "${DEV:-}")' "$HOOK"
grep -q 'gbos_hide_boot_usb_from_vold "$VOLD_BOOT_DISK"' "$HOOK"
grep -q 'gscutil.rc' "$HOOK"
grep -q '^DEBUG_LOGS=0$' "$CFG"
grep -q '^KVM_TRACE=0$' "$CFG"
grep -q '^    start gbos_crashlog$' "$HOOK"
grep -q '^    start gbos_sensordiag$' "$HOOK"
grep -q '^    start gbos_cameradiag$' "$HOOK"

sed -n '/^gbos_enable_image_debug_logs() {/,/^}/p' "$BUILDER" > "$TMP/builder-function.sh"
. "$TMP/builder-function.sh"
cat > "$TMP/image.cfg" <<'EOF'
MODE=ask
DEBUG_LOGS=0
EOF
GBOS_DEBUG_LOGS=0
gbos_enable_image_debug_logs "$TMP/image.cfg"
grep -q '^DEBUG_LOGS=0$' "$TMP/image.cfg"
GBOS_DEBUG_LOGS=1
gbos_enable_image_debug_logs "$TMP/image.cfg"
grep -q '^DEBUG_LOGS=1$' "$TMP/image.cfg"

# drmhwc: the vendor log level is replaced by WARN on every GPU path unless DRMHWC_VERBOSE=1.
sed -n '/^DROP=/,/^{ grep -v -E "\$DROP"/p' "$HOOK" > "$TMP/drop.sh"
grep -q 'DRMHWC_VERBOSE:-0}" != 1 ] && DROP="$DROP|^log.tag.drmhwc=|^persist.log.tag.drmhwc="' "$TMP/drop.sh"
! grep -q 'GPU_SW" = 1 ] && DROP=.*log.tag.drmhwc' "$HOOK"
for v in 0 1; do
  ( DRMHWC_VERBOSE=$v; DROP=x; eval "$(grep '^\[ "\${DRMHWC_VERBOSE' "$TMP/drop.sh")" || true; echo "$DROP" ) > "$TMP/drop.$v"
done
grep -q 'log.tag.drmhwc' "$TMP/drop.0" && ! grep -q 'log.tag.drmhwc' "$TMP/drop.1"
[ "$(grep -c 'echo "log.tag.drmhwc=WARN"' "$HOOK")" = 1 ]
grep -q '^#DRMHWC_VERBOSE=1$' "$CFG"

# Stage0 screen reader: skipped only when no legacy HDA controller (PCI class 0x0403xx) exists.
sed -n '/^has_hda_controller() {/,/^}/p' "$ROOT/usb/stage0_init.sh" > "$TMP/hda.sh"
. "$TMP/hda.sh"
command mkdir -p "$TMP/sys/bus/pci/devices/a" "$TMP/sys/bus/pci/devices/b"
echo 0x040100 > "$TMP/sys/bus/pci/devices/a/class"
echo 0x030000 > "$TMP/sys/bus/pci/devices/b/class"
! GBOS_SYSFS_ROOT="$TMP/sys" has_hda_controller
for c in 0x040300 0x040380; do
  echo $c > "$TMP/sys/bus/pci/devices/b/class"
  GBOS_SYSFS_ROOT="$TMP/sys" has_hda_controller
done
grep -q '! has_hda_controller; then' "$ROOT/usb/stage0_init.sh"

# Quiet kernel console (P4): the generic command line is quiet, the debug one stays verbose.
GEN=$(cat "$ROOT/kernel/isa_emu_patch/generic_cmdline.txt")
case " $GEN " in *" loglevel=4 "*) ;; *) echo "generic cmdline lacks loglevel=4" >&2; exit 1;; esac
case " $GEN " in *" ignore_loglevel "*|*" loglevel=8 "*) echo "generic cmdline is not quiet" >&2; exit 1;; esac
grep -q ' loglevel=8 ignore_loglevel ' "$ROOT/kernel/isa_emu_patch/debug_cmdline.txt"
# The screen reader silences the console and stop.sh restores the command line's levels (quiet stays quiet, debug stays verbose).
command mkdir -p "$TMP/a11ysys/module/printk/parameters" "$TMP/a11yproc/sys/kernel"
for st in "N 4" "Y 8"; do
  set -- $st
  echo "$1" > "$TMP/a11ysys/module/printk/parameters/ignore_loglevel"
  printf '%s\t4\t1\t7\n' "$2" > "$TMP/a11yproc/sys/kernel/printk"
  ( GBOS_SYSFS_ROOT="$TMP/a11ysys" GBOS_PROC_ROOT="$TMP/a11yproc"; . "$ROOT/usb/a11y/printk.sh"
    a11y_console_quiet "$TMP/printk.saved"; a11y_console_quiet "$TMP/printk.saved"
    [ "$(cat "$_a11y_il")" = 0 ]
    [ "$(cat "$_a11y_pk")" = 1 ]
    a11y_console_restore "$TMP/printk.saved" )
  want=0; [ "$1" = Y ] && want=1
  [ "$(cat "$TMP/a11ysys/module/printk/parameters/ignore_loglevel")" = $want ]
  [ "$(cat "$TMP/a11yproc/sys/kernel/printk")" = "$2" ]
  [ ! -f "$TMP/printk.saved" ]
done
grep -q 'a11y_console_quiet \$A/printk.saved' "$ROOT/usb/a11y/start.sh"
grep -q 'a11y_console_restore /a11y/printk.saved' "$ROOT/usb/a11y/stop.sh"
! grep -q '^echo 1 > /sys/module/printk/parameters/ignore_loglevel' "$ROOT/usb/a11y/stop.sh"

# ISnapshot, IAqueduct and IVideoChatManager are system_server's own services (desktop-services.jar): their VINTF
# declarations must stay, or servicemanager refuses system_server's registration (boot-5, 2026-11-22). Nothing in the
# hook may bind over those manifests, and the removed HIDE_UNIMPLEMENTED_HALS switch must not come back.
# (A leading "!" would not trip set -e, so each check exits explicitly.)
if grep -v '^[[:space:]]*#' "$HOOK" | grep -q -e 'com\.google\.android\.snapshot' -e 'com\.android\.desktop\.video_chat' -e '/system/etc/vintf/manifest'; then
  echo "hook.sh touches the system VINTF manifests of system_server's snapshot/video-chat services" >&2; exit 1
fi
if grep -q 'gbos_hide_unimplemented_hals\|HIDE_UNIMPLEMENTED_HALS' "$HOOK" "$CFG"; then
  echo "HIDE_UNIMPLEMENTED_HALS is back" >&2; exit 1
fi

# Coldplug: sleep 1 s only after a pass that loaded new modules.
sed -n '/^gbos_coldplug() {/,/^}/p' "$ROOT/usb/hwdetect.sh" > "$TMP/coldplug.sh"
. "$TMP/coldplug.sh"
GBOS_MODALIAS="$TMP/modules.alias"; : > "$GBOS_MODALIAS"
GBOS_PROC_MODULES="$TMP/proc_modules"
gbos_load_opmodes() { :; }
gbos_preload_phy() { :; }   # #62's r8169 PHY preload: not under test here
gbos_preload_qcom_wifi() { :; }; gbos_preload_brcm_wifi() { :; }
gbos_load_tps68470_children() { :; }; gbos_modcache_load() { :; }   # tested below
mdev() { :; }
log() { :; }
sleep() { echo s >> "$TMP/sleeps"; }
gbos_settle_devices() { sleep; }
gbos_coldplug_pass() {
  cp_add=$(echo "$CP_PLAN" | cut -d' ' -f1); CP_PLAN=$(echo "$CP_PLAN" | cut -s -d' ' -f2-)
  i=0; while [ $i -lt "${cp_add:-0}" ]; do echo m >> "$GBOS_PROC_MODULES"; i=$((i+1)); done
  echo p >> "$TMP/passes"
}
cp_case() {
  : > "$GBOS_PROC_MODULES"; : > "$TMP/sleeps"; : > "$TMP/passes"; CP_PLAN=$1
  gbos_coldplug
  [ "$(wc -l < "$TMP/passes")" = "$2" ] && [ "$(wc -l < "$TMP/sleeps")" = "$3" ]
}
cp_case "5 3 0" 3 2      # settles: no sleep after the empty pass
cp_case "0" 1 0          # nothing to load (the hook's second run): no sleep at all
cp_case "1 1 1 1 1" 4 4  # still loading: capped at 4 passes, each followed by the settle
unset -f sleep gbos_coldplug_pass gbos_preload_phy gbos_preload_qcom_wifi gbos_preload_brcm_wifi mdev gbos_settle_devices gbos_load_tps68470_children gbos_modcache_load

# Qualcomm Wi-Fi preload (ath11k_pci/ath12k): qrtr + qrtr_mhi + michael_mic loaded before coldplug only when PCI 0x17cb class 0x0280* exists.
sed -n '/^gbos_preload_qcom_wifi() {/,/^}/p' "$ROOT/usb/hwdetect.sh" > "$TMP/qcom_wifi.sh"
sed -n '/^gbos_preload_usb_net() {/,/^}/p' "$ROOT/usb/hwdetect.sh" >> "$TMP/qcom_wifi.sh"
. "$TMP/qcom_wifi.sh"
Q="$TMP/qcomsys/bus/pci/devices/0000:71:00.0"
command mkdir -p "$Q"
echo 0x8086 > "$Q/vendor"; echo 0x028000 > "$Q/class"
: > "$TMP/qcom_mods"; : > "$TMP/qcom_proc"
modprobe() { [ "$1" = -q ] && shift; echo "$1" >> "$TMP/qcom_mods"; }
GBOS_SYSFS_ROOT="$TMP/qcomsys" GBOS_PROC_MODULES="$TMP/qcom_proc" gbos_preload_qcom_wifi
[ ! -s "$TMP/qcom_mods" ] || { echo "qcom_wifi: loaded modules on non-Qualcomm PCI device" >&2; exit 1; }
echo 0x17cb > "$Q/vendor"
GBOS_SYSFS_ROOT="$TMP/qcomsys" GBOS_PROC_MODULES="$TMP/qcom_proc" gbos_preload_qcom_wifi
[ "$(tr '\n' ' ' < "$TMP/qcom_mods")" = "qrtr qrtr_mhi michael_mic " ] || { echo "qcom_wifi: expected qrtr + qrtr_mhi + michael_mic, got $(cat "$TMP/qcom_mods")" >&2; exit 1; }
echo "qrtr 53248 0 - Live 0x0" > "$TMP/qcom_proc"; : > "$TMP/qcom_mods"
GBOS_SYSFS_ROOT="$TMP/qcomsys" GBOS_PROC_MODULES="$TMP/qcom_proc" gbos_preload_qcom_wifi
[ "$(tr '\n' ' ' < "$TMP/qcom_mods")" = "qrtr_mhi michael_mic " ] || { echo "qcom_wifi: reloaded already-present qrtr" >&2; exit 1; }
: > "$TMP/qcom_mods"; : > "$TMP/qcom_proc"
GBOS_PROC_MODULES="$TMP/qcom_proc" gbos_preload_usb_net
[ "$(tr '\n' ' ' < "$TMP/qcom_mods")" = "cdc_ether cdc_ncm rndis_host " ] || { echo "usb_net: expected cdc_ether + cdc_ncm + rndis_host, got $(cat "$TMP/qcom_mods")" >&2; exit 1; }
unset -f modprobe

sed -n '/^gbos_coldplug() {/,/^}/p' "$ROOT/usb/hwdetect.sh" | grep -q 'gbos_load_tps68470_children && gbos_modcache_load' \
  || { echo "coldplug: the cached driver list must load (after the PMIC children) before pass 1" >&2; exit 1; }
grep -q 'if gbos_coldplug; then gbos_preload_usb_net; gbos_wait_devices \${1:-15}; gbos_modcache_save; fi' "$ROOT/usb/hwdetect.sh" \
  || { echo "hwdetect: the driver list must be saved after the devices settled" >&2; exit 1; }

# Driver list cache: used only with a matching key, loads in one modprobe, saved in load order, rewritten only on change.
sed -n '/^gbos_modcache_key() {/,/^gbos_modcache_save() {/p' "$ROOT/usb/hwdetect.sh" > "$TMP/mc.sh"
sed -n '/^gbos_modcache_save() {/,/^}/p' "$ROOT/usb/hwdetect.sh" | tail -n +2 >> "$TMP/mc.sh"
MC="$TMP/mc"; command mkdir -p "$MC/dmi"; echo "Dell Inc." > "$MC/dmi/sys_vendor"; echo "Latitude 7320 Detachable" > "$MC/dmi/product_name"; echo 0A45 > "$MC/dmi/product_sku"
echo "intel_hid: kernel/x.ko" > "$MC/modules.dep"
printf 'snd_sof 1 0\nintel_hid 1 0\nwmi 1 0\n' > "$MC/proc_modules"   # newest first, as in /proc/modules
mc_run() { ( set +e; G=$MC; GBOS_MODCACHE="$MC/cache.txt"; GBOS_DMI_DIR="$MC/dmi"; GBOS_MODDEP="$MC/modules.dep"; GBOS_PROC_MODULES="$MC/proc_modules"
  modprobe() { echo "modprobe $*" >> "$MC/calls"; }; log() { echo "LOG $*" >> "$MC/calls"; }
  . "$TMP/mc.sh"; "$@" ); }
: > "$MC/calls"; mc_run gbos_modcache_load; [ ! -s "$MC/calls" ] || { echo "cache: no file must mean no action" >&2; exit 1; }
mc_run gbos_modcache_save
[ "$(tail -n +2 "$MC/cache.txt" | tr '\n' ' ')" = "wmi intel_hid snd_sof " ] || { echo "cache: must be saved in load order: $(cat "$MC/cache.txt")" >&2; exit 1; }
head -1 "$MC/cache.txt" | grep -q 'Latitude_7320_Detachable' || { echo "cache: key must name the machine" >&2; exit 1; }
: > "$MC/calls"; mc_run gbos_modcache_load
grep -qx 'modprobe -a -q -b wmi intel_hid snd_sof' "$MC/calls" || { echo "cache: one modprobe with the list expected: $(cat "$MC/calls")" >&2; exit 1; }
touch -d '2001-01-01' "$MC/cache.txt"; mc_run gbos_modcache_save; [ "$(date -r "$MC/cache.txt" +%Y)" = 2001 ] || { echo "cache: unchanged list must not be rewritten" >&2; exit 1; }
echo "Latitude 5300" > "$MC/dmi/product_name"; : > "$MC/calls"; mc_run gbos_modcache_load
if grep -q '^modprobe' "$MC/calls"; then echo "cache: another machine's list must not load" >&2; exit 1; fi
echo "Latitude 7320 Detachable" > "$MC/dmi/product_name"; echo "changed" >> "$MC/modules.dep"; : > "$MC/calls"; mc_run gbos_modcache_load
if grep -q '^modprobe' "$MC/calls"; then echo "cache: a list for another module tree must not load" >&2; exit 1; fi
: > "$MC/calls"; ( MODULE_CACHE=0; mc_run gbos_modcache_load ); if grep -q '^modprobe' "$MC/calls"; then echo "cache: MODULE_CACHE=0 must turn it off" >&2; exit 1; fi

# Settle after a pass: returns once the modalias count holds for two polls, at most GBOS_SETTLE_POLLS polls.
sed -n '/^gbos_settle_devices() {/,/^}/p' "$ROOT/usb/hwdetect.sh" > "$TMP/settle.sh"
. "$TMP/settle.sh"
D="$TMP/sysdev"; command mkdir -p "$D/a"; : > "$D/a/modalias"
sleep() { echo s >> "$TMP/polls"; [ -n "${GROW:-}" ] && { GROW=$((GROW-1)); [ $GROW -ge 0 ] && : > "$D/a/m$GROW"; command mkdir -p "$D/n$GROW" && : > "$D/n$GROW/modalias"; } ; return 0; }
: > "$TMP/polls"; GROW=; GBOS_SYSFS_DEVICES=$D gbos_settle_devices
[ "$(wc -l < "$TMP/polls")" = 2 ] || { echo "settle: quiet devices must take 2 polls, took $(wc -l < "$TMP/polls")" >&2; exit 1; }
: > "$TMP/polls"; GROW=9; GBOS_SYSFS_DEVICES=$D gbos_settle_devices
[ "$(wc -l < "$TMP/polls")" = 5 ] || { echo "settle: still-growing devices must hit the 5-poll cap, took $(wc -l < "$TMP/polls")" >&2; exit 1; }
unset -f sleep; unset GROW
if sed -n '/^gbos_coldplug() {/,/^}/p' "$ROOT/usb/hwdetect.sh" | grep -q 'then sleep 1; fi'; then echo "coldplug: the fixed 1 s settle is back" >&2; exit 1; fi

# Thermal report: zone types, temperatures and trip points from sysfs.
sed -n '/^gbos_report_thermal() {/,/^}/p' "$ROOT/usb/hwdetect.sh" > "$TMP/thermal.sh"
. "$TMP/thermal.sh"
T="$TMP/thermsys/class/thermal"
command mkdir -p "$T/thermal_zone0" "$T/thermal_zone1" "$T/cooling_device0"
echo TSKN > "$T/thermal_zone0/type"; echo 41000 > "$T/thermal_zone0/temp"; echo step_wise > "$T/thermal_zone0/policy"
echo passive > "$T/thermal_zone0/trip_point_0_type"; echo 50000 > "$T/thermal_zone0/trip_point_0_temp"
echo TCPU > "$T/thermal_zone1/type"; echo 55000 > "$T/thermal_zone1/temp"
echo Processor > "$T/cooling_device0/type"; echo 0 > "$T/cooling_device0/cur_state"; echo 3 > "$T/cooling_device0/max_state"
GBOS_SYSFS_ROOT="$TMP/thermsys" gbos_report_thermal > "$TMP/thermal.out"
grep -qx 'thermal_zone0 TSKN 41000 step_wise' "$TMP/thermal.out"
grep -qx '  trip_point_0: passive 50000' "$TMP/thermal.out"
grep -q '^thermal_zone1 TCPU 55000' "$TMP/thermal.out"
grep -qx 'cooling_device0 Processor 0/3' "$TMP/thermal.out"
grep -q '^    gbos_report_thermal$' "$ROOT/usb/hwdetect.sh"

# Lapis power limits: only the powercap/TCC writes go; permissions and other commands stay.
sed -n '/^gbos_filter_lapis_power_limits() {/,/^}/p' "$HOOK" > "$TMP/lapis.sh"
sed -n '/^gbos_latitude_thermal_config() {/,/^}/p' "$HOOK" >> "$TMP/lapis.sh"
. "$TMP/lapis.sh"
cat > "$TMP/init.lapis.rc" <<'RC'
on init
    write /sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw 25000000
    write /sys/class/powercap/intel-rapl-mmio:0/constraint_1_power_limit_uw 55000000
    write /sys/class/powercap/intel-rapl:0/constraint_0_time_window_us 28000000
    write /sys/devices/pci0000:00/0000:00:04.0/tcc_offset_degree_celsius 5
    write /proc/acpi/wakeup "CREC"

on property:vendor.thermal.link_ready=1
    chown root system /sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw
    chmod 0664 /sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw
RC
gbos_filter_lapis_power_limits "$TMP/init.lapis.rc" "$TMP/init.lapis.out"
! grep -q 'powercap.*power_limit_uw 25000000\|55000000\|time_window_us 28000000\|tcc_offset' "$TMP/init.lapis.out"
grep -q '^    write /proc/acpi/wakeup "CREC"$' "$TMP/init.lapis.out"
[ "$(grep -c 'powercap' "$TMP/init.lapis.out")" = 2 ]
grep -q '^on init$' "$TMP/init.lapis.out" && grep -q '^on property:vendor.thermal.link_ready=1$' "$TMP/init.lapis.out"
grep -q 'KEEP_LAPIS_POWER_LIMITS:-0}" != 1' "$HOOK"

# Latitude thermal config: DMI-scoped, bind-mounted over the existing HAL config paths.
command mkdir -p "$TMP/troot/vendor/etc/thermal/lapis"
: > "$TMP/troot/vendor/etc/thermal/lapis/thermal_info_config.json"
: > "$TMP/troot/vendor/etc/thermal_info_config.json"
: > "$TMP/mounts"
mount() { echo "$*" >> "$TMP/mounts"; }
log() { :; }
CFGJ="$ROOT/usb/thermal/latitude7320_thermal_info_config.json"
! gbos_latitude_thermal_config "$TMP/troot" "$CFGJ" "Latitude 5300"
[ ! -s "$TMP/mounts" ]
gbos_latitude_thermal_config "$TMP/troot" "$CFGJ" "Latitude 7320 Detachable"
[ "$(wc -l < "$TMP/mounts")" = 2 ]
! gbos_latitude_thermal_config "$TMP/troot" "$TMP/missing.json" "Latitude 7320 Detachable"
unset -f mount
python3 -I -c 'import json,sys
d = json.load(open(sys.argv[1]))
names = {s["Name"] for s in d["Sensors"]}
assert {"TSKN","TCPU","TMEM","CHRG","AMBF","NGFF"} <= names
for s in d["Sensors"]:
    assert "BindedCdevInfo" not in s and "PIDInfo" not in s, s["Name"]
    t = s.get("HotThreshold")
    if t: assert len(t) == 7 and t[6] == "NaN", s["Name"]
assert "CoolingDevices" not in d' "$CFGJ"
grep -q 'for d in patched audio installer kmod ksu a11y surface thermal[ a-z0-9]*; do' "$ROOT/tools/deploy_stick.sh"
grep -q 'surface ksu thermal[ a-z0-9]*; do' "$ROOT/tools/make_gbos86_image.sh"

# RAPL report: firmware power limits recorded before Android.
P="$TMP/thermsys/class/powercap/intel-rapl:0"
command mkdir -p "$P"
echo package-0 > "$P/name"; echo long_term > "$P/constraint_0_name"; echo 15000000 > "$P/constraint_0_power_limit_uw"; echo 28000000 > "$P/constraint_0_time_window_us"
GBOS_SYSFS_ROOT="$TMP/thermsys" gbos_report_thermal > "$TMP/thermal2.out"
grep -qx 'intel-rapl:0 package-0 constraint_0: long_term 15000000 28000000' "$TMP/thermal2.out"

# stage0: USB settle check (stop waiting for a GBOS stick once USB is quiet) and busybox copied only when it changed.
sed -n '/^usb_settled() {/,/^}/p' "$ROOT/usb/stage0_init.sh" > "$TMP/usbs.sh"
grep -q 'drivers/uas' "$TMP/usbs.sh" || { echo "usb_settled must also check uas" >&2; exit 1; }
. "$TMP/usbs.sh"
U="$TMP/usbsys/bus/usb"; command mkdir -p "$U/devices/1-0:1.0" "$U/devices/usb1" "$U/drivers/usb-storage"
[ "$(GBOS_SYSFS_ROOT="$TMP/usbsys" usb_settled)" = 2 ] || { echo "usb_settled: device count" >&2; exit 1; }
command mkdir -p "$U/drivers/usb-storage/1-1:1.0/host0"
if GBOS_SYSFS_ROOT="$TMP/usbsys" usb_settled >/dev/null; then echo "usb_settled: a stick without its disk must not be settled" >&2; exit 1; fi
command mkdir -p "$U/drivers/usb-storage/1-1:1.0/host0/target0:0:0/0:0:0:0/block/sdb"
GBOS_SYSFS_ROOT="$TMP/usbsys" usb_settled >/dev/null || { echo "usb_settled: a stick with its disk is settled" >&2; exit 1; }
command mkdir -p "$U/drivers/uas/2-1:1.0/host1"
if GBOS_SYSFS_ROOT="$TMP/usbsys" usb_settled >/dev/null; then echo "usb_settled: a uas stick without its disk must not be settled" >&2; exit 1; fi
grep -q 'STICK_SETTLE_Q' "$ROOT/usb/stage0_init.sh" && grep -q 'n -ge 24' "$ROOT/usb/stage0_init.sh" && grep -q 'sleep 0.25' "$ROOT/usb/stage0_init.sh" || { echo "stage0: settle wait, quarter-second poll or 6 s cap missing" >&2; exit 1; }
# The wait loop itself, with stubs: quiet USB ends it after the settle (7 polls = 1750 ms), a busy USB at the 6 s cap,
# a stick that shows up wins, and before GBOSSYS appears it waits in whole seconds.
sed -n '/^STICK=; SYS=; n=0; usbn=; still=0; waited=0$/,/^done$/p' "$ROOT/usb/stage0_init.sh" > "$TMP/wait.sh"
[ -s "$TMP/wait.sh" ] || { echo "stage0: stick wait loop not found" >&2; exit 1; }
wait_run() {  # $1 = polls before GBOSSYS appears, $2 = poll at which a stick appears (0 = never), $3 = busy USB (1/0)
  ( set +e; calls=0; slept=
    mdev() { calls=$((calls+1)); }
    findfs() { case $1 in LABEL=GBOS) [ "$W_STICK" != 0 ] && [ $calls -ge $W_STICK ] && echo /dev/sdb1;; LABEL=GBOSSYS) [ $calls -gt $W_SYS ] && echo /dev/nvme0n1p5;; esac; }
    usb_settled() { [ "$W_BUSY" = 1 ] && echo $calls || echo 30; }
    sleep() { slept="$slept $1"; }
    log() { echo "LOG $*"; }
    W_SYS=$1; W_STICK=$2; W_BUSY=$3
    . "$TMP/wait.sh"
    echo "STICK=$STICK SYS=$SYS n=$n slept=$slept" )
}
o=$(wait_run 0 0 0); echo "$o" | grep -q 'after 1750 ms with GBOSSYS' || { echo "wait: quiet USB should settle at 1750 ms: $o" >&2; exit 1; }
o=$(wait_run 0 0 1); echo "$o" | grep -q 'n=24 ' || { echo "wait: busy USB must stop at the 6 s cap: $o" >&2; exit 1; }
o=$(wait_run 0 3 1); echo "$o" | grep -q 'STICK=/dev/sdb1' || { echo "wait: a stick that appears must win: $o" >&2; exit 1; }
o=$(wait_run 2 0 0); echo "$o" | grep -q 'slept= 1 1 0.25' || { echo "wait: whole seconds before GBOSSYS, then quarters: $o" >&2; exit 1; }
grep -q 'cmp -s /bin/busybox /gbos/busybox' "$ROOT/usb/stage0_init.sh" || { echo "stage0: busybox must be copied only when it changed" >&2; exit 1; }
if grep -qx 'cp /bin/busybox /gbos/busybox 2>/dev/null' "$ROOT/usb/stage0_init.sh"; then echo "stage0: unconditional busybox copy is back" >&2; exit 1; fi

# Power HAL: i915's interrupt linked under the xe name, only when there is no xe interrupt; the .rc lines carry no '$'.
sed -n '/^  GBOS_GPU_IRQ_LINK=$/,/^  GBOS_SENSOR_TRIAL_START=$/p' "$HOOK" > "$TMP/irq.sh"
log() { :; }
I="$TMP/irq"; command mkdir -p "$I/7" "$I/151/i915" "$I/200"
GBOS_PROC_IRQ=$I; . "$TMP/irq.sh"
printf '%s\n' "$GBOS_GPU_IRQ_LINK" | grep -qx '    symlink /proc/irq/151 /dev/power/irq-by-name/xe' || { echo "irq link: wrong rc: $GBOS_GPU_IRQ_LINK" >&2; exit 1; }
printf '%s\n' "$GBOS_GPU_IRQ_LINK" | grep -qx 'on property:init.svc.vendor.set_power_symlinks=stopped' || { echo "irq link: trigger missing" >&2; exit 1; }
case "$GBOS_GPU_IRQ_LINK" in *'$'*) echo "irq link: rc line has a \$" >&2; exit 1;; esac
command mkdir -p "$I/160/xe"; . "$TMP/irq.sh"
[ -z "$GBOS_GPU_IRQ_LINK" ] || { echo "irq link: must do nothing when xe has its interrupt" >&2; exit 1; }
rm -rf "$I/160" "$I/151"; . "$TMP/irq.sh"
[ -z "$GBOS_GPU_IRQ_LINK" ] || { echo "irq link: must do nothing without i915" >&2; exit 1; }
command mkdir -p "$I/151/i915"; GPU_IRQ_LINK=0; . "$TMP/irq.sh"; unset GPU_IRQ_LINK GBOS_PROC_IRQ
[ -z "$GBOS_GPU_IRQ_LINK" ] || { echo "irq link: GPU_IRQ_LINK=0 must turn it off" >&2; exit 1; }
grep -qx '\$GBOS_GPU_IRQ_LINK' "$HOOK" || { echo "irq link: not in the rc" >&2; exit 1; }
grep -qx 'log.tag.touchpad-inhibitor=ERROR' "$HOOK" 2>/dev/null || grep -q 'echo "log.tag.touchpad-inhibitor=ERROR"' "$HOOK" || { echo "touchpad-inhibitor log level missing" >&2; exit 1; }

for _d in /dev/input /dev/dri /dev/snd; do
  sed -n '/^on early-init$/,/^on /p' "$HOOK" | grep -qx "    restorecon_recursive $_d" || { echo "early-init must relabel $_d" >&2; exit 1; }
done

# Qualcomm ath11k_pci Wi-Fi tuning: disables ASPM L1 substates, forced roaming, bgscan, and keeps 802.11 PS off only when ath11k_pci is loaded.
sed -n '/^gbos_ath11k_wifi_tuning() {/,/^}/p' "$HOOK" > "$TMP/ath11k_wifi.sh"
. "$TMP/ath11k_wifi.sh"
AW_ROOT="$TMP/awroot"; AW_TMP="$TMP/awtmp"; AW_PCI="$TMP/awpci"
command mkdir -p "$AW_ROOT/vendor/etc/wifi" "$AW_TMP" "$AW_PCI/drivers/ath11k_pci/0000:71:00.0/link" "$AW_PCI/drivers/ath11k_pci/0000:71:00.0/power"
printf 'ctrl_interface=wlan0\nandroid_force_roaming_enabled=1\nbgscan_enabled=1\n' > "$AW_ROOT/vendor/etc/wifi/wpa_supplicant.conf"
printf 'disable_scan_offload=1\np2p_disabled=1\nbgscan="simple:64:-70:360"\n' > "$AW_ROOT/vendor/etc/wifi/wpa_supplicant_overlay.conf"
echo auto > "$AW_PCI/drivers/ath11k_pci/0000:71:00.0/power/control"
for _l in l1_aspm l1_1_aspm l1_2_aspm l1_1_pcipm l1_2_pcipm; do echo 1 > "$AW_PCI/drivers/ath11k_pci/0000:71:00.0/link/$_l"; done
: > "$TMP/aw_mounts"; : > "$TMP/aw_proc"
mount() { echo "$*" >> "$TMP/aw_mounts"; }
log() { :; }
NEWROOT="$AW_ROOT" GBOS_PROC_MODULES="$TMP/aw_proc" GBOS_TMP="$AW_TMP" GBOS_SYS_PCI="$AW_PCI" gbos_ath11k_wifi_tuning
[ ! -s "$TMP/aw_mounts" ] && [ -z "$GBOS_ATH11K_PS_RC" ] || { echo "ath11k_wifi: applied without ath11k_pci" >&2; exit 1; }
[ "$(cat "$AW_PCI/drivers/ath11k_pci/0000:71:00.0/link/l1_aspm")" = 1 ] || { echo "ath11k_wifi: touched ASPM without ath11k_pci" >&2; exit 1; }
echo "ath11k_pci 36864 0 - Live 0x0" > "$TMP/aw_proc"
NEWROOT="$AW_ROOT" GBOS_PROC_MODULES="$TMP/aw_proc" GBOS_TMP="$AW_TMP" GBOS_SYS_PCI="$AW_PCI" gbos_ath11k_wifi_tuning
[ "$(wc -l < "$TMP/aw_mounts")" = 2 ] || { echo "ath11k_wifi: expected 2 bind mounts, got $(wc -l < "$TMP/aw_mounts")" >&2; exit 1; }
[ "$(cat "$AW_PCI/drivers/ath11k_pci/0000:71:00.0/power/control")" = on ]
for _l in l1_aspm l1_1_aspm l1_2_aspm l1_1_pcipm l1_2_pcipm; do [ "$(cat "$AW_PCI/drivers/ath11k_pci/0000:71:00.0/link/$_l")" = 0 ]; done
grep -qx 'android_force_roaming_enabled=0' "$AW_TMP/wpa_supplicant.conf"
grep -qx 'bgscan_enabled=0' "$AW_TMP/wpa_supplicant.conf"
! grep -q '^bgscan=' "$AW_TMP/wpa_supplicant_overlay.conf"
printf '%s\n' "$GBOS_ATH11K_PS_RC" | grep -q 'service gbos_ath11k_ps /system/bin/sh -c "/vendor/bin/iw dev wlan0 set power_save off'
printf '%s\n' "$GBOS_ATH11K_PS_RC" | grep -qx 'on property:init.svc.wpa_supplicant_mainline=running'
printf '%s\n' "$GBOS_ATH11K_PS_RC" | grep -qx '    exec_background - root root -- /system/bin/settings put global wifi_scan_always_enabled 0'
! printf '%s\n' "$GBOS_ATH11K_PS_RC" | grep -qx '    oneshot'
WIFI_COUNTRY=US NEWROOT="$AW_ROOT" GBOS_PROC_MODULES="$TMP/aw_proc" GBOS_TMP="$AW_TMP" GBOS_SYS_PCI="$AW_PCI" gbos_ath11k_wifi_tuning
printf '%s\n' "$GBOS_ATH11K_PS_RC" | grep -q 'service gbos_ath11k_ps /system/bin/sh -c "/vendor/bin/iw reg set US; /vendor/bin/iw dev wlan0 set power_save off'
unset -f mount

echo "BOOT_TUNING_TEST_PASS"
