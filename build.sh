#!/bin/sh
# gbOS86: one-command build.
#   ./build.sh                     -> interactive menu (auto-tailored for this device, standard, looper, or dualboot)
#   ./build.sh --auto              -> dist/gbOS86-looper-YYYYMMDD.img (auto-detected host hardware profile, MODE=boot)
#   ./build.sh --standard          -> dist/gbOS86-YYYYMMDD.img (live USB installer, MODE=ask)
#   ./build.sh --looper            -> dist/gbOS86-looper-YYYYMMDD.img (persistent /data, MODE=boot)
#   ./build.sh --looper --data-size 32
#   ./build.sh --dualboot --target /dev/sda -> install directly to disk alongside existing Windows/Linux
#   ./build.sh --dualboot --target /dev/nvme0n1 --efi-part /dev/nvme0n1p5   name the EFI system partition (default: found by its GPT type)
#   ./build.sh -y                 don't ask before downloading (uses standard if not specified)
#   ./build.sh --dry-run           show what would be downloaded and built, change nothing
#   ./build.sh --no-open-source-alpha  leave out the Open-Source Reimplementation of some Google modules (Alpha, ON by default;
#                                  today: the thermal HAL, thermal/). GBOS_OPEN_SOURCE_ALPHA=0 does the same.
#   GBOS_SENSOR_BUILD_INPUTS=... GBOS_SENSOR_BUILD_CLANG=... ./build.sh  (default: build/sensor-hal-inputs/INPUTS if present)
#                                  also build the experimental Latitude 7320 Sensors sub-HAL
#
# What it does (each step is skipped when its result already exists, so re-running is cheap and resumable):
#   1. Google's OS: downloads Google's public Googlebook recovery image (7.7 GB) and extracts only the six partitions
#      gbOS86 needs (about 8 GB, streamed, so the 19 GB disk image inside is never written to disk).
#   2. busybox (Debian busybox-static, ~1 MB) via docker.
#   3. Kernel modules (14 MB), firmware (70 MB), the SwiftShader software Vulkan driver (AMD GPUs; 6 MB) and, once released,
#      the RADV AMD GPU Vulkan driver, built from this repo's sources, from the GitHub release.
#   4. Assembles the flashable image with tools/make_gbos86_image.sh (the kernel, patched libraries and installer
#      tools are already in this repository).
# Needs: macOS or Linux, docker (running), python3, curl, tar, xz, ~35 GB free disk.
set -e
cd "$(dirname "$0")"

YES=0
DRY=0
BUILD_TYPE=""
DATA_GB=64
AUTO_TAILOR=""
# Open-Source Reimplementation of some Google modules (Alpha), on by default: "" = not decided (the menu asks, default yes), 0 = no, 1 = yes.
OPEN_ALPHA=${GBOS_OPEN_SOURCE_ALPHA:-}

# Parse command line options
while [ $# -gt 0 ]; do
  case "$1" in
    -y|--yes) YES=1;;
    --dry-run) DRY=1;;
    --open-source-alpha|--opensource-alpha) OPEN_ALPHA=1;;
    --no-open-source-alpha|--no-opensource-alpha) OPEN_ALPHA=0;;
    -a|--auto|--host) AUTO_TAILOR=1;;
    --no-auto|--generic) AUTO_TAILOR=0;;
    --standard) BUILD_TYPE="standard";;
    --looper|--loopback) BUILD_TYPE="looper";;
    --dualboot|--dual-boot) BUILD_TYPE="dualboot";;
    --target) shift; TARGET_DISK="$1";;
    --target=*) TARGET_DISK="${1#*=}";;
    --allow-internal) EXTRA_FLAGS="$EXTRA_FLAGS --allow-internal";;
    --allow-root) EXTRA_FLAGS="$EXTRA_FLAGS --allow-root";;
    --reformat) EXTRA_FLAGS="$EXTRA_FLAGS --reformat";;
    --efi-part) shift; EFI_PART="$1";;
    --efi-part=*) EFI_PART="${1#*=}";;
    --data-size) shift; DATA_GB="$1";;
    --data-size=*) DATA_GB="${1#*=}";;
    -h|--help) sed -n '2,21p' "$0"; exit 0;;
    *) echo "Unknown option: $1"; exit 1;;
  esac
  shift
done

# Hardware detection helper
if [ -f "tools/detect_hardware.sh" ]; then
  . tools/detect_hardware.sh
  detect_host_hardware
fi

# Pre-flight CPU architecture compatibility check
if [ "${DETECTED_CPU_AVX2:-1}" = 0 ]; then
  printf '\n\033[1;33m[!] WARNING: Host CPU (%s) lacks AVX2 instruction support.\033[0m\n' "${DETECTED_CPU_NAME:-Unknown}"
  printf '    Google userspace (AOSP 15/16 linker64/init) strictly requires AVX2 (Haswell 4th Gen / Skylake 6th Gen+ or AMD Zen).\n'
  printf '    An image built on/for this CPU will trigger SIGILL (exitcode 4) during init boot.\n\n'
fi

# Resolve build type when --auto is passed without explicit type
if [ "$AUTO_TAILOR" = 1 ] && [ -z "$BUILD_TYPE" ]; then
  if [ -n "$TARGET_DISK" ]; then
    BUILD_TYPE="dualboot"
  else
    BUILD_TYPE="looper"
  fi
fi

# Interactive selection if build type is not pre-set via flags
if [ -z "$BUILD_TYPE" ]; then
  if [ $YES = 1 ]; then
    BUILD_TYPE="standard"
    AUTO_TAILOR=0
  else
    printf '\n================ gbOS86 Host Hardware Profile ================\n'
    printf '  Device Model:  %s\n' "${DETECTED_DEVICE_MODEL:-Unknown Device}"
    printf '  CPU:           %s\n' "${DETECTED_CPU_NAME:-Unknown CPU}"
    if [ "$DETECTED_CPU_AVX2" = 1 ]; then
      printf '  CPU Features:  AVX=yes, AVX2=yes (Compatible with gbOS86)\n'
    elif [ "$DETECTED_CPU_AVX" = 1 ]; then
      printf '  CPU Features:  AVX=yes, AVX2=NO [WARNING: AVX2 missing; init will panic]\n'
    else
      printf '  CPU Features:  AVX=NO,  AVX2=NO [WARNING: Legacy CPU; init cannot boot]\n'
    fi
    printf '  GPU:           %s (%s)\n' "${DETECTED_GPU_NAME:-Unknown}" "${DETECTED_GPU_VENDOR:-Unknown}"
    printf '  GPU Config:    GPU_SOFTWARE=%s, GPU_VULKAN=%s, LOAD_I915=%s\n' \
      "${DETECTED_GPU_SW}" "${DETECTED_GPU_VK}" "${DETECTED_LOAD_I915}"
    if [ -n "$DETECTED_RESOLUTION" ]; then
      printf '  Display:       %s (Optimal UI Density: %s DPI)\n' "$DETECTED_RESOLUTION" "$DETECTED_DENSITY"
    else
      printf '  Display:       No active display detected (using default %s DPI)\n' "$DETECTED_DENSITY"
    fi
    if [ -n "$DETECTED_TARGET_DISK" ]; then
      printf '  Storage:       %s (internal disk)\n' "$DETECTED_TARGET_DISK"
    fi
    printf '===============================================================\n'

    echo "  1) Auto-tailored persistent image for this device (MODE=boot) [Default]"
    echo "  2) Auto-tailored dual-boot install onto ${DETECTED_TARGET_DISK:-target disk}"
    echo "  3) Standard generic live USB installer (MODE=ask)"
    echo "  4) Generic loopback persistent image (MODE=boot)"
    echo "  5) Generic dual-boot direct install alongside Windows/Linux"
    printf 'Choose target [1-5, default: 1]: '
    read -r ans
    case "$ans" in
      ""|1|auto|host)
        BUILD_TYPE="looper"
        AUTO_TAILOR=1
        printf 'Enter userdata (/data) size in GB (sparse, expands as needed) [default: 64]: '
        read -r user_sz
        case "$user_sz" in
          ''|*[!0-9]*) [ -n "$user_sz" ] && echo "Invalid number; using default 64 GB." ;;
          *) [ "$user_sz" -gt 0 ] && DATA_GB="$user_sz" ;;
        esac
        ;;
      2|auto-dualboot)
        BUILD_TYPE="dualboot"
        AUTO_TAILOR=1
        if [ -n "$DETECTED_TARGET_DISK" ]; then
          printf 'Target drive device [default: %s]: ' "$DETECTED_TARGET_DISK"
          read -r user_disk
          TARGET_DISK="${user_disk:-$DETECTED_TARGET_DISK}"
        else
          printf 'Enter target drive device (e.g. /dev/sda, /dev/nvme0n1): '
          read -r TARGET_DISK
        fi
        printf 'EFI system partition (e.g. /dev/nvme0n1p5) [default: find it by its GPT type]: '
        read -r EFI_PART
        ;;
      3|standard)
        BUILD_TYPE="standard"
        AUTO_TAILOR=0
        ;;
      4|looper|loopback)
        BUILD_TYPE="looper"
        AUTO_TAILOR=0
        printf 'Enter userdata (/data) size in GB (sparse, expands as needed) [default: 64]: '
        read -r user_sz
        case "$user_sz" in
          ''|*[!0-9]*) [ -n "$user_sz" ] && echo "Invalid number; using default 64 GB." ;;
          *) [ "$user_sz" -gt 0 ] && DATA_GB="$user_sz" ;;
        esac
        ;;
      5|dualboot|dual-boot)
        BUILD_TYPE="dualboot"
        AUTO_TAILOR=0
        printf 'Enter target drive device (e.g. /dev/sda, /dev/sdb): '
        read -r TARGET_DISK
        printf 'EFI system partition (e.g. /dev/sda1) [default: find it by its GPT type]: '
        read -r EFI_PART
        ;;
      *)
        BUILD_TYPE="looper"
        AUTO_TAILOR=1
        ;;
    esac
    if [ -z "$OPEN_ALPHA" ]; then
      echo
      echo "Open-Source Reimplementation of some Google modules (Alpha): replaces closed Google parts with open code"
      echo "written from public Android sources. Today: the thermal HAL (needs the Android NDK, about 660 MB, one-off). Not tested"
      echo "on a real laptop yet; switch it off again later with THERMAL_HAL=0 in gbos/gbos.cfg."
      printf 'Include it? [Y/n] '
      read -r oa
      case "$oa" in n|N|no|NO) OPEN_ALPHA=0;; *) OPEN_ALPHA=1;; esac
    fi
  fi
fi
case "$OPEN_ALPHA" in 1|0) ;; '') OPEN_ALPHA=1;; *) echo "GBOS_OPEN_SOURCE_ALPHA must be 0 or 1, not '$OPEN_ALPHA'"; exit 1;; esac
# gbos.cfg keys the Alpha option sets, for this image only: on matches usb/gbos.cfg, off writes the Google setting so the image says what it has.
# A new open module adds its key here.
OPEN_ALPHA_CFG="THERMAL_HAL=0"
[ "$OPEN_ALPHA" = 1 ] && OPEN_ALPHA_CFG="THERMAL_HAL=1"

# r7 = the module tree built with kernel #68 (usb/out/BOOTX64.EFI), as the Latitude 7320 runs it (lab update 55, 2026-12-03): 451
# modules, r5's plus the 7320's camera/PMIC drivers (TPS68470, INT3472, IPU6, OV5675/OV8856, DW9714), USB-C (ucsi_acpi), HDCP
# (mei_hdcp), intel_pmc_core/PMT, rtw89_8852bt(e), soc_button_array, amd-pmc and mwifiex_sdio. r5 (kernel #42) has no clk-tps68470,
# and on a Latitude 7320 hwdetect.sh then loaded no driver at all (no i915: black screen, SurfaceFlinger "no suitable EGLConfig").
REL=https://github.com/linuxkid473/gbos-x86/releases/download/v43   # release v43: upload build/dl/$MODS
MODS=gbos86-modules-6.18.21-gbos-whl-r7.tar.xz;            MODS_SHA=4da2ab0299d308fcef6e4ec899c6b4c27fd15612ac32b3253ac118b9a673f054
REL_FW=https://github.com/linuxkid473/gbos-x86/releases/download/v35
FW=gbos86-firmware-12dfe670-sof2026.09.2-r4.tar.xz;        FW_SHA=8ad4ce620194e6555fe747bff95eb75b74c3c8f198ff7e3d5280c02f37bb1463
# KernelSU's userspace (the kernel part is built into the kernel, see kernel/kernelsu/): the manager app and the daemon.
# The kernel only accepts a manager APK with the official signing certificate, so the release APK is used, not a Play Store copy.
REL_KSU=https://github.com/tiann/KernelSU/releases/download/v3.3.1
KSU_APK=KernelSU_v3.3.1_32680-release.apk;                  KSU_APK_SHA=b4a059ace71de2fa65cc7f12b1c58d55fc23ab25e057ee4230ce779742abe450
KSUD=ksud-x86_64-linux-android;                             KSUD_SHA=5324a1e8f2f3c74dc69624c4cd973fb9bc1d5da3614a2f2e694583f73bd13cbd
# The gbOS86 Updater app (updater-app/): over-the-air system updates (docs/system-update.md). The APK is built by updater-app/build.sh and
# signed with the project's app key (never committed); release updater-r1 holds the signed build, so images built here get it too.
# A build you made yourself (usb/gbos86-updater.apk present) is left alone.
REL_UPD=https://github.com/linuxkid473/gbos-x86/releases/download/updater-r1
UPD=gbos86-updater-2.0.apk;                                 UPD_SHA=8c5b37d921031300b92648671ca81f43eddb7a67fb395fc2c37ffc7ec235ecd8
# Open thermal HAL (thermal/, Open-Source Reimplementation Alpha option): a prebuilt binary from release thermal-r1, pinned by sha256, so the
# option needs no NDK. GBOS_THERMAL_BUILD=1 builds it from source instead (thermal/fetch_ndk.sh + thermal/build.sh). A usb/gbos_thermal_hal
# you built yourself is left alone.
REL_THM=https://github.com/linuxkid473/gbos-x86/releases/download/thermal-r1
THM=gbos_thermal_hal;                                      THM_SHA=ddcd720f30f7838aaf5f532a2c15ac2463f4e7218825defe180d2174a9721f50
# SwiftShader as an Android Vulkan HAL (tools/swiftshader-android/build.sh): hook.sh binds it over Google's Intel Vulkan driver on
# laptops without an Intel GPU (AMD, NVIDIA) or on older Intel laptops (Gen <= 8 Broadwell/Haswell) lacking hardware Vulkan in Google's image.
REL_SWR=https://github.com/linuxkid473/gbos-x86/releases/download/v38
SWR=gbos86-swr-r1.tar.xz;                                  SWR_SHA=7faaa84e3453523ae80d3792983e13d88324e6ce66367a93260e53541147f66a
# RADV, Mesa's AMD Vulkan driver as an Android Vulkan HAL (tools/radv-android/build.sh, packed by tools/package_radv.sh): with
# usb/patched/vulkan.radv.so on the stick, hook.sh renders on the AMD GPU instead of SwiftShader (GPU_VULKAN=auto in gbos.cfg).
# Empty RADV_SHA = not released yet, so nothing is fetched. GBOS_RADV=0 ./build.sh does not fetch it (AMD laptops then use SwiftShader).
REL_RADV=https://github.com/linuxkid473/gbos-x86/releases/download/v41
RADV=gbos86-radv-r1.tar.xz;                                RADV_SHA=
# The Google build comes from lapis/BUILD (one place to change when moving to a new build: see porting.md)
. lapis/BUILD; GOOGLE=$(printf %s "$URL" | tr -d '\r')
PARTS="system_a vendor_a product_a system_ext_a system_dlkm_a vendor_dlkm_a"

say() { printf '\n== %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
# The module tree has to be the one built with usb/out/BOOTX64.EFI: its directory is named after the kernel's release (usb/hwdetect.sh binds
# gbos/modules/lib/modules/$(uname -r)) and a tree from another build is rejected by the kernel (module signature, symbol CRCs).
KREL=$(grep -a -m1 -o '[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*-gbos-whl+\{0,1\} (' usb/out/BOOTX64.EFI 2>/dev/null | sed 's/ ($//')
# ucsi_acpi.ko is new in r7, so a checkout that still holds r5 or r6 fetches r7.
have_mods() {
  [ -n "$KREL" ] && {
    [ -f "usb/modules/lib/modules/$KREL/kernel/drivers/usb/typec/ucsi/ucsi_acpi.ko" ] || \
    [ -f "usb/modules/lib/modules/${KREL}+/kernel/drivers/usb/typec/ucsi/ucsi_acpi.ko" ] || \
    [ -f "usb/modules/lib/modules/${KREL%+}/kernel/drivers/usb/typec/ucsi/ucsi_acpi.ko" ]
  }
}
have_swr() { [ -f usb/patched/vulkan.swiftshader.so ]; }
have_upd() { [ -f usb/gbos86-updater.apk ]; }
want_radv() { [ -n "$RADV_SHA" ] && [ "${GBOS_RADV:-1}" != 0 ] && [ ! -f usb/patched/vulkan.radv.so ]; }
have_ksu() { [ -f usb/ksu/manager.apk ] && [ -f usb/ksu/ksud ]; }
have_parts() {
  [ -f build/super.img ] && [ -f build/super.layout ] && return 0
  # sizes against lapis/parts.sha256 (cheap): partitions of another Google build (an older checkout) are extracted again
  for p in $PARTS; do
    [ -s lapis/parts/$p.img ] || return 1
    [ "$(wc -c < lapis/parts/$p.img | tr -d ' ')" = "$(awk -v f="$p.img" '$3 == f { print $2 }' lapis/parts.sha256)" ] || return 1
  done
}
fetch() { # url dest sha  (sha "parts-checked": no file checksum; only for recovery.zip, whose partitions are checked after extraction)
  mkdir -p "$(dirname "$2")"
  case "$3" in parts-checked) ;; *[!0-9a-f]*|'') die "internal: no sha256 for $1";; esac
  # Already on disk and verified (an earlier run, or a hand-run curl after a dropped connection): don't download again.
  if [ "$3" != parts-checked ] && [ -s "$2" ] && [ "$(sha "$2")" = "$3" ]; then
    say "    $2 already here (sha256 ok, not downloaded again)"
    return 0
  fi
  if [ "$3" = parts-checked ] && [ -s "$2" ]; then
    _len=$(curl -sIL --max-time 30 "$1" | tr -d '\r' | awk 'tolower($1) == "content-length:" { l = $2 } END { print l }')
    if [ -n "$_len" ] && [ "$(wc -c < "$2" | tr -d ' ')" = "$_len" ]; then
      say "    $2 already here (complete; its partitions are checked after extraction)"
      return 0
    fi
  fi
  # --http1.1: mobile/hotspot links drop HTTP/2 streams mid-transfer (curl 92, "stream was not closed cleanly").
  # --retry-all-errors: also retry the resets and partial-transfer errors, not just the 5xx family.
  # A failed download keeps the partial file, so re-running resumes instead of starting over.
  curl -fL --http1.1 --retry 8 --retry-all-errors --retry-delay 5 -C - -o "$2" "$1" \
    || die "download failed: $1 (partial $2 kept: run again to resume)"
  [ "$3" = parts-checked ] || [ "$(sha "$2")" = "$3" ] || { rm -f "$2"; die "checksum mismatch for $1 (file deleted, run again)"; }
}

for c in python3 curl tar xz; do command -v $c >/dev/null 2>&1 || die "missing '$c'"; done
if [ ! -x kernel/out/busybox ]; then
  command -v docker >/dev/null 2>&1 || die "missing 'docker' (needed to extract busybox)"
  docker info >/dev/null 2>&1 || die "docker is installed but not running"
fi

NEED=""
have_parts || NEED="$NEED\n  - Google's recovery image: $GOOGLE (7.7 GB, from dl.google.com)"
[ -x kernel/out/busybox ] || NEED="$NEED\n  - busybox-static from Debian via docker (about 1 MB)"
have_mods || NEED="$NEED\n  - $MODS (14 MB, from this project's GitHub release)"
[ -f usb/firmware/rtl_nic/rtl8168h-2.fw ] || NEED="$NEED\n  - $FW (70 MB, from this project's GitHub release)"
have_swr || NEED="$NEED\n  - $SWR (software GPU driver for AMD graphics, 6 MB, from this project's GitHub release)"
want_radv && NEED="$NEED\n  - $RADV (AMD GPU Vulkan driver RADV, from this project's GitHub release; GBOS_RADV=0 to skip)"
have_ksu || NEED="$NEED\n  - $KSU_APK + $KSUD (19 MB, from the KernelSU release on GitHub)"
have_upd || NEED="$NEED\n  - $UPD (the gbOS86 Updater app for over-the-air updates, 0.3 MB, from this project's GitHub release)"
# Open-Source Reimplementation (Alpha): the thermal HAL binary comes from release thermal-r1 (or, with GBOS_THERMAL_BUILD=1, is built here
# from thermal/ with the NDK and the Linux SDK's aidl, in docker).
OPEN_NDK=${GBOS_ANDROID_DIR:-$HOME/Android}/ndk/android-ndk-r27d/toolchains/llvm/prebuilt/linux-x86_64/bin/clang
open_alpha_need_binary() { [ "$OPEN_ALPHA" = 1 ] && [ ! -x usb/gbos_thermal_hal ]; }
if open_alpha_need_binary; then
  if [ "${GBOS_THERMAL_BUILD:-0}" = 1 ]; then
    [ -x "$OPEN_NDK" ] || NEED="$NEED\n  - Android NDK r27d (about 660 MB, from dl.google.com, checked against its published SHA-1) to build the open thermal HAL"
  else
    NEED="$NEED\n  - $THM (the open thermal HAL, 0.9 MB, from this project's GitHub release; GBOS_THERMAL_BUILD=1 builds it from source instead)"
  fi
fi
if [ -z "$NEED" ]; then say "everything is already downloaded"; else
  printf 'This will download:%b\n' "$NEED"
fi
# Latitude 7320 sensor sub-HAL (accelerometer, gyroscope, light sensor: auto-rotation and adaptive brightness).
# Its prepared inputs (NDK sysroot, VNDK/multi-HAL headers, vendor libs; HANDOFF 2026-11-17) stay in the ignored
# build/sensor-hal-inputs/; they are used by default when present. GBOS_SENSOR_BUILD_INPUTS= (empty) skips it.
if [ -z "${GBOS_SENSOR_BUILD_INPUTS+set}" ] && [ -d build/sensor-hal-inputs/INPUTS/ndk ]; then
  GBOS_SENSOR_BUILD_INPUTS=$PWD/build/sensor-hal-inputs/INPUTS
fi
if [ -n "${GBOS_SENSOR_BUILD_INPUTS:-}" ]; then
  echo "Experimental Sensors sub-HAL: will build; boot hook selects it only on the exact Latitude 7320 DMI."
else
  echo "Experimental Sensors sub-HAL: not included (set GBOS_SENSOR_BUILD_INPUTS to the prepared compact build inputs)."
fi
if [ "$OPEN_ALPHA" = 1 ]; then
  echo "Open-Source Reimplementation (Alpha): on ($OPEN_ALPHA_CFG in this image; --no-open-source-alpha to leave it out). Not tested on hardware yet."
else echo "Open-Source Reimplementation (Alpha): off ($OPEN_ALPHA_CFG in this image; it is on by default, drop --no-open-source-alpha or GBOS_OPEN_SOURCE_ALPHA=0 to include it)."; fi
echo "USB fingerprint HAL: will build from the local Android image if the kernel build setup is there (else left out with a warning), enabled for the supported Goodix, FocalTech, Validity 9x and ChromeOS sensors (set FINGERPRINT=0 to opt out at boot)."
# Latitude 7320 cameras (IPU6 bridge, DMI-gated, so other laptops are unaffected): on in images built here.
# usb/gbos.cfg keeps CAMERA_BRIDGE=0; GBOS_IPU6_CAMERA_BRIDGE=0 ./build.sh builds without it. Left unset, a kernel/module/firmware
# payload that lacks the IPU6 parts (release firmware r4) only turns them off with a warning; =1 makes it an error.
CAMERA_EXPLICIT=${GBOS_IPU6_CAMERA_BRIDGE:+1}
GBOS_IPU6_CAMERA_BRIDGE=${GBOS_IPU6_CAMERA_BRIDGE:-1}
if [ "$GBOS_IPU6_CAMERA_BRIDGE" = 1 ]; then
  echo "Latitude 7320 cameras: on (GBOS_IPU6_CAMERA_BRIDGE=0 to leave them off); calibration $( [ -d usb/camera ] && echo "from usb/camera/" || echo "missing (generic colour; copy gbos/camera/ from a working stick into usb/camera/)")."
else echo "Latitude 7320 cameras: off (GBOS_IPU6_CAMERA_BRIDGE=0)."; fi

FREE_KB=$(df -k . | awk 'NR==2{print $4}'); [ "$FREE_KB" -gt 36000000 ] || printf '\nWARNING: only %d GB free here; about 35 GB are needed.\n' $((FREE_KB / 1000000))
[ $DRY = 1 ] && { echo "(dry run: nothing changed)"; exit 0; }
if [ -n "$NEED" ] && [ $YES = 0 ]; then printf '\nContinue? [y/N] '; read -r a; case $a in y|Y|yes) ;; *) echo 'Stopped, nothing changed (answer y to continue, or pass -y).'; exit 1;; esac; fi

if ! have_parts; then
  say "1/4 Google's OS image"
  # What is checked is each extracted partition, against lapis/parts.sha256 (tools/pin_parts.sh, made when porting; a build ported
  # from Google's delta OTA has no recovery.zip checksum). lapis/recovery.zip.sha256, when it holds one, is checked as well.
  grep -q "^# Google build $BUILD_ID:" lapis/parts.sha256 2>/dev/null || die "lapis/parts.sha256 is not for Google build $BUILD_ID (tools/pin_parts.sh, porting.md)"
  ZSHA=$(cut -d' ' -f1 lapis/recovery.zip.sha256 2>/dev/null | grep -E '^[0-9a-f]{64}$' || true)
  fetch "$GOOGLE" lapis/recovery.zip "${ZSHA:-parts-checked}"
  rm -rf lapis/parts
  python3 tools/fetch_google_parts.py lapis/recovery.zip lapis/parts $PARTS || die "extracting the partitions from lapis/recovery.zip failed"
  if ! sh tools/pin_parts.sh lapis/parts --check; then
    rm -rf lapis/parts; rm -f lapis/recovery.zip
    die "Google's recovery image does not hold the partitions this version of gbOS86 was made for (lapis/parts.sha256): deleted it; run again, and report it if it happens again"
  fi
  [ "${KEEP_ZIP:-0}" = 1 ] || rm -f lapis/recovery.zip
else say "1/4 Google's OS image: already extracted"; fi

if [ ! -x kernel/out/busybox ]; then say "2/4 busybox"; sh tools/fetch_busybox.sh; else say "2/4 busybox: present"; fi

if ! have_mods; then
  say "3/4 kernel modules and firmware"
  fetch "$REL/$MODS" "build/dl/$MODS" "$MODS_SHA"; rm -rf usb/modules; tar -xJf "build/dl/$MODS" -C usb
  if [ -n "$KREL" ]; then
    if [ -d "usb/modules/lib/modules/${KREL}+" ] && [ ! -d "usb/modules/lib/modules/$KREL" ]; then
      cp -a "usb/modules/lib/modules/${KREL}+" "usb/modules/lib/modules/$KREL" 2>/dev/null || ln -sf "${KREL}+" "usb/modules/lib/modules/$KREL" 2>/dev/null || true
    elif [ -d "usb/modules/lib/modules/${KREL%+}" ] && [ ! -d "usb/modules/lib/modules/$KREL" ]; then
      cp -a "usb/modules/lib/modules/${KREL%+}" "usb/modules/lib/modules/$KREL" 2>/dev/null || ln -sf "${KREL%+}" "usb/modules/lib/modules/$KREL" 2>/dev/null || true
    fi
  fi
  have_mods || die "the module tree in $MODS is not for this kernel (${KREL:-unknown}): usb/modules/lib/modules/ holds $(ls usb/modules/lib/modules 2>/dev/null | tr '\n' ' '). Build it with kernel/build_kernel.sh"
else say "3/4 kernel modules: present"; fi
if [ ! -f usb/firmware/rtl_nic/rtl8168h-2.fw ]; then
  fetch "$REL_FW/$FW" "build/dl/$FW" "$FW_SHA"; tar -xJf "build/dl/$FW" -C usb
else say "    firmware: present"; fi
# Meteor Lake and newer (SOF ACE) load the HDA-generic topology from intel/sof-ace-tplg. Firmware r4 is older than the copy
# tools/fetch_firmware.sh makes there (issue 17), so without this the card never appears ("SOF firmware and/or topology file
# not found", Samsung Galaxy Book4 Pro, issue 80). The files are the same as in sof-ipc4-tplg; FAT has no symlinks.
if [ -d usb/firmware/intel/sof-ipc4-tplg ] && [ ! -f usb/firmware/intel/sof-ace-tplg/sof-hda-generic-2ch.tplg ]; then
  mkdir -p usb/firmware/intel/sof-ace-tplg && cp usb/firmware/intel/sof-ipc4-tplg/sof-hda-generic*.tplg usb/firmware/intel/sof-ace-tplg/ \
    && say "    firmware: SOF HDA-generic topologies copied to intel/sof-ace-tplg (Meteor Lake and newer)"
fi
if ! have_swr; then
  # Only AMD laptops need it: a failed download is a warning, not the end of the build (Intel images are complete without it).
  if ( fetch "$REL_SWR/$SWR" "build/dl/$SWR" "$SWR_SHA" ) && tar -xJf "build/dl/$SWR" -C usb; then :
  else printf '\nWARNING: no software GPU driver in this image; it will not render on AMD graphics (Intel laptops are unaffected).\n'; fi
else say "    software GPU driver (SwiftShader): present"; fi
if want_radv; then
  # Only AMD laptops use it, and SwiftShader stays on the stick as the fallback: a failed download is a warning.
  if ( fetch "$REL_RADV/$RADV" "build/dl/$RADV" "$RADV_SHA" ) && tar -xJf "build/dl/$RADV" -C usb && [ -f usb/patched/vulkan.radv.so ]; then :
  else rm -f usb/patched/vulkan.radv.so; printf '\nWARNING: no RADV in this image; AMD graphics will render on the CPU (SwiftShader).\n'; fi
elif [ -f usb/patched/vulkan.radv.so ]; then say "    AMD GPU driver (RADV): present"; fi
if ! have_ksu; then
  # KernelSU's userspace: the manager app (the kernel only accepts the official signature) and the daemon.
  mkdir -p usb/ksu
  fetch "$REL_KSU/$KSU_APK" "usb/ksu/manager.apk" "$KSU_APK_SHA"
  fetch "$REL_KSU/$KSUD" "usb/ksu/ksud" "$KSUD_SHA"
  chmod 755 usb/ksu/ksud
else say "    KernelSU manager + ksud: present"; fi
if ! have_upd; then
  # Over-the-air updates need the app; a failed download is a warning (the image still boots, updates then come from the stick).
  if ( fetch "$REL_UPD/$UPD" "usb/gbos86-updater.apk" "$UPD_SHA" ); then :
  else printf '\nWARNING: no Updater app in this image; over-the-air updates will not be offered (update with the stick instead).\n'; fi
else say "    Updater app: present"; fi

# Latitude 7320 cameras: check the payload only now, after step 3/4 put the module tree and firmware in usb/ (a fresh clone has
# neither before; issue 65). The release firmware (r4) has no ipu6_fw.bin (the modules r7 have the IPU6 driver), so without
# tools/fetch_firmware.sh the bridge cannot work: left unset, it is then turned off.
if [ "$GBOS_IPU6_CAMERA_BRIDGE" = 1 ]; then
  say "Latitude 7320 cameras: checking the kernel, modules and firmware"
  if (
    CAMERA_CONFIG=$(mktemp)
    trap 'rm -f "$CAMERA_CONFIG"' EXIT HUP INT TERM
    python3 tools/extract_ikconfig.py usb/out/BOOTX64.EFI > "$CAMERA_CONFIG" ||
      die "could not extract the current kernel config; rebuild it with kernel/build_kernel.sh"
    sh tools/check_camera_payload.sh "$CAMERA_CONFIG" "$KREL" usb
  ); then :
  elif [ -n "$CAMERA_EXPLICIT" ]; then
    die "GBOS_IPU6_CAMERA_BRIDGE=1, but the camera payload is incomplete (see above)"
  else
    printf '\nWARNING: Latitude 7320 cameras left out of this image (payload incomplete, see above; other laptops are unaffected).\n'
    GBOS_IPU6_CAMERA_BRIDGE=0
  fi
fi

SENSOR_PAYLOAD=
if [ -n "${GBOS_SENSOR_BUILD_INPUTS:-}" ]; then
  say "Building experimental Latitude 7320 Sensors sub-HAL"
  SENSOR_PAYLOAD="$PWD/build/sensor-experimental/android.hardware.sensors@2.1-trogdor-subhal.so"
  sh sensors/trogdor/image_payload.sh build-docker "$GBOS_SENSOR_BUILD_INPUTS" "$SENSOR_PAYLOAD" "${GBOS_SENSOR_BUILD_CLANG:-}"
fi

if [ "$OPEN_ALPHA" = 1 ]; then
  say "Open-Source Reimplementation (Alpha): the thermal HAL"
  if open_alpha_need_binary; then
    if [ "${GBOS_THERMAL_BUILD:-0}" = 1 ]; then
      [ -x "$OPEN_NDK" ] || sh thermal/fetch_ndk.sh || die "could not get the Android NDK for the open thermal HAL (or build without it: --no-open-source-alpha)"
      sh thermal/build.sh || die "the open thermal HAL did not build (see above; it needs docker image gbos-android-build and the Linux Android SDK in ~/Android/Sdk-linux, see thermal/README.md). Build without it: --no-open-source-alpha"
    else
      fetch "$REL_THM/$THM" "build/dl/$THM" "$THM_SHA"
      cp "build/dl/$THM" usb/gbos_thermal_hal && chmod 755 usb/gbos_thermal_hal
    fi
  else echo "    usb/gbos_thermal_hal: present"; fi
  [ -x usb/gbos_thermal_hal ] || die "usb/gbos_thermal_hal is missing"
fi

say "Building USB fingerprint HAL"
# It needs the kernel build setup (docker images gbos-erofs and gbos-kbuild, volume gbos-ksrc with clang), which an image build from
# the release kernel does not have (issue 65). Without it the image just has no gbos_fp (make_gbos86_image.sh copies it only if
# present), which only matters on laptops with Goodix 27c6:6384 or Validity 9x USB readers.
if ! sh fingerprint/build_image.sh lapis/parts; then
  printf '\nWARNING: no USB fingerprint HAL in this image (needs the kernel build setup, see above); only Goodix 27c6:6384 and Validity 9x readers are affected.\n'
fi

if [ "$BUILD_TYPE" = "dualboot" ]; then
  [ -n "$TARGET_DISK" ] || die "Target disk required for dualboot. Pass --target /dev/sdX"
  say "4/4 installing gbOS86 in dual-boot mode onto $TARGET_DISK"
  [ $DRY -eq 1 ] && EXTRA_FLAGS="$EXTRA_FLAGS --dry-run"
  [ "$AUTO_TAILOR" = 1 ] && EXTRA_FLAGS="$EXTRA_FLAGS --auto"
  if [ -n "${EFI_PART:-}" ]; then
    case "$EFI_PART" in /dev/*[!/]) ;; *) die "--efi-part needs a partition device such as /dev/nvme0n1p5, not '$EFI_PART'";; esac
    case "$EFI_PART" in *[[:space:]]*) die "--efi-part: '$EFI_PART' contains a space";; esac
    EXTRA_FLAGS="$EXTRA_FLAGS --efi-part $EFI_PART"
  fi
  [ "$(uname -s)" = Linux ] || die "--dualboot partitions a disk with Linux tools (sgdisk, lsblk): run it from Linux"
  sudo env GBOS_IPU6_CAMERA_BRIDGE="$GBOS_IPU6_CAMERA_BRIDGE" GBOS_OPEN_ALPHA_CFG="$OPEN_ALPHA_CFG" GBOS_SENSOR_PAYLOAD="$SENSOR_PAYLOAD" sh tools/install_dualboot.sh --target "$TARGET_DISK" --data-size "${DATA_GB}G" $EXTRA_FLAGS
else
  say "4/4 building the image ($BUILD_TYPE)"
  MAKE_FLAGS="--type $BUILD_TYPE --data-size $DATA_GB"
  [ "$AUTO_TAILOR" = 1 ] && MAKE_FLAGS="$MAKE_FLAGS --auto"
  GBOS_IPU6_CAMERA_BRIDGE="$GBOS_IPU6_CAMERA_BRIDGE" GBOS_OPEN_ALPHA_CFG="$OPEN_ALPHA_CFG" GBOS_SENSOR_PAYLOAD="$SENSOR_PAYLOAD" sh tools/make_gbos86_image.sh $MAKE_FLAGS
  echo
  echo "Done. Flash the .img in dist/ to a USB stick or target drive (balenaEtcher, Rufus, or dd), then boot it."
fi
