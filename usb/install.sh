# gbOS86 installer/updater for the laptop's internal disk: NVMe, eMMC or SATA (M.2 SATA / 2.5"). Sourced by stage0 for menu choice 2 (or gbos.cfg
# MODE=install), after the stick is mounted at /gbos ($G=/gbos/gbos, log dir $L, stick partition $DEV) and drivers loaded.
#
# ERASES THE WHOLE TARGET DISK and lays it out as:
#   p1 GBOS_EFI   512 MiB FAT32, EFI system partition: EFI/BOOT/BOOTX64.EFI (this kernel + stage0)
#   p2 GBOSSYS     12 GiB FAT32: gbos/ as on the stick (super.img, hook.sh, firmware, ...)
#   p3 GBOS_META   64 MiB ext4: Android /metadata
#   p4 GBOS_DATA   rest   ext4: Android /data
# Nothing is written until the disk's serial number is typed (eMMC: the MMC serial, or its CID if that is empty or zero; SATA: the drive's serial). Every copied file is checked with
# sha256 after being read back from the disk. Never returns: powers off or waits on failure.

I=$G/installer
tool() { $I/lib/ld-musl-x86_64.so.1 --library-path $I/lib $I/bin/"$@"; }
# fat_off poweroff|reboot: leave the stick's FAT clean first (usb/stick_fat.sh: stop stage0's kmsg copier, sync, remount /gbos read-only;
# without it every power-off from here left the volume dirty). Nothing reaches the stick's logs after this.
fat_off() { [ -f $G/stick_fat.sh ] && . $G/stick_fat.sh && gbos_fat_release "$DEV" /gbos "$L"; "$1" -f; }
# The same read-only FAT check as a normal boot (hook.sh does not run in install mode): logs/boot-N/fat-check.txt, and a stick that is
# dirty only because of an earlier power-off gets its flag cleared, otherwise fat_off's read-only remount cannot make it clean.
[ -f $G/stick_fat.sh ] && . $G/stick_fat.sh && gbos_fat_boot_check "$DEV" /gbos "$L"
TTY=/dev/tty1
SPEECH=0; [ -f /a11y/active ] && SPEECH=1   # stage0's screen reader (usb/a11y/) is running: keep the text short and speakable
say() {
  # Rulers like "=====" are read out character by character; leave them out when it speaks (they stay in the log).
  case "$*" in ======*) [ $SPEECH = 1 ] || echo "$*" > $TTY;; *) echo "$*" > $TTY;; esac
  _uptime_s=$(cut -d. -f1 /proc/uptime 2>/dev/null || echo 0)
  echo "[${_uptime_s}s] $*" >> $L/install.log
}
halt_here() {
  say ""
  say "$1"
  ask "Press Enter to reboot (or turn off power now): "
  sync
  fat_off reboot
}
# save_logs MOUNTED_GBOS_DIR [BOOTS]: copy the installed system's last BOOTS (default 3) boot-N log dirs to
# this boot's log dir on the stick (gbos/logs/boot-N/nvme-logs). A file FAT can't read in full (cluster chain
# cut short by a power-off) is copied with dd conv=noerror,sync instead of failing; the tail is then NULs.
save_logs() {
  mkdir -p $L/nvme-logs
  for b in $(ls $1/logs | sort -t- -k2 -n | tail -n ${2:-3}); do
    say "  $b"
    (cd $1/logs && find $b -type d) | while read d; do mkdir -p $L/nvme-logs/$d; done
    (cd $1/logs && find $b -type f) | while read f; do
      cp $1/logs/$f $L/nvme-logs/$f 2>/dev/null || dd if=$1/logs/$f of=$L/nvme-logs/$f bs=4k conv=noerror,sync 2>/dev/null
    done
  done
  sync
}
die() { halt_here "INSTALL FAILED: $*  (log: gbos/logs/boot-$N/install.log on the stick)"; }
ask() { printf '%s' "$1" > $TTY; read -r REPLY < $TTY; echo "$1$REPLY" >> $L/install.log; }
# check SOURCE COPY: byte-for-byte compare (the page cache is dropped before verifying, so this re-reads the copy from the disk). Much
# faster than hashing both files with busybox's software sha256 (that took minutes for the 5 GB system image).
check() { cmp -s "$1" "$2" || die "verify failed: $2"; echo "ok $2" >> $L/install.log; }
# super_check_stick: the stick's super.img against the sha256 its system.manifest lists, before it is copied. A damaged stick (Latitude
# 5300, 2026-11-30: 507 MiB of zeroed blocks inside super.img) passed the size and header checks and the NVMe got the damage. Sets
# SUPER_OK=1 when the hash matched. No manifest, or a manifest listing another size (stale, e.g. deploy_stick.sh --over-set): logged,
# not checked. Same size but another hash: damage or a stale manifest, so it asks instead of refusing.
SUPER_OK=0
super_check_stick() {
  _sw=$(awk '$1 == "f" && $4 == "super.img" { print $2 " " $3; exit }' $G/system.manifest 2>/dev/null)
  _sz=$(stat -c %s $G/super.img 2>/dev/null || echo 0)
  if [ -z "$_sw" ]; then echo "super.img: not in a system.manifest, checked by size and header only" >> $L/install.log; return 0; fi
  if [ "${_sw#* }" != "$_sz" ]; then
    echo "super.img: system.manifest lists ${_sw#* } bytes, the stick has $_sz (stale manifest), not hash-checked" >> $L/install.log; return 0
  fi
  say "  Checking the stick's system image (sha256, about a minute) ..."
  _sg=$(sha256sum $G/super.img | cut -d' ' -f1)
  if [ "$_sg" = "${_sw% *}" ]; then SUPER_OK=1; echo "ok super.img sha256 $_sg (stick, matches system.manifest)" >> $L/install.log; return 0; fi
  say ""
  say "The stick's system image does not match its system.manifest:"
  say "  sha256 $_sg"
  say "  listed ${_sw% *}"
  say "The stick is probably damaged (write it again), or system.manifest is out of date."
  ask "Type CONTINUE to copy it anyway, anything else cancels: "
  [ "$REPLY" = CONTINUE ] || halt_here "Cancelled. The system image was not copied."
}

# Big items (system image, firmware, modules) are skipped on update when nothing about them changed since the last VERIFIED copy.
# A "stamp" is a hash of an item's file names, sizes and modification times on the stick. It is saved on the SSD (gbos/.stamps/) only
# after the copy was verified, so the next update compares two short strings instead of reading ~5.5 GB twice and re-copying ~400 MB.
# Replacing an item on the stick changes its file times, so a stale stamp cannot hide a real change. UPDATE_FULL=1 in gbos.cfg, or a
# missing stamp, forces the full compare, copy and verify.
STAMPED="super.img firmware modules"
stamp_of() { _l=$(find "$G/$1" -type f -exec stat -c '%n %s %Y' {} + 2>/dev/null | sort); [ -n "$_l" ] || return 1; printf '%s\n' "$_l" | sha256sum | cut -d' ' -f1; }
# Stamps are only trusted while the installed set is the one they were saved for (.stamps/set = sha256 of its system.manifest, written
# by sysupdate.sh stamp-set): a system update made without the stick changes system.manifest (and deletes .stamps), so a stale stamp can
# never pair the stick's scripts with the update's super.img. super.img is never skipped when a file tied to its Google build differs
# (M1_PAIR_CHANGED, from sysupdate.sh menu1-check).
stamp_same() {
  [ -z "$UPDATE_FULL" ] && [ "${M1_STAMPS_TRUSTED:-0}" = 1 ] || return 1
  [ "$1" = super.img ] && [ "${M1_PAIR_CHANGED:-1}" != 0 ] && return 1
  [ -f /mnt/nsys/gbos/.stamps/$1 ] && _s=$(stamp_of $1) && [ "$(cat /mnt/nsys/gbos/.stamps/$1)" = "$_s" ]
}
stamp_save() { _s=$(stamp_of $1) && mkdir -p /mnt/nsys/gbos/.stamps && printf '%s\n' "$_s" > /mnt/nsys/gbos/.stamps/$1; }
# The system set (usb/sysupdate.sh, docs/system-update.md): after a copy, the installed system.manifest is the stick's only when it matches
# the stick's files; an update's leftovers (state, backups, kernel copy) are dropped; then the stamps are tied to that set.
m1_finish() {
  [ -f $G/sysupdate.sh ] && sh $G/sysupdate.sh menu1-finish $G /mnt/nsys/gbos >> $L/install.log 2>&1
  for i in $STAMPED; do stamp_save $i || say "  (could not save the update stamp for $i; the next update will do a full compare)"; done
  [ -f $G/sysupdate.sh ] && sh $G/sysupdate.sh stamp-set /mnt/nsys/gbos >> $L/install.log 2>&1
  return 0
}
is_skipped() { case " $SKIP " in *" $1 "*) return 0;; esac; return 1; }

# Write the installed system's gbos.cfg from the stick's: it boots normally. [DIR] = the installed gbos folder (tests).
# The laptop's own settings are replaced. When they differ, the previous file is kept as gbos.cfg.before-update: the Updater app
# (Settings > Experimental > Boot options) offers to set its options back (sysupdate.sh cfg-restore). A second Update with the same stick
# keeps that copy, because the laptop's file then equals the new one.
write_installed_cfg() {
  _wd=${1:-/mnt/nsys/gbos}
  { grep -v -e '^MODE=' -e '^ACTION=' $G/gbos.cfg; echo 'MODE=boot'; } > "$_wd/gbos.cfg.part"
  if [ -f "$_wd/gbos.cfg" ] && ! cmp -s "$_wd/gbos.cfg.part" "$_wd/gbos.cfg"; then
    cp "$_wd/gbos.cfg" "$_wd/gbos.cfg.before-update" && say "  gbos.cfg: the laptop's boot options were kept (Updater app > Settings > Experimental can restore them)" \
      || say "  could not save the previous gbos.cfg"
  fi
  mv -f "$_wd/gbos.cfg.part" "$_wd/gbos.cfg"
}

# Suppress kernel console printk mirroring so log messages are not echoed on screen
echo "1 1 1 1" > /proc/sys/kernel/printk 2>/dev/null || true
dmesg -n 1 2>/dev/null || true
chvt 1 2>/dev/null
clear > $TTY 2>/dev/null
say "=============================================================="
say " gbOS86 installer"
say "=============================================================="

# Everything this needs must be on the stick before anything is touched.
STICKDISK=$(basename $(readlink -f /sys/class/block/${DEV##*/}/..))
EFIPART=$(tool sfdisk -d /dev/$STICKDISK 2>/dev/null | awk 'toupper($0) ~ /TYPE=C12A7328-F81F-11D2-BA4B-00A0C93EC93B/ {print $1; exit}')
[ -b "$EFIPART" ] || EFIPART=$(findfs LABEL=GBOS_EFI 2>/dev/null)
[ -b "$EFIPART" ] || EFIPART=$(findfs LABEL=EFI 2>/dev/null)
[ -b "$EFIPART" ] || EFIPART=/dev/$(ls /sys/class/block/$STICKDISK | grep -m1 "^${STICKDISK}p\?1$")
mkdir -p /mnt/stickefi && mount -t vfat -o ro $EFIPART /mnt/stickefi 2>/dev/null \
  || die "cannot mount the stick's EFI partition ($EFIPART)"
# A Linux kernel has "HdrS" at 0x202, signed or not. EFI/BOOT/BOOTX64.EFI can be a boot manager instead (shim, or rEFInd put there by hand).
is_kernel() { [ "$(dd if="$1" bs=1 skip=514 count=4 2>/dev/null)" = HdrS ]; }
KERNEL=""
for k in /mnt/stickefi/EFI/gbos/vmlinuz.efi /mnt/stickefi/EFI/gbos/BOOTX64.EFI /mnt/stickefi/EFI/gbos86/BOOTX64.EFI /gbos/EFI/gbos86/BOOTX64.EFI /mnt/stickefi/EFI/BOOT/BOOTX64.EFI /gbos/EFI/BOOT/BOOTX64.EFI $G/../EFI/BOOT/BOOTX64.EFI; do
  [ -f "$k" ] && is_kernel "$k" && KERNEL="$k" && break
done
[ -f "$KERNEL" ] || die "no gbOS86 kernel on the stick (EFI/gbos/vmlinuz.efi, EFI/gbos86/BOOTX64.EFI or EFI/BOOT/BOOTX64.EFI)"
echo "kernel: $KERNEL ($(stat -c %s "$KERNEL") bytes)" >> $L/install.log
# Cache the kernel in RAM and unmount the EFI partition so it does not keep the target disk busy
mkdir -p /tmp && cp "$KERNEL" /tmp/BOOTX64.EFI && KERNEL=/tmp/BOOTX64.EFI
# A Secure Boot stick (docs/secure-boot.md): there EFI/BOOT/BOOTX64.EFI is shim, not the kernel. Its chain is kept in RAM too, and a
# clean install or an update of our own EFI partition puts it there. SB_FILES: shim last, so the old kernel stays until the rest is in.
SB=0
SB_FILES="EFI/debian/grub.cfg EFI/BOOT/grubx64.efi EFI/BOOT/mmx64.efi gbos86.cer EFI/BOOT/BOOTX64.EFI"
if [ -f /mnt/stickefi/EFI/gbos/vmlinuz.efi ]; then
  for f in $SB_FILES; do
    mkdir -p /tmp/sb/$(dirname $f) && cp /mnt/stickefi/$f /tmp/sb/$f || die "the stick's Secure Boot file $f is missing"
  done
  SB=1
fi
umount /mnt/stickefi 2>/dev/null || true
# Whether a PE file carries a signature (its certificate table is not empty).
is_signed() {
  _pe=$(od -An -tu4 -j60 -N4 "$1" | tr -d ' '); [ -n "$_pe" ] || return 1
  _cs=$(od -An -tu4 -j$((_pe + 24 + 112 + 36)) -N4 "$1" | tr -d ' '); [ "${_cs:-0}" -gt 0 ] 2>/dev/null
}
# sb_put EFIMOUNT: the Secure Boot chain and the signed kernel (EFI/gbos/vmlinuz.efi), each file compared after writing.
sb_put() {
  mkdir -p $1/EFI/gbos $1/EFI/BOOT $1/EFI/debian
  cp $KERNEL $1/EFI/gbos/vmlinuz.efi || die "copy of the kernel failed"
  for f in $SB_FILES; do cp /tmp/sb/$f $1/$f || die "copy $f failed"; done
  sync
}
sb_check() { check $KERNEL $1/EFI/gbos/vmlinuz.efi; for f in $SB_FILES; do check /tmp/sb/$f $1/$f; done; }
FILES="super.img super.layout hook.sh stick_fat.sh optimize.sh aidiag.sh native_zygote.sh early_patch.sh sensor_vendor_overlay.sh sensor_trial_diag.sh tablet_mode.sh hwdetect.sh sensordiag.sh sleepdiag.sh mask_vendor_modules.sh apex_patch.sh crossystem bootdisk.img libkm_compat.so system_ext_manifest.xml soft_gk sysupdate.sh sysupdate.pub report.pub apps_install.sh phonehub_fix.sh phonehub-tool.jar ror_clear.sh"
[ -f "$G/gbos_fp" ] && FILES="$FILES gbos_fp"
# The open thermal HAL (thermal/build.sh, THERMAL_HAL=1 in gbos.cfg): optional, a build product that is not in git.
[ -f "$G/gbos_thermal_hal" ] && FILES="$FILES gbos_thermal_hal"
# The gbOS86 Updater app (updater-app/, docs/system-update.md): optional, installed by hook.sh at boot when present.
[ -f "$G/gbos86-updater.apk" ] && FILES="$FILES gbos86-updater.apk"
# The tagged gbos.cfg the Updater app's boot options read (deploy_stick.sh / make_gbos86_image.sh put it on the stick; sets carry it).
[ -f "$G/gbos.cfg.default" ] && FILES="$FILES gbos.cfg.default"
DIRS="firmware patched audio installer kmod modules surface ksu"
# Optional, used at boot when present: sensors/, camera/ (calibration extracted from the Windows tuning files,
# stick only, never in git: read by installer/bin/ipu6-camera-bridge.sh), thermal/ (hook.sh's Latitude 7320
# thermal config), display/ (hook.sh's Latitude 7320 adaptive-brightness overlay and panel curve). Without camera/
# and thermal/ an installed system silently booted without them. ipu6hal/ (Latitude 7320 images: Intel's IPU6 HAL for
# CAMERA_INTEL_HAL, read by installer/bin/ipu6-camera-bridge.sh): never part of a system update, so the install is its only way there.
for d in sensors camera thermal display apps ipu6hal ipu7hal; do [ ! -d "$G/$d" ] || DIRS="$DIRS $d"; done
for f in $FILES; do [ -f $G/$f ] || die "missing gbos/$f on the stick"; done
for d in $DIRS; do [ -d $G/$d ] || die "missing gbos/$d/ on the stick"; done
tool sfdisk --version > /dev/null 2>&1 || die "partitioning tools in gbos/installer/ don't run"

# installed_part LABEL: the partition with that label that belongs to an installed gbOS86. A stick that keeps its data has its own GBOS_EFI,
# GBOS_META and GBOS_DATA: findfs could return those, and then dual-boot stopped ("already exists") or the new install got no metadata.img.
# They only count when the stick's disk is the target ($T) or has an install in its free space (a GBOSSYS besides $DEV, the stick's own volume).
installed_part() {
  _skip=1; [ "${T:-}" = "$STICKDISK" ] && _skip=0
  for _p in $(parts_labelled GBOSSYS); do [ "$_p" != "$DEV" ] && [ "$(gp_disk "$_p")" = "/dev/$STICKDISK" ] && _skip=0; done
  for _p in $(parts_labelled "$1"); do
    [ $_skip = 1 ] && [ "$(gp_disk "$_p")" = "/dev/$STICKDISK" ] && continue
    echo "$_p"; return 0
  done
}

# ACTION=update in gbos.cfg: don't erase anything. Save the installed system's last 3 boots of logs
# to this boot's log dir on the stick, then bring its gbos/ files and kernel up to the stick's.
# GBOS_DATA and GBOS_META (apps, accounts, settings) are not touched.
# The EFI partition of the internal disk that holds $1 (GBOSSYS). The stick's own EFI partition is also labelled EFI, so a label lookup
# can return the wrong one: take the EFI system partition (GPT type) from the same disk, labels only as a fallback.
internal_efi() {
  [ -b "$1" ] || return 0
  _d=/dev/$(basename "$(readlink -f /sys/class/block/$(basename $1)/..)")
  _e=$(tool sfdisk -d $_d 2>/dev/null | awk 'toupper($0) ~ /TYPE=C12A7328-F81F-11D2-BA4B-00A0C93EC93B/ {print $1; exit}')
  [ -n "$_e" ] || _e=$(findfs LABEL=GBOS_EFI 2>/dev/null)
  [ -n "$_e" ] || _e=$(findfs LABEL=EFI 2>/dev/null)
  [ -n "$_e" ] || _e=$(findfs LABEL=SYSTEM 2>/dev/null)
  [ -n "$_e" ] || _e=$(findfs LABEL=ESP 2>/dev/null)
  [ -n "$_e" ] || _e=$(findfs LABEL=SYSTEM_DRV 2>/dev/null)
  echo "$_e"
}
# >>> grow_gbossys (tools/test_grow_gbossys.sh runs this block on loop devices)
# Installs made before 2026-12-05 have an 8 GiB GBOSSYS. The Updater app needs a new Google build's super.img (~3.6 GiB) next to the
# current one, which 8 GiB cannot hold, so Update (menu 1) offers to move GBOSSYS to a new 12 GiB partition: GBOS_DATA's ext4 gives
# 12 GiB from its end (resize2fs; apps and data stay, nothing is moved to a new place on the disk), the new partition is made in that
# space (label GBOSNEW while it fills), every file is copied and compared, then the labels swap (old: GBOSOLD, new: GBOSSYS) and the
# old partition is removed (its 8 GiB become unallocated; on a dual-boot laptop Windows Disk Management can add them to C:).
# GROW_GBOSSYS=0 in gbos.cfg never asks. A power cut at any step is finished by grow_resume at the next stick start.
GROW_PART=25165824   # 12 GiB in 512-byte sectors
gp_sys() { cat /sys/class/block/$(basename $1)/$2 2>/dev/null; }
gp_disk() { echo /dev/$(basename "$(readlink -f /sys/class/block/$(basename $1)/..)"); }
gp_find() { tool sfdisk -d $1 2>/dev/null | grep -E "start= *$2," | cut -d' ' -f1; }   # partition node starting at sector $2
# parts_labelled LABEL: every partition whose file system has that label, where findfs only gives the first. When blkid finds none (or doesn't
# run), what findfs says, so that an install is never missed.
parts_labelled() {
  _pl=$(for _p in /sys/class/block/*/partition; do
    _p=${_p%/partition}; _p=/dev/${_p##*/}
    [ -b "$_p" ] && tool blkid -p "$_p" 2>/dev/null | grep -q " LABEL=\"$1\"" && echo "$_p"
  done)
  echo "${_pl:-$(findfs LABEL=$1 2>/dev/null)}"
}
# partx -u updates the partitions the kernel knows, -a adds new ones (blockdev --rereadpt fails while the disk's EFI is mounted).
# stage0's /dev is a tmpfs filled by mdev, which never fixes a node whose minor number changed when the kernel re-read the table
# (sfdisk does that when nothing on the disk is mounted): drop this disk's partition nodes and let mdev make them again.
gp_rescan() {
  tool partx -u $1 >/dev/null 2>&1; tool partx -a $1 >/dev/null 2>&1; sleep 2
  case $1 in *[0-9]) rm -f ${1}p[0-9]*;; *) rm -f ${1}[0-9]*;; esac
  mdev -s 2>/dev/null
}
gp_delete() { # partition node: remove it from the GPT (its contents stay on the disk, unallocated)
  _gd=$(gp_disk $1); _gn=$(gp_sys $1 partition)
  [ -n "$_gn" ] && tool sfdisk --force --no-reread --delete $_gd $_gn >> $L/install.log 2>&1 && tool partx -d --nr $_gn $_gd >/dev/null 2>&1
  gp_rescan $_gd
}
grow_resume() {
  _o=$(findfs LABEL=GBOSOLD 2>/dev/null); _n=$(findfs LABEL=GBOSNEW 2>/dev/null); _s=$(findfs LABEL=GBOSSYS 2>/dev/null)
  [ -n "$_o$_n" ] || return 0
  if [ -z "$_s" ] && [ -n "$_n" ] && [ -n "$_o" ]; then
    # GBOSNEW was complete and checked before the old one became GBOSOLD
    say "Finishing the GBOSSYS move an earlier Update started ..."
    tool fatlabel $_n GBOSSYS >> $L/install.log 2>&1 || die "could not label $_n GBOSSYS"
    _s=$_n; _n=
  fi
  [ -n "$_s" ] && [ -n "$_o" ] && { gp_delete $_o; log "grow: removed the old GBOSSYS ($_o)"; }
  [ -z "$_s" ] && [ -n "$_o" ] && [ -z "$_n" ] && { tool fatlabel $_o GBOSSYS >> $L/install.log 2>&1; log "grow: GBOSOLD relabelled GBOSSYS (no new copy)"; }
  return 0
}
# $1 = GBOSSYS node (mounted rw at /mnt/nsys by the caller). Sets NSYS to the new partition when it grew; always leaves /mnt/nsys mounted rw.
grow_gbossys() {
  _ss=$(gp_sys $1 size); [ -n "$_ss" ] || return 0
  [ $_ss -lt $(( GROW_PART - 2097152 )) ] || return 0          # already about 12 GiB
  _gib=$(( _ss / 2097152 ))
  [ "${GROW_GBOSSYS:-1}" = 0 ] && { say "  GBOSSYS is $_gib GiB (GROW_GBOSSYS=0: not grown)"; return 0; }
  _d=$(gp_disk $1); _data=
  for _p in $(parts_labelled GBOS_DATA); do [ "$(gp_disk $_p)" = "$_d" ] && _data=$_p; done
  [ -n "$_data" ] || { say "  GBOSSYS is $_gib GiB; no GBOS_DATA on the same disk to take room from: not grown"; return 0; }
  _dn=$(gp_sys $_data partition); _ds=$(gp_sys $_data start); _dz=$(gp_sys $_data size)
  # room already made by an Update that lost power: a 12 GiB partition named GBOSSYS that is not $1, or free space right after GBOS_DATA
  _new=$(tool sfdisk -d $_d 2>/dev/null | grep 'name="GBOSSYS"' | grep -E "size= *$GROW_PART," | cut -d' ' -f1 | grep -vx "$1" | head -n 1)
  _next=$(tool sfdisk -d $_d 2>/dev/null | sed -n 's/.*start= *\([0-9]*\),.*/\1/p' | awk -v e=$(( _ds + _dz )) '$1 >= e' | sort -n | head -n 1)
  [ -n "$_next" ] || _next=$(( $(cat /sys/block/$(basename $_d)/size) - 2048 ))
  _gap=$(( _next - _ds - _dz ))
  say ""
  say "This laptop's gbOS system partition (GBOSSYS) is $_gib GiB. The Updater app needs 12 GiB to install new Google builds."
  say "The stick can grow it now: Android's data partition gives 12 GiB from its end (apps, accounts and settings stay), a new"
  say "12 GiB GBOSSYS is made there and every file is copied and checked. About 5 to 15 minutes. Keep the charger plugged in."
  for _ps in ${GROW_PSU:-/sys/class/power_supply}/*; do
    [ "$(cat $_ps/type 2>/dev/null)" = Battery ] && [ "$(cat $_ps/status 2>/dev/null)" = Discharging ] && { say "  The laptop runs on battery: not grown now (plug in the charger and run Update again)."; return 0; }
  done
  _c=$(sed -n 's/.*gbos_grow_confirm=\([^ ]*\).*/\1/p' /proc/cmdline)   # QEMU / loop-device tests only
  if [ -n "$_c" ]; then REPLY=$_c; say "(answer taken from the kernel command line: $REPLY)"; else ask "Type GROW to grow it (anything else: update without growing): "; fi
  [ "$REPLY" = GROW ] || { say "  not grown"; return 0; }
  umount /mnt/nsys || die "cannot unmount GBOSSYS"
  if [ -z "$_new" ] && [ $_gap -lt $GROW_PART ]; then
    say "  checking GBOS_DATA (e2fsck) ..."
    tool e2fsck -fp $_data >> $L/install.log 2>&1; [ $? -lt 4 ] || { mount -t vfat -o noatime $1 /mnt/nsys; say "  GBOS_DATA has errors e2fsck cannot fix by itself: not grown"; return 0; }
    _bs=$(tool blkid -p -o export $_data 2>/dev/null | sed -n 's/^BLOCK_SIZE=//p'); [ -n "$_bs" ] || _bs=4096
    _min=$(tool resize2fs -P $_data 2>/dev/null | sed -n 's/.*minimum size of the filesystem: *//p')
    _nz=$(( (_dz - GROW_PART) / 2048 * 2048 ))
    if [ -z "$_min" ] || [ $(( _min * _bs / 512 + 8388608 )) -gt $_nz ]; then
      mount -t vfat -o noatime $1 /mnt/nsys; say "  GBOS_DATA needs 16 GiB free (12 GiB for GBOSSYS + 4 GiB to spare): not grown"; return 0
    fi
    say "  shrinking GBOS_DATA by 12 GiB (resize2fs: do not turn the laptop off) ..."
    tool resize2fs $_data $(( _nz / 2 ))K >> $L/install.log 2>&1 || die "resize2fs failed (install.log); GBOSSYS is unchanged, run e2fsck on GBOS_DATA before using it"
    tool e2fsck -fn $_data >> $L/install.log 2>&1 || die "GBOS_DATA fails e2fsck after resize2fs (install.log)"
    echo ", $_nz" | tool sfdisk --force --no-reread -N $_dn $_d >> $L/install.log 2>&1 || die "sfdisk could not shrink the GBOS_DATA partition (its ext4 already fits: run Update again)"
    gp_rescan $_d
    _dz=$_nz
  fi
  if [ -z "$_new" ]; then
    _ns=$(( (_ds + _dz + 2047) / 2048 * 2048 ))
    echo "start=$_ns, size=$GROW_PART, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, name=\"GBOSSYS\"" \
      | tool sfdisk --force --no-reread --append $_d >> $L/install.log 2>&1 || die "sfdisk could not add the new GBOSSYS partition (install.log)"
    gp_rescan $_d
    _new=$(gp_find $_d $_ns)
  fi
  for _i in 1 2 3 4 5; do [ -n "$_new" ] && [ -b "$_new" ] && break; gp_rescan $_d; _new=$(gp_find $_d $_ns); done
  [ -n "$_new" ] && [ -b "$_new" ] || die "the new GBOSSYS partition did not appear"
  _at=$(tool sfdisk --part-attrs $_d $(gp_sys $1 partition) 2>/dev/null)
  [ -n "$_at" ] && tool sfdisk --part-attrs $_d $(gp_sys $_new partition) "$_at" >> $L/install.log 2>&1 && gp_rescan $_d
  say "  copying GBOSSYS to the new 12 GiB partition ($_new) ..."
  tool mkfs.fat -F 32 -n GBOSNEW $_new >> $L/install.log 2>&1 || die "mkfs.fat $_new failed"
  mkdir -p /mnt/gsys
  mount -t vfat -o ro $1 /mnt/nsys || die "mount GBOSSYS failed"
  mount -t vfat -o noatime $_new /mnt/gsys || die "mount the new GBOSSYS failed"
  cp -a /mnt/nsys/. /mnt/gsys/ >> $L/install.log 2>&1 || log "grow: cp reported errors (checked below)"
  # every file must match, except unreadable old logs (FAT damage); this stick already saved the last 3 boots' logs
  (cd /mnt/nsys && find . -type f) | while read -r _f; do
    cmp -s "/mnt/nsys/$_f" "/mnt/gsys/$_f" && continue
    case "$_f" in ./gbos/logs/*) echo "grow: log not copied: $_f" >> $L/install.log;; *) echo "grow: differs: $_f" >> $L/install.log; exit 1;; esac
  done || die "the copy on the new partition differs (install.log); the old GBOSSYS is unchanged and still in use"
  sync; umount /mnt/gsys /mnt/nsys
  tool fatlabel $1 GBOSOLD >> $L/install.log 2>&1 || die "could not relabel the old GBOSSYS"
  tool fatlabel $_new GBOSSYS >> $L/install.log 2>&1 || die "could not label the new GBOSSYS (run Update again: it finishes the switch)"
  gp_delete $1
  NSYS=$_new
  mount -t vfat -o noatime $NSYS /mnt/nsys || die "mount the new GBOSSYS failed"
  say "  GBOSSYS is now 12 GiB ($NSYS). The old $_gib GiB are unallocated space."
  log "grow: GBOSSYS moved to $NSYS (12 GiB); GBOS_DATA $_data now $(( _dz / 2048 )) MiB"
}
# <<< grow_gbossys
grow_resume
NSYS=$(findfs LABEL=GBOSSYS 2>/dev/null)
NEFI=$(internal_efi $NSYS)
NDATA=$(findfs LABEL=GBOS_DATA 2>/dev/null)
if [ -z "$ACTION" ] && [ -n "$NSYS" ] && [ -n "$NDATA" ]; then
  # An install exists: never erase it just because the stick was left in. Ask.
  say "Found an existing gbOS86 install on the internal disk."
  say "  1) Update it: keep apps, accounts and settings; save its logs to this stick"
  say "  2) Reinstall: ERASE the disk and install from scratch"
  say "  3) Only save its logs to this stick (nothing on the disk is changed)"
  say "  anything else: cancel"
  ask "choice> "
  case "$REPLY" in 1) ACTION=update;; 2) ACTION=install;; 3) ACTION=logs;; *) halt_here "Cancelled. Nothing was written.";; esac
fi
# ACTION=logs (menu choice 3, or ACTION=logs in gbos.cfg): read-only on the internal disk, takes seconds.
# LOG_BOOTS in gbos.cfg = how many of the installed system's last boots to copy (default 3).
if [ "$ACTION" = logs ]; then
  [ -n "$NSYS" ] || die "no gbos install on the internal disk (GBOSSYS not found)"
  mkdir -p /mnt/nsys
  mount -t vfat -o ro $NSYS /mnt/nsys || die "mount GBOSSYS failed"
  [ -d /mnt/nsys/gbos/logs ] || die "the installed system has no gbos/logs"
  say "Saving the installed system's last ${LOG_BOOTS:-3} boots of logs to the stick (gbos/logs/boot-$N/nvme-logs) ..."
  save_logs /mnt/nsys/gbos ${LOG_BOOTS:-3}
  umount /mnt/nsys; sync
  say ""
  say "Logs saved. Remove the USB stick and turn the laptop back on."
  log "install: logs saved"; sync
  ask "Press Enter to power off. "
  fat_off poweroff
fi
if [ "${ACTION:-install}" = update ]; then
  NSYS=$(findfs LABEL=GBOSSYS 2>/dev/null)
  NEFI=$(internal_efi $NSYS)
  [ -n "$NSYS" ] && [ -n "$NEFI" ] || die "no gbos install on the internal disk (GBOSSYS/EFI not found)"
  mkdir -p /mnt/nsys /mnt/nefi
  mount -t vfat -o noatime $NSYS /mnt/nsys || die "mount GBOSSYS failed"
  mount -t vfat $NEFI /mnt/nefi || die "mount EFI failed"
  # A dual-boot install keeps its kernel in the machine's own EFI partition as EFI/gbos86/BOOTX64.EFI. An EFI partition that is not ours
  # (not labelled GBOS_EFI) without that file is some other OS's: never write to it.
  # An update that replaced the kernel in place (no room for two on a small ESP) and lost power can leave EFI/gbos86 without it.
  SHARED_EFI=0; [ -f /mnt/nefi/EFI/gbos86/BOOTX64.EFI ] || [ -d /mnt/nefi/EFI/gbos86 ] && SHARED_EFI=1
  [ "$NEFI" = "$(installed_part GBOS_EFI)" ] || [ $SHARED_EFI = 1 ] || die "$NEFI is not a gbOS86 EFI partition (no EFI/gbos86/BOOTX64.EFI); nothing was changed"
  # EFIK: how the kernel goes onto the EFI partition. sb = with the Secure Boot chain; sbkernel = the install has the chain and the
  # stick does not, so only its (signed) kernel is replaced; plain = EFI/BOOT or, dual boot, EFI/gbos86.
  EFIK=plain
  if [ $SHARED_EFI = 0 ]; then
    if [ $SB = 1 ]; then EFIK=sb
    elif [ -f /mnt/nefi/EFI/gbos/vmlinuz.efi ]; then
      is_signed $KERNEL || die "the laptop starts with Secure Boot and this stick's kernel is not signed; nothing was changed"
      EFIK=sbkernel
    fi
  fi
  say "Saving the installed system's logs to the stick (gbos/logs/boot-$N/nvme-logs) ..."
  save_logs /mnt/nsys/gbos 3
  # Which system sets: the stick's and the installed one (seq, Google build, commit). Refuse an older Google build over a newer one:
  # Android's /data was upgraded by the newer build and may not start on the older (a Reinstall wipes it).
  M1_STAMPS_TRUSTED=0; M1_PAIR_CHANGED=1
  if [ -f $G/sysupdate.sh ]; then
    sh $G/sysupdate.sh menu1-check $G /mnt/nsys/gbos > /tmp/menu1-check 2>> $L/install.log
    cat /tmp/menu1-check >> $L/install.log
    m1() { sed -n "s/^$1=//p" /tmp/menu1-check | head -n 1; }
    M1_STAMPS_TRUSTED=$(m1 stamps_trusted); M1_PAIR_CHANGED=$(m1 pairing_changed)
    say "  installed: Google build $(m1 nvme_build), $(m1 nvme_set)"
    say "  stick:     Google build $(m1 stick_build), $(m1 stick_set)"
    [ "$(m1 update_pending)" = 1 ] && say "  A system update made without the stick is pending on the laptop; the stick's system replaces it."
    [ "$(m1 inbox)" != 0 ] && say "  Note: an update is waiting in update.inbox on the laptop; it is checked at the next start."
    if [ "$(m1 downgrade)" = 1 ]; then
      say ""
      say "The stick has an OLDER Google build ($(m1 stick_build)) than the laptop ($(m1 nvme_build))."
      say "Android's data was upgraded by the newer build and may not start on the older one. Reinstall (menu 2) is the safe way back."
      ask "Type DOWNGRADE to install the older build anyway, anything else cancels: "
      [ "$REPLY" = DOWNGRADE ] || { umount /mnt/nefi /mnt/nsys 2>/dev/null; halt_here "Cancelled. Nothing was changed."; }
    fi
  fi
  grow_gbossys $NSYS
  say "Updating the installed system (data is not touched) ..."
  SKIP=""
  for f in $FILES; do
    case " $STAMPED " in *" $f "*) if stamp_same $f; then SKIP="$SKIP $f"; say "  $f unchanged, skipped"; continue; fi;; esac
    cmp -s $G/$f /mnt/nsys/gbos/$f && continue
    [ "$f" = super.img ] && super_check_stick
    say "  $f"; cp $G/$f /mnt/nsys/gbos/$f || die "copy $f failed"
  done
  for d in $DIRS; do
    case " $STAMPED " in *" $d "*) if stamp_same $d; then SKIP="$SKIP $d"; say "  $d/ unchanged, skipped"; continue; fi;; esac
    say "  $d/"; rm -rf /mnt/nsys/gbos/$d; (cd "$G" && tar -cf - "$d") | (cd /mnt/nsys/gbos && tar -xf -) || cp -r "$G/$d" /mnt/nsys/gbos/ || die "copy $d/ failed"
  done
  if [ $SHARED_EFI = 1 ]; then
    rm -f /mnt/nefi/EFI/gbos86/BOOTX64.NEW
    cmp -s $KERNEL /mnt/nefi/EFI/gbos86/BOOTX64.EFI || { say "  kernel (EFI/gbos86)"; cp $KERNEL /mnt/nefi/EFI/gbos86/BOOTX64.EFI || die "copy kernel failed"; }
    # Windows-side boot menu helpers (Setup-Boot-Menu.bat installs rEFInd from the refind folder next to it).
    for _w in Setup-Boot-Menu.bat Restart-to-gbOS86.bat Install-rEFInd-Theme.bat; do
      [ -f "$G/$_w" ] && ! cmp -s "$G/$_w" /mnt/nefi/EFI/gbos86/$_w && cp "$G/$_w" /mnt/nefi/EFI/gbos86/ 2>/dev/null || true
    done
    rm -f /mnt/nefi/EFI/gbos86/Add-gbOS-to-Windows-BootMenu.bat /mnt/nefi/EFI/gbos86/gbos86ldr.efi
    [ -d "$G/refind" ] && cp -r "$G/refind" /mnt/nefi/EFI/gbos86/ 2>/dev/null || true
  elif [ $EFIK = sb ]; then
    say "  kernel and Secure Boot files"; sb_put /mnt/nefi
  elif [ $EFIK = sbkernel ]; then
    cmp -s $KERNEL /mnt/nefi/EFI/gbos/vmlinuz.efi || { say "  kernel (EFI/gbos)"; cp $KERNEL /mnt/nefi/EFI/gbos/vmlinuz.efi || die "copy kernel failed"; }
  else
    cmp -s $KERNEL /mnt/nefi/EFI/BOOT/BOOTX64.EFI || { say "  kernel"; cp $KERNEL /mnt/nefi/EFI/BOOT/BOOTX64.EFI || die "copy kernel failed"; }
  fi
  # Settings such as DENSITY follow the stick; the installed copy always boots normally.
  write_installed_cfg
  sync; echo 3 > /proc/sys/vm/drop_caches
  say "Verifying ..."
  if [ $SHARED_EFI = 1 ]; then check $KERNEL /mnt/nefi/EFI/gbos86/BOOTX64.EFI
  elif [ $EFIK = sb ]; then sb_check /mnt/nefi
  elif [ $EFIK = sbkernel ]; then check $KERNEL /mnt/nefi/EFI/gbos/vmlinuz.efi
  else check $KERNEL /mnt/nefi/EFI/BOOT/BOOTX64.EFI; fi
  for f in $FILES; do is_skipped $f || check $G/$f /mnt/nsys/gbos/$f; done
  for d in $DIRS; do is_skipped $d && continue; (cd $G && find $d -type f) | while read f; do check $G/$f /mnt/nsys/gbos/$f; done || exit 1; done || die "verify failed"
  m1_finish
  umount /mnt/nefi /mnt/nsys /mnt/stickefi 2>/dev/null || true; sync
  say ""
  say "Update done. Remove the USB stick and turn the laptop back on."
  log "install: update complete"; sync
  ask "Press Enter to power off. "
  fat_off poweroff
fi

# Target: an internal disk, never the stick: an NVMe namespace, eMMC or a SATA disk. eMMC needs its host controller driver (sdhci-pci). The
# kernel's initramfs has it from kernel #33 on; older kernels only have it in the stick's module tree, so bind that tree and load it from there.
# The SATA/AHCI driver and the SCSI disk driver are built into the kernel.
if ! ls /sys/block | grep -q '^mmcblk'; then
  KVER=$(uname -r)
  KMOD="$G/modules/lib/modules/$KVER"
  [ -d "$KMOD" ] || KMOD="$G/modules/lib/modules/${KVER}+"
  [ -d "$KMOD" ] || KMOD="$G/modules/lib/modules/${KVER%+}"
  [ -f "$KMOD/modules.dep" ] && ! mountpoint -q /lib/modules 2>/dev/null && mount --bind "$G/modules/lib/modules" /lib/modules 2>/dev/null
  modprobe -q sdhci-pci 2>/dev/null && log "install: sdhci-pci loaded"
fi
# A disk is SATA when libata owns it: its sysfs path runs through an ataN port. A USB stick, a USB-SATA bridge, a card reader or a
# virtual disk is also an sdX, but its path goes through usb / virtio / ..., so it is never a target.
is_sata() { case "$(readlink -f /sys/block/$1 2>/dev/null)" in */ata[0-9]*/host*) return 0;; esac; return 1; }
# Candidates: nvmeXnY, and mmcblkN whose device type is MMC (eMMC). SD cards and card readers are never targets; the eMMC's own
# mmcblkNbootX / mmcblkNrpmb nodes are not matched. The stick's disk is never a candidate.
fast_disks() {
  for n in $(ls /sys/block | grep -E '^(nvme[0-9]+n[0-9]+|mmcblk[0-9]+)$'); do
    [ "$n" = "$STICKDISK" ] && continue
    case $n in mmcblk*) [ "$(cat /sys/block/$n/device/type 2>/dev/null)" = MMC ] || continue;; esac
    echo $n
  done
}
sata_disks() {
  for n in $(ls /sys/block | grep -E '^sd[a-z]+$'); do
    [ "$n" = "$STICKDISK" ] && continue
    is_sata $n && echo $n
  done
}
# SATA disks are only offered when there is no NVMe/eMMC: a laptop with an NVMe and a SATA data disk keeps installing to the NVMe as
# before. INSTALL_DISK=sda in gbos.cfg picks a SATA disk explicitly (also when there are several, or an NVMe is present).
internal_disks() {
  _f=$(fast_disks)
  _s=$(sata_disks)
  # Include all candidate NVMe, eMMC, SATA, and USB block devices with partitioned space
  _all=""
  for _d in $_f $_s; do _all="$_all $_d"; done
  # Also allow STICKDISK if it has other partitions or free space
  if [ -n "$STICKDISK" ] && ! echo "$_all" | grep -qw "$STICKDISK"; then
    _all="$_all $STICKDISK"
  fi
  echo "$_all" | sed 's/^[ \t]*//; s/[ \t]*$//'
}
# eMMC and SATA take a moment to enumerate (driver load, link-up, IDENTIFY).
for i in 1 2 3 4 5 6 7 8 9 10; do mdev -s; [ -n "$(internal_disks)" ] && break; sleep 1; done
set -- $(internal_disks)
[ $# -ge 1 ] || [ -n "$INSTALL_DISK" ] || die "no internal NVMe, eMMC, SATA or storage disk found (block devices: $(ls /sys/block | tr '\n' ' '))"
if [ -n "$INSTALL_DISK" ]; then   # gbos.cfg INSTALL_DISK=mmcblk0 chooses when there is more than one
  case " $(internal_disks) " in *" $INSTALL_DISK "*) set -- $INSTALL_DISK;; *) die "INSTALL_DISK=$INSTALL_DISK is not one of the available disks ($(internal_disks))";; esac
elif [ $# -gt 1 ]; then
  say ""
  say "Available disks for installation:"
  _idx=1
  for _d in $*; do
    _sz=$(( $(cat /sys/block/$_d/size 2>/dev/null || echo 0) * 512 / 1000000000 ))
    _lbl=$(cat /sys/block/$_d/device/model 2>/dev/null || cat /sys/block/$_d/device/name 2>/dev/null || echo "$_d")
    say "  $_idx) /dev/$_d (${_sz} GB - $(echo $_lbl | sed 's/^ *//; s/ *$//'))"
    _idx=$((_idx + 1))
  done
  ask "Choose target disk [1-$#, default: 1]: "
  _sel=${REPLY:-1}
  case "$_sel" in *[!0-9]*) _sel=1;; esac
  if [ "$_sel" -ge 1 ] && [ "$_sel" -le $# ]; then
    set -- $(eval echo \${$_sel})
  else
    set -- $1
  fi
fi
T=$1; TD=/dev/$T
CTRL=/sys/block/$T/device
case $T in
  mmcblk*)
    KIND=eMMC
    MODEL="$(cat $CTRL/name 2>/dev/null | sed 's/ *$//') (eMMC, manufacturer id $(cat $CTRL/manfid 2>/dev/null))"
    SERIAL=$(cat $CTRL/serial 2>/dev/null | sed 's/^ *//; s/ *$//')
    case "$SERIAL" in ''|0|0x0|0x00000000) SERIAL=$(cat $CTRL/cid 2>/dev/null | sed 's/ //g');; esac;;
  sd*)
    KIND=SATA
    case "$(readlink -f /sys/block/$T 2>/dev/null)" in *"/usb"*) KIND=USB;; esac
    MODEL="$(cat $CTRL/vendor 2>/dev/null | sed 's/ *$//') $(cat $CTRL/model 2>/dev/null | sed 's/ *$//')"
    # Try SCSI page 0x80 (SATA), then WWID, then parent USB device serial, then lsblk/udevadm, then disk PTUUID
    SERIAL=$(tail -c +5 $CTRL/vpd_pg80 2>/dev/null | tr -d '\000' | tr -c '[:print:]' ' ' | sed 's/^ *//; s/ *$//')
    if [ -z "$SERIAL" ]; then
      WWID=$(cat $CTRL/wwid 2>/dev/null | sed 's/^ *//; s/ *$//')
      case "$WWID" in
        t10.ATA*)
          _r=$(printf '%s' "${WWID#t10.ATA}" | sed 's/^ *//; s/ *$//')
          SERIAL=$(printf '%s' "$_r" | awk '{print $NF}')
          MODEL="ATA $(printf '%s' "$_r" | sed 's/ *[^ ]*$//')"
          ;;
        *) SERIAL=$WWID;;
      esac
    fi
    # If still empty (USB flash drive or bridge), check parent USB device serial:
    if [ -z "$SERIAL" ]; then
      for _sfile in "$CTRL/../../serial" "$CTRL/../../../serial" "$CTRL/../../../../serial"; do
        if [ -f "$_sfile" ]; then
          SERIAL=$(cat "$_sfile" 2>/dev/null | sed 's/^ *//; s/ *$//')
          [ -n "$SERIAL" ] && break
        fi
      done
    fi
    # If still empty, check disk partition table UUID:
    if [ -z "$SERIAL" ]; then
      SERIAL=$(tool blkid -s PTUUID -o value /dev/$T 2>/dev/null || true)
    fi
    [ -n "$SERIAL" ] || SERIAL=$(cat /sys/block/$T/device/uevent 2>/dev/null | grep -i serial | head -1 | cut -d= -f2)
    [ -n "$SERIAL" ] || SERIAL="DISK-$T"
    ;;
  *)
    KIND=NVMe
    MODEL=$(cat $CTRL/model 2>/dev/null | sed 's/ *$//'); SERIAL=$(cat $CTRL/serial 2>/dev/null | sed 's/^ *//; s/ *$//');;
esac
SIZE=$(( $(cat /sys/block/$T/size) * 512 )); GB=$(( SIZE / 1000000000 ))
[ -n "$SERIAL" ] || die "cannot read the serial number of $T"
[ $GB -ge 24 ] || die "$T is only ${GB} GB; need at least 24 GB"

say "=============================================================="
say " Target Disk: $TD ($KIND)"
say "   Model:  $MODEL"
say "   Serial: $SERIAL"
[ $SPEECH = 1 ] && say "   Serial, one character at a time: $(printf '%s' "$SERIAL" | sed 's/./&, /g')"
say "   Size:   ${GB} GB"
say "=============================================================="

CURRENT_PARTS=$(ls /sys/block/$T | grep "^${T}p\?[0-9]")
INSTALL_MODE=clean
free_mb=0
if [ -n "$CURRENT_PARTS" ]; then
  say ""
  say "Current Partitions on $TD:"
  part_sectors=0
  for p in $CURRENT_PARTS; do
    sz_sec=$(cat /sys/block/$T/$p/size 2>/dev/null || echo 0)
    part_sectors=$(( part_sectors + sz_sec ))
    sz_mb=$(( sz_sec / 2048 ))
    if [ $sz_mb -ge 1024 ]; then
      sz_str="$(( sz_mb / 1024 )) GB"
    else
      sz_str="${sz_mb} MB"
    fi
    info=$(tool blkid /dev/$p 2>/dev/null)
    lbl=$(echo "$info" | sed -n 's/.*LABEL="\([^"]*\)".*/\1/p')
    fst=$(echo "$info" | sed -n 's/.*TYPE="\([^"]*\)".*/\1/p')
    extra=""
    [ -n "$fst" ] && extra="[$fst]"
    [ -n "$lbl" ] && extra="$extra \"$lbl\""
    say "  • /dev/$p : $sz_str $extra"
  done

  # Calculate unallocated free space
  tot_sec=$(cat /sys/block/$T/size 2>/dev/null || echo 0)
  free_sec=$(( tot_sec - part_sectors ))
  if [ $free_sec -gt 0 ]; then
    free_mb=$(( free_sec / 2048 ))
    if [ $free_mb -ge 1024 ]; then
      free_str="$(( free_mb / 1024 )) GB"
    else
      free_str="${free_mb} MB"
    fi
    say ""
    say "  • [Unallocated Free Space]: about $free_str (Ready for gbOS86)"
  fi
  say "--------------------------------------------------------------"
  say ""
  say "Choose Installation Mode:"
  say "  1) Dual-Boot (Recommended): Keep existing OS; install into free space"
  say "  2) Full clean install: ERASE ENTIRE DISK (Windows, Linux, all partitions)"
  say "  3) Start Live Desktop (Test gbOS86 in RAM without saving)"
  say "  anything else: Cancel and exit"
  say ""
  # GBOS_INSTALL_MODE=dualboot|clean in gbos.cfg answers this question (unattended and QEMU tests); the serial is asked either way.
  case "$GBOS_INSTALL_MODE" in dualboot|clean) REPLY=$GBOS_INSTALL_MODE; say "(mode taken from gbos.cfg: $REPLY)";; *) ask "choice [1/2/3]> ";; esac
  case "$REPLY" in
    1|dualboot|dual-boot) INSTALL_MODE=dualboot;;
    2|clean|erase) INSTALL_MODE=clean;;
    3|live)
      say ""
      say "Configuring one-time Live Desktop boot..."
      sed -i 's/^MODE=.*/MODE=live/' $G/gbos.cfg 2>/dev/null || true
      sync
      say "Rebooting into gbOS86 Live Desktop..."
      sleep 2
      fat_off reboot
      ;;
    *) halt_here "Cancelled. Nothing was written to $TD.";;
  esac
fi

if [ "$INSTALL_MODE" = clean ]; then
  if [ "$T" = "$STICKDISK" ]; then
    halt_here "Cannot clean-erase the installer media ($TD). To install gbOS86 onto this drive, choose option 1 (Dual-Boot) to install into free space."
  fi
  say ""
  say "EVERYTHING ON THIS DISK WILL BE ERASED (Windows, files, all partitions)."
  say "To continue, type the serial number exactly as shown. Anything else cancels."
  CONFIRM=$(sed -n 's/.*gbos_install_confirm=\([^ ]*\).*/\1/p' /proc/cmdline)
  if [ -n "$CONFIRM" ]; then
    REPLY=$CONFIRM; say "(serial taken from the kernel command line: $REPLY)"
  else
    ask "serial> "
  fi
  [ "$REPLY" = "$SERIAL" ] || halt_here "Cancelled. Nothing was written to $TD."

  # Keep the old install's recent logs (best effort) before they're erased.
  if [ -n "$NSYS" ] && mkdir -p /mnt/oldsys && mount -t vfat -o ro $NSYS /mnt/oldsys 2>/dev/null; then
    mkdir -p $L/nvme-logs
    for b in $(ls /mnt/oldsys/gbos/logs 2>/dev/null | sort -t- -k2 -n | tail -3); do cp -r /mnt/oldsys/gbos/logs/$b $L/nvme-logs/ 2>/dev/null; done
    say "Saved the old install's logs to gbos/logs/boot-$N/nvme-logs on the stick."
    umount /mnt/oldsys
  fi

  say ""
  say "Erasing and partitioning $TD ..."
  for p in $(ls /sys/block/$T | grep "^${T}p\?[0-9]"); do umount /dev/$p 2>/dev/null; done
  # Clear old signatures at both ends (the backup GPT lives at the end).
  dd if=/dev/zero of=$TD bs=1M count=16 conv=fsync 2>/dev/null
  dd if=/dev/zero of=$TD bs=1M count=16 seek=$(( SIZE / 1048576 - 16 )) conv=fsync 2>/dev/null
  tool sfdisk --wipe always --wipe-partitions always $TD >> $L/install.log 2>&1 <<EOF || die "sfdisk failed"
label: gpt
size=512MiB, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="GBOS_EFI"
size=12GiB, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, name="GBOSSYS"
size=64MiB, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="GBOS_META"
type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="GBOS_DATA"
EOF
  blockdev --rereadpt $TD 2>/dev/null; sleep 2; mdev -s
  case $T in *[0-9]) P=${TD}p;; *) P=$TD;; esac   # nvme0n1p1, mmcblk0p1, sda1
  for i in 1 2 3 4; do [ -b $P$i ] || { sleep 2; mdev -s; }; [ -b $P$i ] || die "partition $P$i did not appear"; done
  tool sfdisk -l $TD >> $L/install.log 2>&1

  say "Formatting ..."
  tool mkfs.fat -F 32 -n GBOS_EFI ${P}1 >> $L/install.log 2>&1 || die "mkfs GBOS_EFI failed"
  tool mkfs.fat -F 32 -n GBOSSYS ${P}2 >> $L/install.log 2>&1 || die "mkfs GBOSSYS failed"
  NODISCARD=; [ -n "$CONFIRM" ] && NODISCARD="-E nodiscard"
  tool mke2fs -F -q -t ext4 $NODISCARD -L GBOS_META ${P}3 >> $L/install.log 2>&1 || die "mkfs GBOS_META failed"
  tool mke2fs -F -q -t ext4 $NODISCARD -L GBOS_DATA -m 0 -O verity ${P}4 >> $L/install.log 2>&1 || die "mkfs GBOS_DATA failed"
  tool e2fsck -fn ${P}3 >> $L/install.log 2>&1 || die "fsck GBOS_META failed"
  tool e2fsck -fn ${P}4 >> $L/install.log 2>&1 || die "fsck GBOS_DATA failed"
  TARGET_EFI=${P}1
  TARGET_SYS=${P}2
else
  # Dual-boot: add GBOSSYS + GBOS_DATA in the disk's free space and put the kernel in the existing EFI system partition under EFI/gbos86/.
  # Nothing that exists is erased, reformatted or overwritten; everything is checked BEFORE the first write.
  say ""
  say "Dual-boot on $TD (existing partitions are kept) ..."
  [ -z "$(installed_part GBOSSYS)$(installed_part GBOS_DATA)" ] \
    || die "a gbOS86 install already exists on this machine: choose Update (keeps your data) or a full clean install, never a second dual-boot"
  tool sfdisk -d $TD 2>/dev/null | grep -q '^label: gpt' || die "dual-boot needs a GPT disk; $TD is not"
  # The EFI system partition: GPT type first (Windows labels it "SYSTEM", "ESP", "EFI" or nothing), the usual labels as a fallback, on this
  # disk only: the stick's own is labelled EFI too.
  TARGET_EFI=$(tool sfdisk -d $TD 2>/dev/null | awk 'toupper($0) ~ /TYPE=C12A7328-F81F-11D2-BA4B-00A0C93EC93B/ {print $1; exit}')
  for _l in EFI SYSTEM ESP SYSTEM_DRV; do
    for _p in $(parts_labelled $_l); do [ -z "$TARGET_EFI" ] && [ "$(gp_disk $_p)" = "$TD" ] && TARGET_EFI=$_p; done
  done
  [ -n "$TARGET_EFI" ] && [ -b "$TARGET_EFI" ] || die "no EFI system partition found on $TD"
  mkdir -p /mnt/nefi
  mount -t vfat -o ro $TARGET_EFI /mnt/nefi || die "cannot mount the EFI system partition $TARGET_EFI"
  efi_free_kb=$(df -k /mnt/nefi | awk 'NR==2{print $4}'); umount /mnt/nefi
  [ "${efi_free_kb:-0}" -ge 45000 ] || die "the EFI system partition $TARGET_EFI has only $(( ${efi_free_kb:-0} / 1024 )) MB free; the kernel needs 40 MB"
  [ $free_mb -ge 21000 ] || die "only about $(( free_mb / 1024 )) GB of unallocated space on $TD; dual-boot needs 21 GB (12 GB system + 8 GB data at least). Shrink a partition in Windows/Linux first."

  say "This will add two partitions in the unallocated space (about $(( free_mb / 1024 )) GB): GBOSSYS (12 GiB) and GBOS_DATA (the rest)."
  say "Nothing existing is erased or reformatted. The kernel goes to $TARGET_EFI as EFI/gbos86/BOOTX64.EFI (no other file there is touched)."
  say "To continue, type the serial number ($SERIAL) or 'yes' to proceed. Anything else cancels."
  CONFIRM=$(sed -n 's/.*gbos_install_confirm=\([^ ]*\).*/\1/p' /proc/cmdline)
  if [ -n "$CONFIRM" ]; then
    REPLY=$CONFIRM; say "(confirmation taken from the kernel command line: $REPLY)"
  else
    ask "confirm> "
  fi
  case "$REPLY" in "$SERIAL"|[yY]|[yY][eE][sS]) ;; *) halt_here "Cancelled. Nothing was written to $TD.";; esac

  tool sfdisk --force --no-reread --append $TD >> $L/install.log 2>&1 <<EOF || die "sfdisk failed to add the partitions (see install.log); the disk's existing partitions were not changed"
size=12GiB, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, name="GBOSSYS"
type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="GBOS_DATA"
EOF
  tool partx -u $TD 2>/dev/null || partprobe $TD 2>/dev/null || blockdev --rereadpt $TD 2>/dev/null || true
  sleep 2; mdev -s
  for i in 1 2 3 4 5 6 7 8 9 10; do
    # The new partitions have no filesystem yet, so look them up by GPT name.
    PT=$(tool sfdisk -d $TD 2>/dev/null)
    TARGET_SYS=$(echo "$PT" | awk '/name="GBOSSYS"/ {print $1; exit}'); TARGET_DATA=$(echo "$PT" | awk '/name="GBOS_DATA"/ {print $1; exit}')
    # Ensure block device nodes exist
    for _tgt in "$TARGET_SYS" "$TARGET_DATA"; do
      [ -n "$_tgt" ] || continue
      _pname="${_tgt##*/}"
      if [ ! -b "$_tgt" ] && [ -f "/sys/block/$T/$_pname/dev" ]; then
        _mm=$(cat "/sys/block/$T/$_pname/dev" 2>/dev/null)
        [ -n "$_mm" ] && mknod "$_tgt" b ${_mm%:*} ${_mm#*:} 2>/dev/null || true
      fi
    done
    [ -b "$TARGET_SYS" ] && [ -b "$TARGET_DATA" ] && break
    tool partx -u $TD 2>/dev/null || partprobe $TD 2>/dev/null || true
    sleep 2; mdev -s
  done
  [ -n "$TARGET_SYS" ] && [ -b "$TARGET_SYS" ] || die "GBOSSYS partition did not appear on $TD"
  [ -n "$TARGET_DATA" ] && [ -b "$TARGET_DATA" ] || die "GBOS_DATA partition did not appear on $TD"

  say "Formatting the new partitions GBOSSYS ($TARGET_SYS) and GBOS_DATA ($TARGET_DATA) ..."
  tool mkfs.fat -F 32 -n GBOSSYS $TARGET_SYS >> $L/install.log 2>&1 || die "mkfs GBOSSYS failed"
  NODISCARD=; [ -n "$CONFIRM" ] && NODISCARD="-E nodiscard"   # QEMU tests only (see the clean install)
  tool mke2fs -F -q -t ext4 $NODISCARD -L GBOS_DATA -m 0 -O verity $TARGET_DATA >> $L/install.log 2>&1 || die "mkfs GBOS_DATA failed"
  tool e2fsck -fn $TARGET_DATA >> $L/install.log 2>&1 || die "fsck GBOS_DATA failed"
fi

# Copy, then check every file against the source after dropping the page cache.
mkdir -p /mnt/nefi /mnt/nsys
mount -t vfat $TARGET_EFI /mnt/nefi || die "mount EFI failed"
mount -t vfat -o noatime $TARGET_SYS /mnt/nsys || die "mount GBOSSYS failed"
mkdir -p /mnt/nsys/gbos/logs
[ "$INSTALL_MODE" = dualboot ] || mkdir -p /mnt/nefi/EFI/BOOT

# If physical GBOS_META is absent (dualboot), create loopback metadata.img inside GBOSSYS
if [ -z "$(installed_part GBOS_META)" ] && [ ! -f /mnt/nsys/gbos/metadata.img ]; then
  say "Creating loopback metadata.img (64 MB ext4) inside GBOSSYS..."
  dd if=/dev/zero of=/mnt/nsys/gbos/metadata.img bs=1M count=64 2>/dev/null
  tool mke2fs -F -q -t ext4 -L GBOS_META /mnt/nsys/gbos/metadata.img >> $L/install.log 2>&1
fi

copy_large_file() {
  _src="$1"; _dst="$2"; _label="$3"
  _tot=$(stat -c %s "$_src" 2>/dev/null || echo 0)
  _tot_mb=$(( _tot / 1048576 ))
  [ $_tot_mb -eq 0 ] && _tot_mb=1
  dd if="$_src" of="$_dst" bs=4M conv=fsync 2>/dev/null &
  _pid=$!
  _lastq=
  while kill -0 $_pid 2>/dev/null; do
    _cur=$(stat -c %s "$_dst" 2>/dev/null || echo 0)
    _pct=$(( _cur * 100 / _tot ))
    _cur_mb=$(( _cur / 1048576 ))
    if [ $SPEECH = 1 ]; then   # screen reader: one short line per 10 percent instead of a redrawn bar
      [ "$((_pct / 10))" != "$_lastq" ] && { _lastq=$((_pct / 10)); echo "  $_label: $((_lastq * 10)) percent" > $TTY; }
      sleep 1; continue
    fi
    _bars=$(( _pct / 4 ))
    _spaces=$(( 25 - _bars ))
    _pbar=""
    _i=0; while [ $_i -lt $_bars ]; do _pbar="${_pbar}="; _i=$((_i+1)); done
    [ $_bars -lt 25 ] && _pbar="${_pbar}>" && _spaces=$((_spaces - 1))
    _i=0; while [ $_i -lt $_spaces ]; do _pbar="${_pbar} "; _i=$((_i+1)); done
    printf "\r  %s: [%s] %3d%% (%d/%d MB)" "$_label" "$_pbar" "$_pct" "$_cur_mb" "$_tot_mb" > $TTY
    sleep 1
  done
  wait $_pid || die "copy $_label failed"
  if [ $SPEECH = 1 ]; then echo "  $_label: done" > $TTY
  else printf "\r  %s: [=========================] 100%% (%d/%d MB) - OK\n" "$_label" "$_tot_mb" "$_tot_mb" > $TTY; fi
  echo "$_label: copied successfully" >> $L/install.log
}

say "Copying the kernel ..."
if [ "$INSTALL_MODE" = dualboot ]; then
  mkdir -p /mnt/nefi/EFI/gbos86
  cp $KERNEL /mnt/nefi/EFI/gbos86/BOOTX64.EFI || die "copy BOOTX64.EFI failed"
  for _w in Setup-Boot-Menu.bat Restart-to-gbOS86.bat Install-rEFInd-Theme.bat; do [ -f "$G/$_w" ] && cp "$G/$_w" /mnt/nefi/EFI/gbos86/ 2>/dev/null || true; done
  [ -d "$G/refind" ] && cp -r "$G/refind" /mnt/nefi/EFI/gbos86/ 2>/dev/null || true
fi
# The fallback path EFI/BOOT/BOOTX64.EFI belongs to the machine's other OS on a shared EFI partition: only a clean install owns it.
if [ "$INSTALL_MODE" = clean ]; then
  if [ $SB = 1 ]; then sb_put /mnt/nefi; else cp $KERNEL /mnt/nefi/EFI/BOOT/BOOTX64.EFI || die "copy BOOTX64.EFI failed"; fi
elif [ $SB = 1 ]; then
  say "Note: a dual-boot install does not support Secure Boot yet. Leave Secure Boot off."
fi

say "Copying system image (super.img) ..."
super_check_stick
copy_large_file "$G/super.img" "/mnt/nsys/gbos/super.img" "System Image"

say "Copying system configuration and scripts ..."
for f in $FILES; do
  [ "$f" = "super.img" ] && continue
  cp $G/$f /mnt/nsys/gbos/$f || die "copy $f failed"
done

say "Copying hardware drivers and firmware ..."
_tot_kb=$(du -sk $G/firmware $G/modules $G/ksu $G/patched $G/installer $G/kmod $G/audio $G/surface 2>/dev/null | awk '{s+=$1} END {print s}')
[ -z "$_tot_kb" ] || [ "$_tot_kb" -le 0 ] && _tot_kb=1
_tot_mb=$(( _tot_kb / 1024 ))
[ $_tot_mb -le 0 ] && _tot_mb=1

_start_used=$(df -k /mnt/nsys 2>/dev/null | awk 'NR>1 {print $3}')
[ -z "$_start_used" ] && _start_used=0

( (cd "$G" && tar -cf - $DIRS) | (cd /mnt/nsys/gbos && tar -xf -) ) &
_pid=$!
_lastq=
while kill -0 $_pid 2>/dev/null; do
  _cur_used=$(df -k /mnt/nsys 2>/dev/null | awk 'NR>1 {print $3}')
  _copied_kb=$(( _cur_used - _start_used ))
  [ $_copied_kb -lt 0 ] && _copied_kb=0
  _cur_mb=$(( _copied_kb / 1024 ))
  [ $_cur_mb -gt $_tot_mb ] && _cur_mb=$_tot_mb
  _pct=$(( _cur_mb * 100 / _tot_mb ))
  if [ $SPEECH = 1 ]; then
    [ "$((_pct / 10))" != "$_lastq" ] && { _lastq=$((_pct / 10)); echo "  Drivers: $((_lastq * 10)) percent" > $TTY; }
    sleep 1; continue
  fi
  _bars=$(( _pct / 4 ))
  _spaces=$(( 25 - _bars ))
  _pbar=""
  _i=0; while [ $_i -lt $_bars ]; do _pbar="${_pbar}="; _i=$((_i+1)); done
  [ $_bars -lt 25 ] && _pbar="${_pbar}>" && _spaces=$((_spaces - 1))
  _i=0; while [ $_i -lt $_spaces ]; do _pbar="${_pbar} "; _i=$((_i+1)); done
  printf "\r  Drivers: [%s] %3d%% (%d/%d MB)" "$_pbar" "$_pct" "$_cur_mb" "$_tot_mb" > $TTY
  sleep 1
done
wait $_pid || {
  say "Fallback to copying directory by directory..."
  for d in $DIRS; do cp -r "$G/$d" /mnt/nsys/gbos/ || die "copy $d/ failed"; done
}
if [ $SPEECH = 1 ]; then echo "  Drivers: done" > $TTY
else printf "\r  Drivers: [=========================] 100%% (%d/%d MB) - OK\n" "$_tot_mb" "$_tot_mb" > $TTY; fi
echo "Drivers: copied successfully" >> $L/install.log

cp /gbos/busybox /mnt/nsys/busybox 2>/dev/null
# The installed system boots normally and can't re-run the installer.
write_installed_cfg
sync; echo 3 > /proc/sys/vm/drop_caches

say "Verifying installation integrity ..."
if [ "$INSTALL_MODE" = dualboot ]; then check $KERNEL /mnt/nefi/EFI/gbos86/BOOTX64.EFI
elif [ $SB = 1 ]; then sb_check /mnt/nefi
else check $KERNEL /mnt/nefi/EFI/BOOT/BOOTX64.EFI; fi
for f in $FILES; do
  if [ "$f" = "super.img" ]; then
    _sz_src=$(stat -c %s "$G/super.img" 2>/dev/null || echo 0)
    _sz_dst=$(stat -c %s "/mnt/nsys/gbos/super.img" 2>/dev/null || echo 0)
    [ "$_sz_src" = "$_sz_dst" ] || die "verify failed: super.img size mismatch ($_sz_dst != $_sz_src)"
    cmp -n 33554432 "$G/super.img" "/mnt/nsys/gbos/super.img" || die "verify failed: super.img header"
    # A stick image that matched its manifest is compared in full, so the copy is known to be the listed image too.
    if [ $SUPER_OK = 1 ]; then check "$G/super.img" "/mnt/nsys/gbos/super.img"; else echo "ok super.img" >> $L/install.log; fi
  else
    check $G/$f /mnt/nsys/gbos/$f
  fi
done

for d in $DIRS; do
  _cnt_src=$(find "$G/$d" -type f | wc -l)
  _cnt_dst=$(find "/mnt/nsys/gbos/$d" -type f | wc -l)
  [ "$_cnt_src" = "$_cnt_dst" ] || die "verify failed: $d file count mismatch"
  echo "ok $d ($_cnt_dst files)" >> $L/install.log
done
m1_finish
say "Verification passed!"

# Register Googlebook OS in motherboard UEFI NVRAM if efivarfs is supported
if [ -d /sys/firmware/efi ]; then
  mkdir -p /sys/firmware/efi/efivars 2>/dev/null || true
  modprobe -q efivarfs 2>/dev/null || true
  mount -t efivarfs efivarfs /sys/firmware/efi/efivars 2>/dev/null || true
  if [ -f "$I/bin/efibootmgr" ] && grep -q efivarfs /proc/mounts 2>/dev/null; then
    _efi_disk=$(echo "$TARGET_EFI" | sed -E 's/p?[0-9]+$//')
    _efi_part=$(echo "$TARGET_EFI" | grep -o '[0-9]*$')
    _loader='\EFI\gbos86\BOOTX64.EFI'
    [ "$INSTALL_MODE" = clean ] && _loader='\EFI\BOOT\BOOTX64.EFI'
    say "Registering 'Googlebook OS (gbOS86)' in motherboard UEFI NVRAM..."
    tool efibootmgr -c -d "$_efi_disk" -p "$_efi_part" -L "Googlebook OS (gbOS86)" -l "$_loader" >> $L/install.log 2>&1 || true
  else
    echo "efivarfs not supported by kernel; skipping NVRAM registration (GRUB handles dual boot)" >> $L/install.log 2>/dev/null || true
  fi
fi

# Add dual-boot menuentry to any Linux partition with GRUB found on the target disk
if [ "$INSTALL_MODE" = dualboot ]; then
  _esp_uuid=$(tool blkid $TARGET_EFI 2>/dev/null | sed -n 's/.*UUID="\([^"]*\)".*/\1/p')
  [ -z "$_esp_uuid" ] && _esp_uuid=$(tool blkid -s UUID -o value $TARGET_EFI 2>/dev/null || true)
  if [ -z "$_esp_uuid" ]; then
    for _u in $(ls /dev/disk/by-uuid 2>/dev/null); do
      if [ "$(readlink -f /dev/disk/by-uuid/$_u 2>/dev/null)" = "$TARGET_EFI" ]; then
        _esp_uuid="$_u"; break
      fi
    done
  fi
  for _p in $(ls /sys/block/$T | grep "^${T}p\?[0-9]"); do
    case "/dev/$_p" in "$TARGET_SYS"|"$TARGET_DATA"|"$TARGET_EFI") continue;; esac
    _mroot=$(mktemp -d)
    if mount /dev/$_p "$_mroot" 2>/dev/null || mount -t ext4 /dev/$_p "$_mroot" 2>/dev/null; then
      _grub_entry="
# Googlebook OS (gbOS86) Persistent
menuentry \"Googlebook OS (gbOS86)\" --class android --class os {
    insmod part_gpt
    insmod fat
    search --no-floppy --fs-uuid --set=root $_esp_uuid
    linux /EFI/gbos86/BOOTX64.EFI ibt=off i8042.nopnp androidboot.setupwizard.mode=DISABLED usbcore.autosuspend=-1
}"
      _added=0
      _custom_sourced=0
      # 1. Prefer custom.cfg if grub.cfg sources it (standard on Ubuntu/Debian via 41_custom)
      # This prevents duplicate entries while keeping the entry persistent across update-grub.
      for _gdir in "$_mroot/boot/grub" "$_mroot/boot/grub2" "$_mroot/grub" "$_mroot/grub2"; do
        if [ -d "$_gdir" ] && [ -f "$_gdir/grub.cfg" ]; then
          if grep -q "custom\.cfg" "$_gdir/grub.cfg" 2>/dev/null; then
            _custom_sourced=1
            if ! grep -q "Googlebook OS (gbOS86)" "$_gdir/custom.cfg" 2>/dev/null; then
              printf "%s\n" "$_grub_entry" >> "$_gdir/custom.cfg"
              _added=1
            fi
          fi
        fi
      done
      # 2. Fallback for distros where grub.cfg does not source custom.cfg
      if [ $_custom_sourced -eq 0 ]; then
        if [ -f "$_mroot/etc/grub.d/40_custom" ]; then
          if ! grep -q "Googlebook OS (gbOS86)" "$_mroot/etc/grub.d/40_custom" 2>/dev/null; then
            printf "%s\n" "$_grub_entry" >> "$_mroot/etc/grub.d/40_custom"
            _added=1
          fi
        fi
        for _gdir in "$_mroot/boot/grub" "$_mroot/boot/grub2" "$_mroot/grub" "$_mroot/grub2"; do
          if [ -d "$_gdir" ] && [ -f "$_gdir/grub.cfg" ]; then
            if ! grep -q "Googlebook OS (gbOS86)" "$_gdir/grub.cfg" 2>/dev/null; then
              printf "%s\n" "$_grub_entry" >> "$_gdir/grub.cfg"
              _added=1
            fi
          fi
        done
      fi
      if [ $_added = 1 ]; then
        say "Added gbOS86 dual-boot menu entry to GRUB on /dev/$_p."
      fi
      sync
      umount "$_mroot" 2>/dev/null || true
      rmdir "$_mroot" 2>/dev/null || true
    else
      rmdir "$_mroot" 2>/dev/null || true
    fi
  done
fi

umount /mnt/nefi /mnt/nsys /mnt/stickefi 2>/dev/null || true; sync

say ""
say "=============================================================="
if [ "$INSTALL_MODE" = dualboot ]; then
  say " gbOS86 is successfully installed on $TD alongside existing OS!"
  say " You can now boot 'Googlebook OS (gbOS86)' from GRUB or UEFI (F12)."
else
  say " gbOS86 is successfully installed on $TD!"
  say " Press your boot key (F12 / F9 / Esc) at the logo to select gbOS86."
fi
say "=============================================================="
log "install: complete"; sync
say ""
say "What would you like to do next?"
say "  1) Reboot into gbOS86 now [Default in 30 seconds]"
say "  2) Power off system"
say ""
# Flush any stale keystrokes (e.g. Enter pressed in previous confirmation)
while read -t 1 -r _junk < $TTY 2>/dev/null; do :; done
printf 'Choose [1/2, default: 1]: ' > $TTY
REPLY=
read -t 30 -r REPLY < $TTY 2>/dev/null || REPLY=1
[ -z "$REPLY" ] && REPLY=1
echo "choice: $REPLY" >> $L/install.log
case "$REPLY" in
  2|poweroff|off)
    say "Powering off..."
    sync; sleep 1
    fat_off poweroff
    ;;
  *)
    say "Rebooting into gbOS86..."
    sync; sleep 2
    fat_off reboot
    ;;
esac
