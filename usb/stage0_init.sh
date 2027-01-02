#!/bin/busybox sh
# gbOS86 stage0: find the gbOS86 volume (USB stick or NVMe/eMMC install), show the boot menu, log
# everything to it, mount the lapis erofs images, create dm devices, switch to Android init.
export PATH=/bin:/sbin
/bin/busybox --install -s /bin
mount -t proc proc /proc; mount -t sysfs sysfs /sys; mount -t tmpfs -o mode=0755 tmpfs /dev
# Device nodes BEFORE any redirect: on the empty /dev tmpfs a "2>/dev/null" creates /dev/null as a regular file, the mknod then fails,
# and Android inherits the file (zygote_next rejects fds 0-2 in every SpawnSubspecies child: HANDOFF.md 2026-11-16). hook.sh repairs it too.
mknod -m 600 /dev/console c 5 1; mknod -m 600 /dev/kmsg c 1 11; mknod -m 666 /dev/null c 1 3
mknod -m 620 /dev/tty0 c 4 0; mknod -m 620 /dev/tty1 c 4 1
echo "1 1 1 1" > /proc/sys/kernel/printk 2>/dev/null || true
exec </dev/console >/dev/console 2>&1
log() { echo "<7>gbos-stage0: $*" > /dev/kmsg; }
shell() {
  log "DROPPING TO SHELL ($1). type 'exit' to continue boot."
  setsid cttyhack sh </dev/tty1 >/dev/tty1 2>&1
}
fail() { log "FATAL: $*"; shell "failure"; }
# The stage0 screen reader needs a sound card the kernel brings up by itself: a legacy HDA controller (PCI class 0x0403).
# SOF/SoundWire-only laptops (class 0x0401, e.g. Latitude 7320) never get one this early; there the copy to RAM (~2 s) and
# the card wait (~3 s) only delayed every boot before ending in "no sound card".
has_hda_controller() {
  for _p in ${GBOS_SYSFS_ROOT:-/sys}/bus/pci/devices/*/class; do
    case "$(cat "$_p" 2>/dev/null)" in 0x0403*) return 0;; esac
  done
  return 1
}

log "=== gbOS86 boot, kernel $(uname -r) ==="
mdev -s
mknod -m 660 /dev/loop-control c 10 237 2>/dev/null
for i in $(seq 0 15); do mknod -m 660 /dev/loop$i b 7 $i 2>/dev/null; done
mkdir -p -m 0755 /dev/socket /dev/block /dev/pts /dev/dm-user /dev/mapper
mknod -m 600 /dev/mapper/control c 10 236; mknod -m 600 /dev/device-mapper c 10 236

# eMMC is the internal disk of many small laptops: its controller driver is a module (the NVMe driver is built in), so load it before
# looking for the volume. Silent if there is no such controller; coldplug (hwdetect) would otherwise only load it after boot.
modprobe -q sdhci-pci 2>/dev/null && log "sdhci-pci loaded (eMMC/SD controller)"
# Realtek PCI card readers (Latitude 5300: rtsx_pci_sdmmc) are not sdhci: without this the SD card holding the image is invisible
# here ("mmcblk missing"; Android reads the card fine once coldplug loads the same driver). Pulls in rtsx_pci as a dependency.
modprobe -q rtsx_pci_sdmmc 2>/dev/null && log "rtsx_pci_sdmmc loaded (Realtek SD card reader)"
# Apple T2 Macs (PCI 106b:1801): internal keyboard & trackpad sit behind t2bce_vhci. BusyBox modprobe ignores MODULE_SOFTDEP,
# so load t2bce_core, wait briefly for 106b:1801 to bind, then load t2bce_vhci before the boot menu.
for _p in /sys/bus/pci/devices/*; do
  if [ "$(cat "$_p/vendor" 2>/dev/null):$(cat "$_p/device" 2>/dev/null)" = "0x106b:0x1801" ]; then
    modprobe -q t2bce_core 2>/dev/null && log "t2bce_core loaded (Apple T2 BCE)"
    _t=0; while [ $_t -lt 20 ] && [ ! -e "$_p/driver" ]; do sleep 0.1; _t=$((_t+1)); done
    modprobe -q t2bce_vhci 2>/dev/null && log "t2bce_vhci loaded (Apple T2 keyboard/trackpad)"
    mdev -s
    break
  fi
done

# Find the gbos volume: the USB stick (label GBOS) or an NVMe/eMMC install (label GBOSSYS, made by
# gbos/install.sh). The stick wins when present, unless the NVMe install exists and the stick's
# gbos.cfg doesn't ask for it (MODE=install or BOOT_FROM=stick). NVMe shows up long before USB,
# so give the stick a few seconds after GBOSSYS appears.
# Once GBOSSYS is there, stop as soon as USB has settled instead of a fixed 6 s: no new USB device for STICK_SETTLE_Q quarter seconds and
# every usb-storage interface has its disk. A fixed 6 s cost every NVMe boot (and every persistent-stick boot, whose own
# volume is GBOSSYS) ~5.7 s waiting for a stick that never comes. Still at most 6 s.
usb_settled() {
  # prints the number of USB devices; returns 1 while a usb-storage/uas interface has no SCSI disk yet
  _r=${GBOS_SYSFS_ROOT:-/sys}
  ls "$_r/bus/usb/devices" 2>/dev/null | wc -l
  for _i in "$_r"/bus/usb/drivers/usb-storage/*:* "$_r"/bus/usb/drivers/uas/*:*; do
    [ -e "$_i" ] || continue
    ls -d "$_i"/host*/target*/*/block/* >/dev/null 2>&1 || return 1
  done
  return 0
}
log "waiting for LABEL=GBOS (USB) or LABEL=GBOSSYS (NVMe) ..."
# Polled every 0.25 s once GBOSSYS is there (n and still count quarter seconds). With whole seconds and a 2 s settle the
# check could fire at 3 s at the earliest, and a dock adding devices for ~1.5 s pushed it to 5 s (Latitude 7320 NVMe boot 16,
# 36 USB devices). Settle: no new USB device for STICK_SETTLE_Q quarter seconds (default 6 = 1.5 s); still at most 6 s.
STICK=; SYS=; n=0; usbn=; still=0; waited=0
while [ $waited -lt 240 ]; do
  mdev -s
  STICK=$(findfs LABEL=GBOS 2>/dev/null)
  SYS=$(findfs LABEL=GBOSSYS 2>/dev/null)
  [ -n "$STICK" ] && break
  if [ -n "$SYS" ]; then
    n=$((n+1)); [ $n -ge 24 ] && break
    _u=$(usb_settled) && _ok=1 || _ok=0
    if [ "$_u" = "$usbn" ]; then still=$((still+1)); else still=0; usbn=$_u; fi
    [ $_ok = 1 ] && [ $still -ge ${STICK_SETTLE_Q:-6} ] && { log "USB settled ($usbn devices, no GBOS stick) after $((n*250)) ms with GBOSSYS"; break; }
    sleep 0.25; waited=$((waited+1))
  else
    sleep 1; waited=$((waited+4))   # before GBOSSYS shows up: whole seconds, 60 s in all as before
  fi
done
[ -n "$STICK$SYS" ] || fail "no GBOS (USB) or GBOSSYS (NVMe) volume after 60s (block devices: $(ls /sys/class/block | tr '\n' ' '))"
mkdir -p /gbos
DEV=$STICK; FROM=stick; SELMODE=
# gbOS86 boot menu, shown when booting from the stick. The stick's gbos.cfg can skip it:
#   MODE=install -> installer/updater, MODE=live (or BOOT_FROM=stick) -> live from the stick,
#   MODE=boot -> the NVMe install if there is one, else live. Unset/MODE=ask -> menu.
boot_menu() {
  def=1; [ -n "$SYS" ] && def=3
  mt=${MENU_T:-15}
  chvt 1 2>/dev/null; clear > /dev/tty1 2>/dev/null
  sleep 1
  # Discard any residual keystrokes (e.g. Enter pressed in GRUB)
  while read -t 1 -r _junk < /dev/tty1 2>/dev/null; do :; done
  {
    echo; echo "   gbOS86"; echo "   ------"; echo
    echo "   1) Run gbOS86 live from this USB (nothing is saved)"
    echo "   2) Install or update gbOS86 on this laptop's internal SSD"
    [ -n "$SYS" ] && echo "   3) Boot the installed gbOS86"
    echo; printf "   Choose 1-%s [default %s in %s s]: " "$([ -n "$SYS" ] && echo 3 || echo 2)" $def $mt
  } > /dev/tty1
  # The touch menu (boot-menu/), when the initramfs has it, drawn over the text menu: the screen reader has been given that
  # text, and the number keys mean the same. Without a screen to draw on it prints nothing and the text menu is used.
  c=
  [ -x /bin/gbos-menu ] && c=$(/bin/gbos-menu $def $mt $([ -n "$SYS" ] && echo 1 || echo 0) 2>/dev/null)
  case "$c" in
    1|2|3) log "boot menu (touch): choice $c" ;;
    *) read -t $mt -r c < /dev/tty1 ;;
  esac
  echo > /dev/tty1
  case "$c" in 1|2) ;; 3) [ -n "$SYS" ] || c=$def;; *) c=$def;; esac
  log "boot menu: choice $c (default $def)"
  CHOICE=$c
}
if [ -n "$STICK" ]; then
  CFGMODE=; MENU_T=
  mount -t vfat -o ro $STICK /gbos 2>/dev/null && {
    CFGMODE=$(sed -n 's/^MODE=//p' /gbos/gbos/gbos.cfg 2>/dev/null | tail -1)
    grep -q '^BOOT_FROM=stick' /gbos/gbos/gbos.cfg 2>/dev/null && CFGMODE=live
    # Screen reader (Speakup + espeakup, gbos/a11y/ on the stick, see usb/a11y/start.sh): copy it to RAM so the stick can be unmounted,
    # and give the menu longer (60 s) when it speaks. gbos.cfg: A11Y=0 off, A11Y_MENU_TIMEOUT=seconds.
    if [ -f /gbos/gbos/a11y/start.sh ] && ! grep -q '^A11Y=0' /gbos/gbos/gbos.cfg 2>/dev/null && ! has_hda_controller; then
      log "a11y: no HDA sound controller (SOF/SoundWire audio only), no early speech; skipping the screen reader"
    elif [ -f /gbos/gbos/a11y/start.sh ] && ! grep -q '^A11Y=0' /gbos/gbos/gbos.cfg 2>/dev/null; then
      mkdir -p /a11y && cp -a /gbos/gbos/a11y/. /a11y/ 2>/dev/null
      MENU_T=$(sed -n 's/^A11Y_MENU_TIMEOUT=\([0-9][0-9]*\)$/\1/p' /gbos/gbos/gbos.cfg 2>/dev/null | tail -1); MENU_T=${MENU_T:-60}
    fi
    umount /gbos
  }
  [ -f /a11y/start.sh ] && { log "a11y: starting the screen reader"; . /a11y/start.sh; [ -f /a11y/active ] || MENU_T=; }
  case "$CFGMODE" in
    install) CHOICE=2;;
    live) CHOICE=1;;
    boot) if [ -n "$SYS" ]; then CHOICE=3; else CHOICE=1; fi;;
    *) boot_menu;;
  esac
  case "$CHOICE" in
    1) SELMODE=boot;;
    2) SELMODE=install;;
    3) DEV=$SYS; FROM=nvme;;
  esac
elif [ -n "$SYS" ]; then
  DEV=$SYS; FROM=nvme
fi
log "found gbos volume on $FROM at $DEV (stick=${STICK:-none} nvme=${SYS:-none})"
mount -t vfat -o rw,flush,umask=000 $DEV /gbos || fail "mount $DEV failed"
G=/gbos/gbos
# Only when it differs: the volume is mounted with flush, and rewriting this 2 MB file on every boot cost ~5 s on a USB stick
# (boot-5 2026-11-22: 9.6 s mount -> 14.7 s first log line).
cmp -s /bin/busybox /gbos/busybox 2>/dev/null || { cp /bin/busybox /gbos/busybox 2>/dev/null && log "busybox copied to the volume (it changed)"; }

# Boot-numbered log directory on the stick
N=1; while [ -e $G/logs/boot-$N ]; do N=$((N+1)); done
L=$G/logs/boot-$N; mkdir -p $L
log "logging to USB: gbos/logs/boot-$N/kmsg.log"
# Logger keeps running after switch_root: open kmsg fd now, use busybox from the stick.
# Loops end (instead of spinning) if the stick becomes unreachable, e.g. SELinux denial.
( exec 3</dev/kmsg; while /gbos/busybox cat <&3 >> $L/kmsg.log || /gbos/busybox sleep 1; do :; done ) &
( while /gbos/busybox sleep 5; do /gbos/busybox sync; done ) &

# Config file on the stick (edit from any computer)
SHELL_AT=none; LOAD_I915=auto; LOAD_WIFI=0; EXTRA_SLEEP=0; MODE=boot
[ -f $G/gbos.cfg ] && . $G/gbos.cfg && log "loaded gbos.cfg: MODE=$MODE SHELL_AT=$SHELL_AT LOAD_I915=$LOAD_I915 LOAD_WIFI=$LOAD_WIFI"
# The boot menu's choice wins over gbos.cfg's MODE (ask/live are menu-level settings).
[ -n "$SELMODE" ] && MODE=$SELMODE
# Reset temporary one-shot MODE=live back to MODE=ask on USB stick so future boots prompt the user
[ "$FROM" = stick ] && [ -f $G/gbos.cfg ] && grep -q '^MODE=live' $G/gbos.cfg 2>/dev/null && sed -i 's/^MODE=live/MODE=ask/' $G/gbos.cfg 2>/dev/null || true
case "$MODE" in install) ;; *) MODE=boot;; esac
[ $FROM = nvme ] && MODE=boot
# System updates (docs/system-update.md): early_patch.sh, sourced by gbos.cfg above, normally did this already (GBOS_SYSUPDATE_RAN).
# Fallback for a gbos.cfg without that line: the same function from early_patch.sh, before hwdetect and super.img.
if [ $FROM = nvme ] && [ -z "$GBOS_SYSUPDATE_RAN" ] && [ -f $G/early_patch.sh ] && sh -n $G/early_patch.sh 2>/dev/null; then
  . $G/early_patch.sh
fi

# Hardware inventory
{
  echo "== cmdline"; cat /proc/cmdline
  echo "== cpu"; grep -m1 'model name' /proc/cpuinfo; grep -m1 '^flags' /proc/cpuinfo
  echo "== mem"; head -3 /proc/meminfo
  echo "== pci (slot class vendor:device driver)"
  for d in /sys/bus/pci/devices/*; do
    drv=$(readlink $d/driver 2>/dev/null); echo "${d##*/} $(cat $d/class) $(cat $d/vendor):$(cat $d/device) ${drv##*/}"
  done
  echo "== block"; ls -l /sys/class/block/
  echo "== fb/drm"; ls /sys/class/graphics /sys/class/drm 2>&1
} > $L/hw.txt 2>&1
mount -t pstore pstore /sys/fs/pstore 2>/dev/null && cp -r /sys/fs/pstore $L/pstore-prev 2>/dev/null
log "hardware inventory written (hw.txt)"

[ "$SHELL_AT" = early ] && shell "SHELL_AT=early"

# Universal dynamic hardware bring-up via modalias coldplugging
if [ "$HWDETECT" != 0 ] && [ -f $G/hwdetect.sh ] && [ -d $G/modules/lib/modules ]; then
  . $G/hwdetect.sh
  gbos_hwdetect 5
elif [ "$LOAD_I915" = 1 ]; then
  # Fallback for minimal sticks without modules tree
  log "modprobe i915"
  modprobe i915 && log "i915 loaded" || log "i915 load FAILED rc=$?"
  sleep 2; mdev -s
fi

# Install to NVMe instead of booting (gbos.cfg MODE=install on the stick). install.sh never returns.
if [ "$MODE" = install ]; then
  [ -f $G/install.sh ] || fail "MODE=install but gbos/install.sh is missing"
  log "MODE=install: running gbos/install.sh"; . $G/install.sh
  fail "install.sh returned"
fi

# Android partitions. Preferred: gbos/super.img (liblp dynamic partitions, layout in
# super.layout: "name start_sector num_sectors"). Fallback: separate gbos/<name>.img files.
mkdir -p /new /dev/block/by-name
dmctl() { LD_LIBRARY_PATH=/system/lib64/bootstrap:/system/lib64 chroot /new /system/bin/bootstrap/linker64 /system/bin/dmctl "$@"; }
target() { case $1 in system_a) echo /new;; *) echo /new/${1%_a};; esac; }
if [ -f $G/super.img ] && [ -f $G/super.layout ]; then
  log "using super.img (dynamic partitions)"
  losetup -r /dev/loop7 $G/super.img || fail "losetup super.img failed"
  mknod -m 600 /dev/block/loop7 b 7 7 2>/dev/null; ln -sf /dev/block/loop7 /dev/block/by-name/super
  i=0
  while read n start len; do  # system_a is first, so / is mounted before the others
    t=$(target $n); mkdir -p $t 2>/dev/null
    losetup -r -o $((start * 512)) /dev/loop$i $G/super.img && mount -t erofs -o ro /dev/loop$i $t \
      && log "mounted $n (super @ sector $start) -> $t" || { log "mount $n FAILED"; [ $n = system_a ] && fail "system mount failed"; }
    i=$((i+1))
  done < $G/super.layout
  mount --bind /dev /new/dev; mount --bind /proc /new/proc; mount --bind /sys /new/sys
  while read n start len; do
    dmctl create $n -ro linear 0 $len /dev/block/loop7 $start >/dev/null 2>&1
    log "dmctl $n = super[$start +$len] rc=$?"
  done < $G/super.layout
else
  log "no super.img, using separate partition images"
  i=0
  for n in system_a vendor_a product_a system_ext_a system_dlkm_a vendor_dlkm_a; do
    t=$(target $n); mkdir -p $t 2>/dev/null
    losetup -r /dev/loop$i $G/$n.img && mount -t erofs -o ro /dev/loop$i $t \
      && log "mounted $n -> $t" || { log "mount $n FAILED"; [ $n = system_a ] && fail "system mount failed"; }
    i=$((i+1))
  done
  mount --bind /dev /new/dev; mount --bind /proc /new/proc; mount --bind /sys /new/sys
  i=8
  for n in system_a vendor_a product_a system_ext_a; do
    losetup -r /dev/loop$i $G/$n.img; sz=$(cat /sys/block/loop$i/size)
    dmctl create $n -ro linear 0 $sz /dev/loop$i 0 >/dev/null 2>&1
    log "dmctl $n on loop$i ($sz sectors) rc=$?"
    i=$((i+1))
  done
fi
umount /new/sys; umount /new/proc; umount /new/dev
mdev -s

[ -f $G/hook.sh ] && { log "running gbos/hook.sh"; . $G/hook.sh; }

[ "$SHELL_AT" = pre_android ] && shell "SHELL_AT=pre_android (Android root at /new)"

# /data and /metadata: the NVMe install's ext4 partitions (persistent), else tmpfs (fresh each boot).
# ext4 is made without the encrypt feature, so vold behaves as it did on tmpfs (no fscrypt).
DATA=; META=
# Find a data partition by ext4 label, else by GPT partition name (PARTNAME in sysfs) on the same disk as the system partition. A hand-made
# or re-made partition (dual-boot users resize things in Windows/GParted) often keeps the GPT name but has no ext4 label; without this
# fallback /data silently became tmpfs. Only a partition that already holds ext4 is used (checked by the mount below); nothing is formatted here.
# Prints "DEVICE HOW". The system disk's own partitions come first, read directly (an ext4 label is 16 bytes at offset 1144, after the
# magic EF53 at 1080): busybox findfs reads every block device, ~50 loop devices here, 0.37 s per call (NVMe boot 30: 0.74 s for
# the data and metadata lookups). findfs over all devices stays as the fallback, except for GBOS_META when gbos/metadata.img exists
# (dual boot: there is no such partition, the image is used). GBOS_SYSFS_ROOT=, GBOS_DEV_ROOT= and blk() are for tests.
blk() { [ -b "$1" ]; }
ext4_label() { [ "$(dd if="$1" bs=1 skip=1080 count=2 2>/dev/null | od -An -tx1 | tr -d ' \n')" = 53ef ] && dd if="$1" bs=1 skip=1144 count=16 2>/dev/null | tr -d '\000'; }
find_part() {
  _s=${GBOS_SYSFS_ROOT:-/sys}; _d=${GBOS_DEV_ROOT:-/dev}
  _pd=$(basename "$(readlink -f $_s/class/block/$(basename $DEV)/.. 2>/dev/null)" 2>/dev/null)
  if [ -n "$_pd" ]; then
    for _q in $_s/class/block/$_pd/*/partition; do
      [ -e "$_q" ] || continue; _n=${_q%/partition}; _n=${_n##*/}
      blk $_d/$_n && [ "$(ext4_label $_d/$_n)" = "$1" ] && { echo "$_d/$_n label"; return; }
    done
    for _q in $_s/class/block/$_pd/*/partition; do
      [ -e "$_q" ] || continue; _n=${_q%/partition}; _n=${_n##*/}
      grep -qx "PARTNAME=$1" $_s/class/block/$_n/uevent 2>/dev/null && blk $_d/$_n && { echo "$_d/$_n GPT name"; return; }
    done
  fi
  [ "$1" = GBOS_META ] && [ -f $G/metadata.img ] && return
  _p=$(findfs LABEL=$1 2>/dev/null); [ -n "$_p" ] && echo "$_p label (other disk)"
}
if [ $FROM = nvme ]; then
  DATA=$(find_part GBOS_DATA); META=$(find_part GBOS_META)
  [ -n "$DATA" ] && log "data partition: ${DATA%% *} (found by ${DATA#* })" \
    || log "data partition: none (no ext4 label GBOS_DATA and no GPT partition named GBOS_DATA on the system disk)"
  DATA=${DATA%% *}; META=${META%% *}
  # A dual-boot install (installer mode 1) has no GBOS_META partition: /metadata is the 64 MB ext4 image gbos/metadata.img inside GBOSSYS.
  # loop12 is free in both layouts (0-5 and 7 are super.img, 8-11 the separate images, 6 the fake boot disk).
  if [ -n "$DATA" ] && [ -z "$META" ] && [ -f $G/metadata.img ]; then
    if losetup /dev/loop12 $G/metadata.img 2>/dev/null; then META=/dev/loop12; log "metadata: image $G/metadata.img on loop12"
    else log "metadata: losetup of $G/metadata.img FAILED"; fi
  fi
fi
e2fsck_p() { [ -x $G/installer/bin/e2fsck ] && $G/installer/lib/ld-musl-x86_64.so.1 --library-path $G/installer/lib $G/installer/bin/e2fsck -p "$1" >> $L/fsck.txt 2>&1; log "e2fsck -p $1 rc=$?"; }
if [ -n "$DATA" ] && [ -n "$META" ]; then
  e2fsck_p $META; e2fsck_p $DATA
  mount -t ext4 -o noatime,nosuid,nodev $META /new/metadata && log "metadata: ext4 $META" \
    || { log "metadata ext4 mount FAILED, using tmpfs"; mount -t tmpfs tmpfs /new/metadata; }
  if mount -t ext4 -o noatime,nosuid,nodev $DATA /new/data; then
    log "data: ext4 $DATA ($(df -h /new/data | awk 'NR==2{print $4}') free)"
    [ -e /new/data/.gbos_init ] || { chown 1000:1000 /new/data; chmod 0771 /new/data; : > /new/data/.gbos_init; }
  else
    log "data ext4 mount FAILED, using tmpfs"; mount -t tmpfs -o mode=0771 tmpfs /new/data
  fi
else
  mount -t tmpfs -o mode=0771 tmpfs /new/data
  mount -t tmpfs tmpfs /new/metadata
  log "data/metadata: tmpfs (not persistent)"
fi
mount -t devpts devpts /dev/pts -o mode=0620,ptmxmode=0666 2>/dev/null
mknod -m 666 /dev/ptmx c 5 2 2>/dev/null; mknod -m 666 /dev/zero c 1 5 2>/dev/null
mknod -m 666 /dev/random c 1 8 2>/dev/null; mknod -m 666 /dev/urandom c 1 9 2>/dev/null

# Ensure all DRM character devices exist in /dev/dri with permissions 0666
mkdir -p -m 0755 /dev/dri
for _c in /sys/class/drm/card[0-9]* /sys/class/drm/renderD[0-9]*; do
  [ -f "$_c/dev" ] || continue
  _name=${_c##*/}
  _dev=$(cat "$_c/dev")
  [ -c "/dev/dri/$_name" ] || mknod -m 0666 "/dev/dri/$_name" c ${_dev%:*} ${_dev#*:}
done
# Point /dev/dri/card0 at active display GPU (e.g. card1 if simpledrm took card0)
_prim=
for _s in /sys/class/drm/card*-*/status; do
  [ -f "$_s" ] || continue
  if grep -q '^connected' "$_s" 2>/dev/null; then
    _prim=${_s%/status}; _prim=${_prim##*/}; _prim=${_prim%%-*}; break
  fi
done
if [ -z "$_prim" ]; then
  for _c in /sys/class/drm/card[0-9]*; do
    case ${_c##*/} in card*-*) continue;; esac
    _drv=$(readlink "$_c/device/driver" 2>/dev/null); _drv=${_drv##*/}
    case "$_drv" in i915|xe|amdgpu|nouveau|radeon) _prim=${_c##*/}; break;; esac
  done
fi
if [ -n "$_prim" ] && [ "$_prim" != "card0" ] && [ -f "/sys/class/drm/$_prim/dev" ]; then
  _pdev=$(cat "/sys/class/drm/$_prim/dev")
  rm -f /dev/dri/card0
  mknod -m 0666 /dev/dri/card0 c ${_pdev%:*} ${_pdev#*:}
  log "drm: primary display on $_prim ($_pdev), mapped to /dev/dri/card0"
fi
chmod 0666 /dev/dri/* 2>/dev/null || true

dmesg > $L/stage0-dmesg.txt; sync
sleep $EXTRA_SLEEP
[ -f /a11y/stop.sh ] && . /a11y/stop.sh
mount --move /dev /new/dev; mount --move /proc /new/proc; mount --move /sys /new/sys
mount -t selinuxfs selinuxfs /new/sys/fs/selinux
for d in mnt debug_ramdisk second_stage_resources; do mount -t tmpfs -o mode=0755 tmpfs /new/$d; done
echo "gbos-stage0: switching root -> /system/bin/init selinux_setup" > /new/dev/kmsg
exec switch_root /new /system/bin/init selinux_setup
