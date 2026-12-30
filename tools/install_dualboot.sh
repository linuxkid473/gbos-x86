#!/bin/sh
# tools/install_dualboot.sh: Automated, Non-Destructive Persistent Dual-Boot Installer for gbOS86
# Installs gbOS86 on a target disk alongside existing Windows and Linux (Ubuntu) installations.
# Usage: sudo tools/install_dualboot.sh --target /dev/sdX [options]

set -e

ROOT=$(cd "$(dirname "$0")/.." && pwd)
U=$ROOT/usb
TARGET_DISK=""
EFI_PART=""
SYS_SIZE="12G"
META_SIZE="64M"
DATA_SIZE="64G"
REFORMAT=0
DRY_RUN=0
SKIP_DOWNLOAD=0
AUTO_TAILOR=0

ALLOW_INTERNAL=0
ALLOW_ROOT=0

say() { printf '\n== %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
Usage: sudo $0 --target <disk> [options]

Options:
  --target <disk>        Target disk device (e.g. /dev/sda, /dev/sdb). REQUIRED.
  --efi-part <part>      EFI partition to use (default: auto-detected, e.g. /dev/sda2).
  --sys-size <size>      Size of GBOSSYS partition (default: 12G).
  --meta-size <size>     Size of GBOS_META partition (default: 64M).
  --data-size <size>     Size of GBOS_DATA partition (default: 64G).
  --reformat             Re-format existing gbOS86 partitions.
  --allow-internal       Allow targeting internal NVMe drives (/dev/nvme*).
  --allow-root           Allow targeting the disk holding the active root filesystem.
  --dry-run              Simulate operations without writing changes.
  -h, --help             Show this help message.

Example:
  sudo $0 --target /dev/sda
EOF
  exit "${1:-1}"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --target) TARGET_DISK="$2"; shift 2;;
    --efi-part) EFI_PART="$2"; shift 2;;
    --sys-size) SYS_SIZE="$2"; shift 2;;
    --meta-size) META_SIZE="$2"; shift 2;;
    --data-size) DATA_SIZE="$2"; shift 2;;
    --reformat) REFORMAT=1; shift;;
    --allow-internal) ALLOW_INTERNAL=1; shift;;
    --allow-root) ALLOW_ROOT=1; shift;;
    --dry-run) DRY_RUN=1; shift;;
    -a|--auto|--host) AUTO_TAILOR=1; shift;;
    -h|--help) usage 0;;
    *) die "Unknown argument: $1";;
  esac
done

for _v in SYS_SIZE META_SIZE DATA_SIZE; do
  eval "_x=\$$_v"
  case "$_x" in *[!0-9]*) ;; *) eval "$_v=${_x}G";; esac   # a bare number is GiB: sgdisk reads "+64" as 64 sectors
done
[ -n "$TARGET_DISK" ] || usage 1
[ -b "$TARGET_DISK" ] || die "$TARGET_DISK is not a valid block device."

# Root privileges check
if [ "$(id -u)" -ne 0 ]; then
  die "This script requires root privileges. Please run with sudo."
fi

# Safety guard 1: Check if target disk holds the running root filesystem
ROOT_DEV=$(findmnt -n -o SOURCE / 2>/dev/null || true)
if [ -n "$ROOT_DEV" ] && echo "$ROOT_DEV" | grep -q "${TARGET_DISK##*/}"; then
  if [ $ALLOW_ROOT -eq 0 ]; then
    die "$TARGET_DISK holds your active host root filesystem ($ROOT_DEV). To prevent accidents, pass --allow-root if you intentionally wish to partition free space on this drive."
  fi
fi

# Safety guard 2: an internal disk (NVMe or fixed SATA, often Windows) needs --allow-internal. Removable and USB disks do not.
_d=${TARGET_DISK##*/}
if [ "$(cat /sys/block/$_d/removable 2>/dev/null)" != 1 ] && ! readlink -f "/sys/block/$_d" 2>/dev/null | grep -q '/usb[0-9]'; then
  if [ $ALLOW_INTERNAL -eq 0 ]; then
    die "$TARGET_DISK is an internal disk. To protect internal Windows/Linux drives, pass --allow-internal to confirm."
  fi
fi

say "Target disk: $TARGET_DISK"

case "$TARGET_DISK" in
  *[0-9]) P_PREFIX="${TARGET_DISK}p";;
  *) P_PREFIX="${TARGET_DISK}";;
esac

# The partition table as sgdisk prints it: "Number Start End Size(2 fields) Code Name". Read from the disk itself, so it works without
# udev (WSL, containers: lsblk then shows no LABEL/PARTLABEL/PARTTYPE) and on partitions that have no filesystem yet.
gpt_table() { command -v sgdisk >/dev/null 2>&1 && sgdisk -p "$TARGET_DISK" 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && NF >= 7'; }
gpt_numbers() { gpt_table | awk '{printf "%s ", $1}'; }
# gpt_part NAME [NUMBERS]: the partition with this GPT name (sgdisk -c), skipping the partition numbers in NUMBERS
gpt_part() {
  gpt_table | awk -v n="$1" -v skip=" ${2:-} " '{ name = $7; for (i = 8; i <= NF; i++) name = name " " $i
    if (name == n && index(skip, " " $1 " ") == 0) { print $1; exit } }' | sed "s|^|$P_PREFIX|"
}
# fs_part LABEL: the partition with this filesystem label, as lsblk (udev) reports it
fs_part() { lsblk -rn -o NAME,LABEL "$TARGET_DISK" 2>/dev/null | awk -v l="$1" '$2 == l {print "/dev/"$1; exit}'; }
# fs_label PART: the filesystem label read from the partition itself (no udev needed), empty without a filesystem
fs_label() { blkid -p -s LABEL -o value "$1" 2>/dev/null || true; }

# Auto-detect EFI partition if not specified
if [ -z "$EFI_PART" ]; then
  for p in $(lsblk -rn -o NAME,PARTTYPE "$TARGET_DISK" 2>/dev/null | awk '$2 ~ /c12a7328-f81f-11d2-ba4b-00a0c93ec93b/i {print $1}'); do
    EFI_PART="/dev/$p"
    break
  done
  if [ -z "$EFI_PART" ]; then
    # The ESP's GPT type code, from the partition table (works without udev)
    _n=$(gpt_table | awk '$6 == "EF00" {print $1; exit}')
    [ -n "$_n" ] && EFI_PART=$P_PREFIX$_n
  fi
  if [ -z "$EFI_PART" ]; then
    # Fallback to partition 1 or 2 if labeled EFI / SYSTEM (SYSTEM_DRV: Lenovo)
    for p in $(lsblk -rn -o NAME,LABEL "$TARGET_DISK" 2>/dev/null | awk '$2 ~ /^(EFI|SYSTEM|SYSTEM_DRV|ESP|GBOS_EFI)$/i {print $1}'); do
      EFI_PART="/dev/$p"
      break
    done
  fi
fi

[ -n "$EFI_PART" ] && [ -b "$EFI_PART" ] || die "Could not identify EFI partition on $TARGET_DISK. Specify with --efi-part."
say "EFI partition: $EFI_PART"

# Check for existing GBOS partitions: by filesystem label, else by GPT name. The GPT name also finds the partitions an aborted
# first run created but never formatted (issue 145), so a second run formats those instead of adding three more.
SYS_PART=$(fs_part GBOSSYS); [ -n "$SYS_PART" ] || SYS_PART=$(gpt_part GBOSSYS)
META_PART=$(fs_part GBOS_META); [ -n "$META_PART" ] || META_PART=$(gpt_part GBOS_META)
DATA_PART=$(fs_part GBOS_DATA); [ -n "$DATA_PART" ] || DATA_PART=$(gpt_part GBOS_DATA)

if [ -n "$SYS_PART" ] && [ -n "$META_PART" ] && [ -n "$DATA_PART" ]; then
  say "Found existing gbOS86 partitions on $TARGET_DISK:"
  echo "  GBOSSYS:   $SYS_PART"
  echo "  GBOS_META: $META_PART"
  echo "  GBOS_DATA: $DATA_PART"
  ALREADY_PARTITIONED=1
else
  ALREADY_PARTITIONED=0
fi

# Any other filesystem labelled GBOSSYS, on any disk. stage0 boots the first GBOSSYS it finds (findfs), so a second one can start
# a wrong or empty copy and end in the BusyBox shell (issue 145). The only one allowed is the existing GBOSSYS this install keeps
# using. blkid -c /dev/null reads the devices themselves (no cache, no udev).
_keep=; [ $ALREADY_PARTITIONED -eq 1 ] && _keep=$(readlink -f "$SYS_PART" 2>/dev/null)
OTHER_SYS=
for _d in $(blkid -c /dev/null -t LABEL=GBOSSYS -o device 2>/dev/null); do
  [ -n "$_keep" ] && [ "$(readlink -f "$_d" 2>/dev/null)" = "$_keep" ] && continue
  OTHER_SYS="$OTHER_SYS $_d"
done
[ -z "$OTHER_SYS" ] || die "Another filesystem is already labelled GBOSSYS:$OTHER_SYS. gbOS86 boots the first GBOSSYS it finds, so with two
the install may not start (it ends in a BusyBox shell). If it is left from an earlier attempt, delete that partition (GParted, gdisk)
or rename it (fatlabel DEVICE OLDSYS), then run this again. Nothing was written."

if [ $DRY_RUN -eq 1 ]; then
  say "[DRY RUN] Target: $TARGET_DISK (partitions present: $(lsblk -no NAME "$TARGET_DISK" 2>/dev/null | tr '\n' ' '))"
  say "[DRY RUN] Would allocate $SYS_SIZE for GBOSSYS, $META_SIZE for GBOS_META, and $DATA_SIZE for GBOS_DATA into free space."
  exit 0
fi

# Which existing partitions need a filesystem: all with --reformat, otherwise those without the expected one (an aborted run's).
# New partitions are always formatted (the free space may still hold an old filesystem from a deleted install).
needs_mkfs() { [ "$ALREADY_PARTITIONED" -eq 0 ] || [ "$REFORMAT" -eq 1 ] || [ "$(fs_label "$1")" != "$2" ]; }
WRITES=0
if [ $ALREADY_PARTITIONED -eq 0 ] || needs_mkfs "$SYS_PART" GBOSSYS || needs_mkfs "$META_PART" GBOS_META || needs_mkfs "$DATA_PART" GBOS_DATA; then
  WRITES=1
fi

# Nothing has been written yet. Show the disk and make the user type its serial (the same rule as the live USB installer), before any
# partitioning or formatting, --reformat included.
if [ $WRITES -eq 1 ]; then
  [ $ALREADY_PARTITIONED -eq 1 ] || command -v sgdisk >/dev/null 2>&1 || die "sgdisk is required to partition $TARGET_DISK non-destructively."
  say "Disk $TARGET_DISK:"
  lsblk -o NAME,SIZE,FSTYPE,LABEL,PARTTYPENAME "$TARGET_DISK" 2>/dev/null
  DSERIAL=$(lsblk -dno SERIAL "$TARGET_DISK" 2>/dev/null | tr -d ' ')
  [ -n "$DSERIAL" ] || DSERIAL=$(basename "$TARGET_DISK")
  if [ $ALREADY_PARTITIONED -eq 0 ]; then
    echo "This adds GBOSSYS ($SYS_SIZE), GBOS_META ($META_SIZE) and GBOS_DATA ($DATA_SIZE) in the unallocated space, puts the kernel in $EFI_PART"
    echo "as EFI/gbos86/BOOTX64.EFI and, when GRUB is installed on this machine, adds a menu entry to /etc/grub.d/40_custom. No existing partition is changed."
  else
    _f=
    needs_mkfs "$SYS_PART" GBOSSYS && _f="$_f $SYS_PART"
    needs_mkfs "$META_PART" GBOS_META && _f="$_f $META_PART"
    needs_mkfs "$DATA_PART" GBOS_DATA && _f="$_f $DATA_PART"
    echo "This formats the gbOS86 partition(s)$_f (everything on them is erased) and installs gbOS86 there. No other partition is changed."
  fi
  printf 'To continue type the serial number (%s) exactly: ' "$DSERIAL"
  read -r _a
  [ "$_a" = "$DSERIAL" ] || die "Cancelled. Nothing was written to $TARGET_DISK."
fi

# Partition if not already present
if [ $ALREADY_PARTITIONED -eq 0 ]; then
  command -v sgdisk >/dev/null 2>&1 || die "sgdisk is required to partition $TARGET_DISK non-destructively."
  say "Creating gbOS86 partitions non-destructively into unallocated free space..."
  _before=$(gpt_numbers)
  # '0' tells sgdisk to pick the next unused partition number automatically
  sgdisk \
    -n 0:0:+"$SYS_SIZE"  -t 0:0700 -c 0:"GBOSSYS" \
    -n 0:0:+"$META_SIZE" -t 0:8300 -c 0:"GBOS_META" \
    -n 0:0:+"$DATA_SIZE" -t 0:8300 -c 0:"GBOS_DATA" \
    "$TARGET_DISK" || die "sgdisk failed to create partitions. Check if sufficient unallocated free space exists on $TARGET_DISK."
  partprobe "$TARGET_DISK" 2>/dev/null || sleep 2
  command -v udevadm >/dev/null 2>&1 && udevadm settle 2>/dev/null || true

  # The new partitions have no filesystem yet, so they are found by their GPT name (lsblk's LABEL is a filesystem label; issue
  # 145). Partitions that existed before (a leftover of an aborted run with the same name) are skipped.
  SYS_PART=$(gpt_part GBOSSYS "$_before")
  META_PART=$(gpt_part GBOS_META "$_before")
  DATA_PART=$(gpt_part GBOS_DATA "$_before")
  [ -n "$SYS_PART" ] && [ -n "$META_PART" ] && [ -n "$DATA_PART" ] || die "Could not resolve newly created partition device names on $TARGET_DISK"
  for _i in 1 2 3 4 5; do
    [ -b "$SYS_PART" ] && [ -b "$META_PART" ] && [ -b "$DATA_PART" ] && break
    sleep 1
  done
  [ -b "$SYS_PART" ] && [ -b "$META_PART" ] && [ -b "$DATA_PART" ] || die "The new partitions ($SYS_PART $META_PART $DATA_PART) have no device nodes; run partprobe $TARGET_DISK or reboot, then run this again."
fi

# Format partitions (needs_mkfs: see above)
say "gbOS86 partitions: GBOSSYS $SYS_PART, GBOS_META $META_PART, GBOS_DATA $DATA_PART"
if needs_mkfs "$SYS_PART" GBOSSYS; then say "Formatting $SYS_PART (GBOSSYS)..."; mkfs.vfat -F 32 -n GBOSSYS "$SYS_PART"; fi
if needs_mkfs "$META_PART" GBOS_META; then say "Formatting $META_PART (GBOS_META)..."; mkfs.ext4 -F -L GBOS_META "$META_PART"; fi
if needs_mkfs "$DATA_PART" GBOS_DATA; then say "Formatting $DATA_PART (GBOS_DATA)..."; mkfs.ext4 -F -O verity -L GBOS_DATA "$DATA_PART"; fi

# Populate GBOSSYS
MNT_SYS=$(mktemp -d)
trap 'umount "$MNT_SYS" 2>/dev/null; rmdir "$MNT_SYS" 2>/dev/null' EXIT INT TERM
mount "$SYS_PART" "$MNT_SYS"

# Create loopback metadata.img if physical GBOS_META partition is absent
if [ -z "$META_PART" ] && [ ! -f "$MNT_SYS/gbos/metadata.img" ]; then
  say "Creating loopback metadata.img (64 MB ext4) inside GBOSSYS..."
  mkdir -p "$MNT_SYS/gbos"
  dd if=/dev/zero of="$MNT_SYS/gbos/metadata.img" bs=1M count=64 status=none
  mkfs.ext4 -F -q -L GBOS_META "$MNT_SYS/gbos/metadata.img"
fi

say "Copying system files to $SYS_PART (GBOSSYS)..."
mkdir -p "$MNT_SYS/EFI/BOOT" "$MNT_SYS/gbos/logs"
[ -f "$U/out/BOOTX64.EFI" ] && cp "$U/out/BOOTX64.EFI" "$MNT_SYS/EFI/BOOT/BOOTX64.EFI"
[ -f "$ROOT/kernel/out/busybox" ] && cp "$ROOT/kernel/out/busybox" "$MNT_SYS/busybox"

# The same files and folders usb/install.sh copies to an internal disk (tools/test_build_lists.sh keeps them in step).
for f in hook.sh stick_fat.sh optimize.sh aidiag.sh native_zygote.sh early_patch.sh sensor_vendor_overlay.sh sensor_trial_diag.sh \
         tablet_mode.sh hwdetect.sh sensordiag.sh sleepdiag.sh mask_vendor_modules.sh install.sh apex_patch.sh gbos.cfg \
         crossystem bootdisk.img libkm_compat.so system_ext_manifest.xml soft_gk gbos_fp gbos_thermal_hal sysupdate.sh sysupdate.pub report.pub gbos86-updater.apk apps_install.sh phonehub_fix.sh phonehub-tool.jar ror_clear.sh; do
  [ -f "$U/$f" ] && cp "$U/$f" "$MNT_SYS/gbos/$f"
done

for d in firmware patched audio installer kmod modules surface ksu sensors camera thermal display apps ipu6hal ipu7hal; do
  [ -d "$U/$d" ] && { mkdir -p "$MNT_SYS/gbos/$d"; cp -R "$U/$d/." "$MNT_SYS/gbos/$d/"; }
done
if [ -f "$U/localai/localai.apk" ]; then
  cp -R "$U/localai" "$MNT_SYS/gbos/localai"
  rm -f "$MNT_SYS/gbos/localai/gpointer.apk" "$MNT_SYS/gbos/localai/api.conf" "$MNT_SYS/gbos/localai"/*.gguf
fi
# Latitude 7320 sensor sub-HAL built by build.sh (GBOS_SENSOR_PAYLOAD), as tools/make_gbos86_image.sh stages it.
if [ -n "${GBOS_SENSOR_PAYLOAD:-}" ]; then sh "$ROOT/sensors/trogdor/image_payload.sh" stage "$GBOS_SENSOR_PAYLOAD" "$MNT_SYS/gbos"; fi
# Ensure both '+' and non-'+' versions exist on the FAT32 filesystem
for _m in "$MNT_SYS/gbos/modules/lib/modules/"*-gbos-whl+; do
  if [ -d "$_m" ]; then
    _base="${_m%+}"
    [ ! -d "$_base" ] && cp -a "$_m" "$_base" 2>/dev/null || true
  fi
done
for _m in "$MNT_SYS/gbos/modules/lib/modules/"*-gbos-whl; do
  if [ -d "$_m" ]; then
    _plus="${_m}+"
    [ ! -d "$_plus" ] && cp -a "$_m" "$_plus" 2>/dev/null || true
  fi
done

# The system image: build it from lapis/parts (the same call as tools/make_gbos86_image.sh), unless a built one is around
SUPER=""
for s in "$ROOT/dist" "$ROOT/build"; do [ -f "$s/super.img" ] && [ -f "$s/super.layout" ] && { SUPER=$s; break; }; done
if [ -z "$SUPER" ]; then
  P=$ROOT/lapis/parts
  for n in system_a vendor_a product_a system_ext_a system_dlkm_a vendor_dlkm_a; do [ -f "$P/$n.img" ] || die "no system image: $P/$n.img is missing (run ./build.sh first)"; done
  mkdir -p "$ROOT/build"
  say "Building super.img from lapis/parts ..."
  python3 "$U/make_super.py" "$ROOT/build/super.img" "$ROOT/build/super.layout" \
    system_a="$P/system_a.img" vendor_a="$P/vendor_a.img" product_a="$P/product_a.img" \
    system_ext_a="$P/system_ext_a.img" system_dlkm_a="$P/system_dlkm_a.img" vendor_dlkm_a="$P/vendor_dlkm_a.img" || die "make_super.py failed"
  SUPER=$ROOT/build
fi
say "Copying $SUPER/super.img ..."
cp "$SUPER/super.img" "$MNT_SYS/gbos/super.img" && cp "$SUPER/super.layout" "$MNT_SYS/gbos/super.layout" || die "copying super.img failed"

# Ensure MODE=boot in gbos.cfg
sed -i 's/^MODE=.*/MODE=boot/' "$MNT_SYS/gbos/gbos.cfg" 2>/dev/null || true
# Latitude 7320 cameras: build.sh passes GBOS_IPU6_CAMERA_BRIDGE=1 by default (usb/gbos.cfg keeps CAMERA_BRIDGE=0).
if [ "${GBOS_IPU6_CAMERA_BRIDGE:-0}" = 1 ]; then
  if grep -q '^CAMERA_BRIDGE=' "$MNT_SYS/gbos/gbos.cfg"; then sed -i 's/^CAMERA_BRIDGE=.*/CAMERA_BRIDGE=1/' "$MNT_SYS/gbos/gbos.cfg"
  else printf '\nCAMERA_BRIDGE=1\n' >> "$MNT_SYS/gbos/gbos.cfg"; fi
fi

# Open-Source Reimplementation (Alpha), from build.sh --open-source-alpha: "KEY=1 ..." gbos.cfg keys for this install only.
for _kv in ${GBOS_OPEN_ALPHA_CFG:-}; do
  _k=${_kv%%=*}; _v=${_kv#*=}
  case "$_k" in ''|*[!A-Z0-9_]*) die "GBOS_OPEN_ALPHA_CFG: bad key '$_k'";; esac
  case "$_v" in ''|*[!A-Za-z0-9]*) die "GBOS_OPEN_ALPHA_CFG: bad value for $_k";; esac
  if grep -q "^${_k}=" "$MNT_SYS/gbos/gbos.cfg"; then sed -i "s/^${_k}=.*/${_k}=${_v}/" "$MNT_SYS/gbos/gbos.cfg"
  else printf '\n%s=%s\n' "$_k" "$_v" >> "$MNT_SYS/gbos/gbos.cfg"; fi
  say "gbos.cfg: ${_k}=${_v} (Open-Source Reimplementation, Alpha)"
done

# Apply hardware auto-tailoring if enabled
if [ "$AUTO_TAILOR" = 1 ]; then
  if [ -f "$ROOT/tools/detect_hardware.sh" ]; then
    . "$ROOT/tools/detect_hardware.sh"
    detect_host_hardware
    say "Tailoring gbos.cfg for host hardware: $DETECTED_DEVICE_MODEL ..."
    apply_hardware_config "$MNT_SYS/gbos/gbos.cfg"
  fi
fi

# Copy kernel to EFI partition
MNT_EFI=$(mktemp -d)
mount "$EFI_PART" "$MNT_EFI"
mkdir -p "$MNT_EFI/EFI/gbos86"
if [ -f "$U/out/BOOTX64.EFI" ]; then
  cp "$U/out/BOOTX64.EFI" "$MNT_EFI/EFI/gbos86/BOOTX64.EFI"
  say "Installed gbOS86 UEFI kernel to $EFI_PART -> EFI/gbos86/BOOTX64.EFI"
fi
umount "$MNT_EFI" && rmdir "$MNT_EFI"

# Register in motherboard UEFI NVRAM if efibootmgr is available
if command -v efibootmgr >/dev/null 2>&1 && [ -d /sys/firmware/efi/efivars ]; then
  EFI_NUM=$(echo "$EFI_PART" | grep -o '[0-9]*$')
  EFI_DISK=$(echo "$EFI_PART" | sed -E 's/p?[0-9]+$//')
  if ! efibootmgr 2>/dev/null | grep -q "Googlebook OS"; then
    say "Registering 'Googlebook OS' in motherboard UEFI NVRAM..."
    efibootmgr -c -d "$EFI_DISK" -p "$EFI_NUM" -L "Googlebook OS" -l '\EFI\gbos86\BOOTX64.EFI' >/dev/null 2>&1 || true
  fi
fi

# Configure GRUB 40_custom if running on Linux with GRUB
if [ -d /etc/grub.d ] && command -v update-grub >/dev/null 2>&1; then
  SYS_UUID=$(blkid -s UUID -o value "$SYS_PART" 2>/dev/null || true)
  if [ -n "$SYS_UUID" ] && ! grep -q "Googlebook OS" /etc/grub.d/40_custom 2>/dev/null; then
    say "Adding gbOS86 dual-boot menu entry to /etc/grub.d/40_custom..."
    cat <<GRUB_EOF >> /etc/grub.d/40_custom

menuentry "Googlebook OS (gbOS86 persistent)" --class android --class gnu-linux --class os {
    insmod part_gpt
    insmod fat
    search --no-floppy --fs-uuid --set=root $SYS_UUID
    chainloader /EFI/BOOT/BOOTX64.EFI
}
GRUB_EOF
    update-grub || true
  fi
fi

sync
say "gbOS86 persistent dual-boot installation complete!"
echo "Reboot and select gbOS86 from GRUB or your UEFI boot menu (F12)."
