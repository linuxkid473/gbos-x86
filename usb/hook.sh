# gbos pre-Android hook: sourced by stage0 just before switch_root (Android root at /new,
# helpers log/fail/shell and $G=/gbos/gbos available). Edit freely, no kernel rebuild needed.

# /dev/null must be the character device (1,3). Kernel #46's stage0 runs `echo ... > /proc/sys/kernel/printk 2>/dev/null` on the empty /dev
# tmpfs BEFORE its `mknod /dev/null`: the redirect creates /dev/null as a REGULAR FILE and the mknod then fails with "File exists".
# Android inherits that file: everything written to "/dev/null" piles up in it, and fds on it have moving offsets. zygote_next audits
# every fd of each SpawnSubspecies child against what it saved at start (including the file offset of fds 0-2), rejects them, and the
# child dies with "Reinitialization" / EBADF: Chrome's sandboxed processes and WebView renderers never start, system_server's
# single process-start thread then stalls, and every app freezes (HANDOFF.md 2026-11-16). Our own logs showed it all along: every AVC
# on /dev/null in the Vostro 3400 bundle has tclass=file (a character device is chr_file) and tcontext tmpfs, not null_device.
# Found by itakosu55 (fork branch fix-zygote-next-dev-null). stage0_init.sh now creates the nodes first, but that needs a kernel
# rebuild; this repairs it on every kernel. New node first, renamed over the file: if mknod fails, the old /dev/null stays.
if [ ! -c /dev/null ]; then
  rm -f /dev/.gbos-null
  if mknod -m 666 /dev/.gbos-null c 1 3 && mv -f /dev/.gbos-null /dev/null && [ -c /dev/null ]; then
    log "hook: /dev/null was a regular file (stage0 bug), recreated as the character device"
  else
    rm -f /dev/.gbos-null
    log "hook: /dev/null is not a character device and could not be recreated"
  fi
fi

# Reset one-shot MODE=live back to MODE=ask so subsequent boots prompt the user
if [ -f "$G/gbos.cfg" ] && grep -q '^MODE=live' "$G/gbos.cfg" 2>/dev/null; then
  sed -i 's/^MODE=live/MODE=ask/' "$G/gbos.cfg" 2>/dev/null || true
  sync 2>/dev/null || true
fi

# The gbos FAT volume (the stick, or the NVMe install's GBOSSYS): report the previous shutdown and run a read-only fsck.fat when it was not
# clean (fat-check.txt), and start the watcher that remounts it read-only at init's last shutdown step, so the next boot finds it clean.
# usb/stick_fat.sh; gbos.cfg FAT_FSCK=auto|1|0, FAT_CLEAR_DIRTY=1|0, FAT_REPAIR_LOGS=1|0, FAT_SHUTDOWN_RO=1|0, FAT_SHUTDOWN_SYSRQ=1|0. Reports: fat-check.txt,
# fat-shutdown.txt (armed now; failures appended at shutdown).
if [ -f $G/stick_fat.sh ] && . $G/stick_fat.sh; then
  gbos_fat_boot_check "$DEV" /gbos "$L"
  gbos_fat_start_shutdown_watch "$DEV" /gbos "$L"
else
  log "hook: fat: gbos/stick_fat.sh missing: no FAT check, no read-only remount at shutdown"
fi

# Library patches. patched/MANIFEST (written by tools/port_build.py) has one line per patch: kind, the path in the Android root
# (/new/...), the sha256 of the exact original the patch was made from, and the patched file (relative to gbos/). A patch is
# bound only over a file with that hash, so a new Google build never gets a stale patch: the line says "NOT patched" and shows
# the hash it found, which is what tools/port_build.sh needs to regenerate the patch. kind "early" = also bound by early_patch.sh
# before the first dmctl (then already mounted here), "apex" lines belong to apex_patch.sh.
gbos_bind_patches() {
  gp_ok=0; gp_bad=0
  if [ ! -f $G/patched/MANIFEST ]; then
    log "hook: PATCH-STATUS patched/MANIFEST missing: no library patches (SHA-NI/AVX-VNNI code will be emulated, very slow)"
    return 0
  fi
  while read -r gp_kind gp_target gp_want gp_file gp_rest; do
    case $gp_kind in early|bind) ;; *) continue;; esac
    if grep -q " $gp_target " /proc/mounts; then
      log "hook: $gp_target already patched (early_patch.sh)"; gp_ok=$((gp_ok+1))
    elif [ ! -f $G/$gp_file ]; then
      log "hook: $gp_target NOT patched (missing $gp_file)"; gp_bad=$((gp_bad+1))
    elif [ ! -f $gp_target ]; then
      log "hook: $gp_target NOT patched (not in this Google build)"; gp_bad=$((gp_bad+1))
    else
      gp_have=$(sha256sum $gp_target | cut -d' ' -f1)
      if [ "$gp_have" != "$gp_want" ]; then
        log "hook: $gp_target NOT patched (original is $gp_have, patch was made for $gp_want: run tools/port_build.sh)"; gp_bad=$((gp_bad+1))
      elif mount --bind $G/$gp_file $gp_target; then
        log "hook: patched $gp_target ($gp_file) active"; gp_ok=$((gp_ok+1))
      else
        log "hook: $gp_target NOT patched (bind mount failed)"; gp_bad=$((gp_bad+1))
      fi
    fi
  done < $G/patched/MANIFEST
  log "hook: PATCH-STATUS $gp_ok applied, $gp_bad not applied"
}
# Google's userspace needs AVX2: the dynamic linker and bionic libc (__linker_init: vxorps/vmovups ymm, vpbroadcastb)
# use AVX2 instructions, and the kernel's emulator only covers the newer extensions (GFNI, VNNI, SHA-NI, ...),
# not baseline AVX/AVX2. A CPU without AVX2 (Celeron/Pentium/Atom, or 2nd/3rd Gen Sandy/Ivy Bridge) kills init
# with SIGILL (exitcode=0x00000004), leading to a kernel panic. Say so on screen instead.
# REQUIRE_AVX=0 in gbos.cfg boots anyway.
if [ "${REQUIRE_AVX:-1}" != 0 ]; then
  if ! grep -qw avx2 ${CPUINFO:-/proc/cpuinfo}; then
    log "CPU: $(grep -m1 'model name' ${CPUINFO:-/proc/cpuinfo})"
    if ! grep -qw avx ${CPUINFO:-/proc/cpuinfo}; then
      fail "this CPU has no AVX, so Google's init cannot run on it (not fixable by drivers). Power off, or type exit to try anyway (REQUIRE_AVX=0 in gbos.cfg skips this check)."
    else
      fail "this CPU lacks AVX2 instruction support (Sandy/Ivy Bridge 2nd/3rd Gen). Google's userspace executes AVX2 (vpbroadcastb) in init/linker64, requiring Intel 4th Gen Haswell / 6th Gen Skylake+ or AMD Zen. Power off, or type exit to try anyway (REQUIRE_AVX=0 in gbos.cfg skips this check)."
    fi
  fi
fi

# zram is a module here (=m in Google's config too); mmd_setup aborts without /sys/block/zram0.
modprobe zram && log "hook: zram loaded" || log "hook: modprobe zram FAILED"

# Speakup synth probing without serial hardware causes kernel panic on modern platforms: disable synth probe
[ -e /sys/accessibility/speakup/synth ] && echo "none" > /sys/accessibility/speakup/synth 2>/dev/null

# Generic hardware bring-up (gbOS86 for any Intel gen6+ laptop): usb/hwdetect.sh binds the full module tree from
# gbos/modules, coldplugs every device by modalias (Wi-Fi, Bluetooth, audio, input, hotkeys, backlight, ...),
# with firmware from gbos/firmware, and writes hwdetect.txt. Falls back to the original Latitude 5300 sequence
# (below) when a stick has no gbos/modules.
FWP=/sys/module/firmware_class/parameters/path
if [ "$HWDETECT" != 0 ] && [ -f $G/hwdetect.sh ] && [ -d $G/modules/lib/modules ]; then
  . $G/hwdetect.sh
  gbos_hwdetect 15
  gbos_volkeys_load
  # zram (Android's mmd_setup aborts without it, see "zram setup failed" in crash.txt) must be loadable: when it is not in the
  # initramfs the early modprobe above fails, and the module tree from the stick is mounted only now.
  grep -q '^zram ' /proc/modules || { modprobe zram && log "hook: zram loaded (after hwdetect)" || log "hook: modprobe zram FAILED (after hwdetect)"; }
  # Late firmware requests (after switch_root) see the stick as /postinstall.
  echo -n /postinstall/gbos/firmware > $FWP
else
  # Wi-Fi: CNVi 9560/9462 (8086:9df0) needs iwlwifi-9000-pu-b0-jf-b0-46.ucode (linux-firmware), which
  # Google's vendor image doesn't carry. Point the firmware loader at the stick, load the driver, and
  # wait for the firmware so it isn't requested after switch_root (where /gbos no longer exists).
  # Afterwards point it at the same folder as seen from Android (/postinstall = the stick).
  FWP=/sys/module/firmware_class/parameters/path
  if [ -f $G/firmware/iwlwifi-9000-pu-b0-jf-b0-46.ucode ]; then
    echo -n $G/firmware > $FWP
    modprobe iwlmvm && log "hook: iwlmvm loaded" || log "hook: modprobe iwlmvm FAILED"
    i=0; while [ $i -lt 15 ] && ! dmesg | grep -q 'iwlwifi.*loaded firmware version'; do sleep 1; i=$((i+1)); done
    log "hook: wifi after ${i}s: $(dmesg | grep -m1 -o 'iwlwifi.*loaded firmware version.*') ifaces: $(ls /sys/class/net | tr '\n' ' ')"
    echo -n /postinstall/gbos/firmware > $FWP
  fi

  # Bluetooth: the 9560's Bluetooth is a USB device (8087:0aaa) and needs btusb, which Google's kernel
  # (PCIe Bluetooth) doesn't build. gbos/kmod/ has btusb/btintel/btrtl from our tree; bluetooth and btbcm
  # are in the initramfs. Firmware: intel/ibt-17-16-1.sfi/.ddc in gbos/firmware.
  if [ -f $G/kmod/btusb.ko ]; then
    [ -f $G/firmware/intel/ibt-17-16-1.sfi ] || log "hook: Bluetooth firmware intel/ibt-17-16-1.sfi missing"
    # btintel loads the firmware during probe, i.e. right now: the loader must look on this volume
    # ($G), not at /postinstall, which only exists after switch_root.
    echo -n $G/firmware > $FWP
    modprobe bluetooth && modprobe btbcm && insmod $G/kmod/btintel.ko && insmod $G/kmod/btrtl.ko \
      && insmod $G/kmod/btusb.ko && log "hook: btusb loaded ($(ls /sys/class/bluetooth 2>/dev/null | tr '\n' ' '))" \
      || log "hook: btusb load FAILED: $(dmesg | grep -iE 'btusb|btintel|bluetooth' | tail -2 | tr '\n' ' ')"
    i=0; while [ $i -lt 20 ] && ! dmesg | grep -qE 'hci0: (Firmware loaded|Failed to load Intel firmware)'; do sleep 1; i=$((i+1)); done
    log "hook: bluetooth: $(dmesg | grep -oE 'hci0: (Firmware loaded in [0-9]+ usecs|Failed to load Intel firmware[^)]*\)|Found device firmware: [^ ]+)' | tr '\n' ' ')"
    echo -n /postinstall/gbos/firmware > $FWP
  fi
fi

# Optional compressed swap in RAM (zram). Off by default: Google's mmd (which would set up 24 GB zram plus disk writeback) is
# removed below, so zram0 exists but nothing swaps on it. ZRAM in gbos.cfg: 0/empty off, 1 = half the RAM, N% of the RAM
# (1-200), or a size like 4G / 2048M. ZRAM_ALGO: lz4 (default, fastest), zstd (smaller), lzo-rle (kernel default).
# Set up here, before Android starts; swap is kernel-wide, so it stays on after switch_root. No writeback to any disk.
# gbos_zram_bytes CFG MEMTOTAL_KB: prints the zram size in bytes, nothing when off or invalid (exit 1 when invalid).
gbos_zram_bytes() {
  case "$1" in
    ''|0|off|no) return 0;;
    1|on|yes) echo $(( $2 * 1024 / 2 ));;
    *%) _zp=${1%\%}; case "$_zp" in ''|*[!0-9]*) return 1;; esac
        [ "$_zp" -ge 1 ] && [ "$_zp" -le 200 ] || return 1; echo $(( $2 * 1024 * _zp / 100 ));;
    *[Gg]) _zp=${1%?}; case "$_zp" in ''|*[!0-9]*) return 1;; esac; [ "$_zp" -ge 1 ] || return 1; echo $(( _zp * 1073741824 ));;
    *[Mm]) _zp=${1%?}; case "$_zp" in ''|*[!0-9]*) return 1;; esac; [ "$_zp" -ge 64 ] || return 1; echo $(( _zp * 1048576 ));;
    *) return 1;;
  esac
}
gbos_zram_setup() {
  _zb=$(gbos_zram_bytes "$ZRAM" "$(sed -n 's/^MemTotal: *\([0-9]*\) kB/\1/p' /proc/meminfo)") \
    || { log "hook: ZRAM: invalid ZRAM=$ZRAM in gbos.cfg (use 0, 1, 50% or 4G): zram swap off"; return 1; }
  [ -n "$_zb" ] || return 0
  _zs=/sys/block/zram0
  [ -e $_zs/disksize ] || modprobe zram 2>/dev/null
  [ -e $_zs/disksize ] && [ -b /dev/zram0 ] || { log "hook: ZRAM: no zram0 device (zram module missing?): zram swap off"; return 1; }
  _za=${ZRAM_ALGO:-lz4}
  if grep -qw "$_za" $_zs/comp_algorithm 2>/dev/null; then echo "$_za" > $_zs/comp_algorithm 2>/dev/null
  else log "hook: ZRAM: algorithm $_za not offered ($(cat $_zs/comp_algorithm 2>/dev/null)), kernel default kept"; fi
  if echo "$_zb" > $_zs/disksize && mkswap /dev/zram0 >/dev/null 2>&1 && swapon /dev/zram0; then
    log "hook: ZRAM: swap on /dev/zram0, $(( _zb / 1048576 )) MiB, $(sed -n 's/.*\[\(.*\)\].*/\1/p' $_zs/comp_algorithm) (ZRAM=$ZRAM)"
  else
    log "hook: ZRAM: setup FAILED (disksize $_zb, ZRAM=$ZRAM): zram swap off"; return 1
  fi
}
gbos_zram_setup

# The HID-IIO sensor HAL runs as system and writes these attributes when activating or batching.
# The stock ueventd rules cover an unprefixed sampling_frequency, but HID exposes the prefixed names.
gbos_sensor_ueventd() {
  _sensor_ueventd_root=${NEWROOT:-/new}
  _sensor_ueventd_rc=$_sensor_ueventd_root/vendor/etc/ueventd.rc
  _sensor_ueventd_dir=$_sensor_ueventd_root/vendor/etc/ueventd
  _sensor_ueventd_tmp=${UEVENTD_TMP:-/tmp/gbos-sensor-ueventd}
  if [ ! -f "$_sensor_ueventd_rc" ]; then
    log "hook: IIO permissions NOT fixed (missing $_sensor_ueventd_rc)"
    return 1
  fi
  if [ ! -d "$_sensor_ueventd_dir" ] || ! grep -Eq '^[[:space:]]*import[[:space:]]+/vendor/etc/ueventd([[:space:]]|$)' "$_sensor_ueventd_rc"; then
    log "hook: IIO permissions NOT fixed (vendor ueventd directory not imported)"
    return 1
  fi
  if ! mkdir -p "$_sensor_ueventd_tmp" ||
     ! cp -a "$_sensor_ueventd_dir/." "$_sensor_ueventd_tmp/"; then
    log "hook: IIO permissions NOT fixed (cannot stage vendor ueventd directory)"
    return 1
  fi
  if ! printf '%s\n' \
    '/sys/bus/iio/devices/iio:device* in_accel_sampling_frequency 0660 system system' \
    '/sys/bus/iio/devices/iio:device* in_anglvel_sampling_frequency 0660 system system' \
    > "$_sensor_ueventd_tmp/ueventd.gbos-sensors.rc"; then
    log "hook: IIO permissions NOT fixed (cannot stage sampling-frequency rules)"
    return 1
  fi
  if ! mount -t tmpfs -o mode=0755,nosuid,nodev tmpfs "$_sensor_ueventd_dir"; then
    log "hook: IIO permissions NOT fixed (cannot mount vendor ueventd overlay)"
    return 1
  fi
  if ! cp -a "$_sensor_ueventd_tmp/." "$_sensor_ueventd_dir/"; then
    log "hook: IIO permissions NOT fixed (cannot populate vendor ueventd overlay)"
    umount "$_sensor_ueventd_dir" || log "hook: ERROR: cannot restore vendor ueventd directory"
    return 1
  fi
  log "hook: IIO accel/gyro sampling-frequency ueventd rules installed"
}

gbos_enable_latitude7320_sensors() {
  GBOS_SENSOR_HAL_SELECTED=0
  GBOS_SENSOR_ROTATION_POLICY_SELECTED=0
  _sensor_root=${NEWROOT:-/new}
  _sensor_sysfs=${SYSFS:-/sys}
  _sensor_hal_name=android.hardware.sensors@2.1-trogdor-subhal.so
  _sensor_hal_path=/vendor/lib64/$_sensor_hal_name
  # Signed static RRO (config_supportAutoRotation=true) from usb/display/, built by tools/build_rotation_policy_overlay.sh.
  # A stick's older gbos/sensors/ copy is the unsigned aapt2 build Android never registered and is not used.
  _sensor_policy_name=gbos-latitude7320-rotation-policy.apk
  _sensor_policy_source=$G/display/$_sensor_policy_name
  _sensor_policy_target=$_sensor_root/vendor/overlay/$_sensor_policy_name
  _sensor_vendor=$_sensor_root/vendor
  _sensor_hals=$_sensor_vendor/etc/sensors/hals.conf
  _sensor_source=$G/sensors/$_sensor_hal_name

  if [ "${SENSOR_HAL:-0}" != 1 ]; then
    log "hook: experimental Latitude 7320 Sensors HAL disabled (SENSOR_HAL=0)"
    return 0
  fi
  _s_vend=$(cat "$_sensor_sysfs/class/dmi/id/sys_vendor" 2>/dev/null)
  _s_prod=$(cat "$_sensor_sysfs/class/dmi/id/product_name" 2>/dev/null)
  _s_board=$(cat "$_sensor_sysfs/class/dmi/id/board_name" 2>/dev/null)
  if ! { [ "$_s_vend" = "Dell Inc." ] && [ "$_s_prod" = "Latitude 7320 Detachable" ] && [ "$_s_board" = "0TNW0H" ]; } &&
     ! { [ "$_s_vend" = "Microsoft Corporation" ] && [ "$_s_prod" = "Surface Pro 8" ]; } &&
     ! { [ "$_s_vend" = "LENOVO" ] && [ "$_s_prod" = "83JQ" ]; }; then
    log "hook: experimental Sensors HAL not selected (DMI is not Latitude 7320 Detachable / Surface Pro 8 / Lenovo 83JQ)"
    return 0
  fi
  if [ ! -s "$_sensor_source" ]; then
    log "hook: experimental Latitude 7320 Sensors HAL unavailable (missing $_sensor_source)"
    return 0
  fi
  if [ ! -s "$_sensor_policy_source" ]; then
    log "hook: experimental Latitude 7320 Sensors HAL not selected (missing display policy overlay $_sensor_policy_source)"
    return 0
  fi
  if [ ! -d "$_sensor_vendor/lib64" ] || [ ! -f "$_sensor_hals" ] ||
     ! grep -Fq '/vendor/lib64/android.hardware.sensors@2.1-Desktop-IIO-Subhal.so' "$_sensor_hals"; then
    log "hook: experimental Latitude 7320 Sensors HAL not selected (unexpected vendor HAL layout)"
    return 0
  fi
  if [ ! -f "$G/sensor_vendor_overlay.sh" ]; then
    log "hook: experimental Latitude 7320 Sensors HAL unavailable (missing vendor overlay helper)"
    return 0
  fi
  if grep -Fqx "$_sensor_hal_path" "$_sensor_hals"; then
    if [ -s "$_sensor_vendor/lib64/$_sensor_hal_name" ] && [ -s "$_sensor_policy_target" ]; then
      GBOS_SENSOR_HAL_SELECTED=1
      GBOS_SENSOR_ROTATION_POLICY_SELECTED=1
      log "hook: experimental Latitude 7320 Sensors HAL and rotation policy already selected"
      return 0
    fi
    log "hook: experimental Latitude 7320 Sensors HAL config exists without its library or rotation policy"
    return 1
  fi

  . "$G/sensor_vendor_overlay.sh"
  if ! gbos_prepare_sensor_vendor_overlay; then
    return 1
  fi
  if ! cp "$_sensor_source" "$_sensor_vendor/lib64/$_sensor_hal_name" ||
     ! chmod 0644 "$_sensor_vendor/lib64/$_sensor_hal_name"; then
    log "hook: experimental Latitude 7320 Sensors HAL not selected (cannot stage library)"
    return 1
  fi
  if ! mkdir -p "$_sensor_vendor/overlay" ||
     ! cp "$_sensor_policy_source" "$_sensor_policy_target" ||
     ! chmod 0644 "$_sensor_policy_target"; then
    rm -f "$_sensor_vendor/lib64/$_sensor_hal_name" "$_sensor_policy_target"
    log "hook: experimental Latitude 7320 Sensors HAL not selected (cannot stage display policy overlay)"
    return 1
  fi
  _sensor_perm_target=$_sensor_vendor/etc/permissions/android.hardware.sensor.accelerometer.xml
  if ! mkdir -p "$_sensor_vendor/etc/permissions" ||
     ! printf '<?xml version="1.0" encoding="utf-8"?>\n<permissions>\n    <feature name="android.hardware.sensor.accelerometer" />\n</permissions>\n' > "$_sensor_perm_target" ||
     ! chmod 0644 "$_sensor_perm_target"; then
    log "hook: warning: cannot stage accelerometer feature permission XML"
  fi
  if [ -n "$(tail -c 1 "$_sensor_hals" 2>/dev/null)" ] &&
     ! printf '\n' >> "$_sensor_hals"; then
    rm -f "$_sensor_vendor/lib64/$_sensor_hal_name" "$_sensor_policy_target" "$_sensor_perm_target"
    log "hook: experimental Latitude 7320 Sensors HAL library staged but not selected (cannot update hals.conf)"
    return 1
  fi
  if ! printf '%s\n' "$_sensor_hal_path" >> "$_sensor_hals"; then
    rm -f "$_sensor_vendor/lib64/$_sensor_hal_name" "$_sensor_policy_target" "$_sensor_perm_target"
    log "hook: experimental Latitude 7320 Sensors HAL library staged but not selected (cannot update hals.conf)"
    return 1
  fi
  GBOS_SENSOR_HAL_SELECTED=1
  GBOS_SENSOR_ROTATION_POLICY_SELECTED=1
  log "hook: experimental Latitude 7320 Sensors HAL and auto-rotation resource overlay selected; range and axis mapping remain provisional"
}
gbos_enable_latitude7320_sensors

# Adaptive brightness on the Latitude 7320 (needs the sensor HAL above for its "als" light sensor, and its writable
# vendor overlay). framework-res and Google's Lapis vendor overlay set config_automatic_brightness_available=false,
# so Android opened no light sensor (boot-13: mLightSensor=null, every BrightnessEvent lux=-1.0). Adds a signed
# static overlay that sets the flag to true (usb/display/gbos-latitude7320-brightness.apk, tools/build_brightness_overlay.sh)
# and a display config with the lux curve for the built-in panel (display port 0; Google ships ports 1-10 only).
# Google's own display_port_0.xml, should a build add one, is left alone. ADAPTIVE_BRIGHTNESS=0 in gbos.cfg skips both.
# The Settings toggle (screen_brightness_mode) keeps the user's choice; Google's desktop default is on.
gbos_enable_latitude7320_brightness() {
  GBOS_BRIGHTNESS_SELECTED=0
  _br_vendor=${NEWROOT:-/new}/vendor
  _br_apk=gbos-latitude7320-brightness.apk
  _br_apk_src=$G/display/$_br_apk
  _br_apk_dst=$_br_vendor/overlay/$_br_apk
  _br_ddc_src=$G/display/latitude7320_display_port_0.xml
  _br_ddc_dst=$_br_vendor/etc/displayconfig/display_port_0.xml
  if [ "${ADAPTIVE_BRIGHTNESS:-1}" = 0 ]; then
    log "hook: Latitude 7320 adaptive brightness disabled (ADAPTIVE_BRIGHTNESS=0)"
    return 0
  fi
  [ "${GBOS_SENSOR_HAL_SELECTED:-0}" = 1 ] || return 0   # not a Latitude 7320, or no light sensor: nothing to do
  if [ ! -s "$_br_apk_src" ] || [ ! -s "$_br_ddc_src" ]; then
    log "hook: Latitude 7320 adaptive brightness unavailable (missing $_br_apk_src or $_br_ddc_src)"
    return 0
  fi
  if ! cmp -s "$_br_apk_src" "$_br_apk_dst" &&
     { ! mkdir -p "$_br_vendor/overlay" || ! cp "$_br_apk_src" "$_br_apk_dst.part" ||
       ! chmod 0644 "$_br_apk_dst.part" || ! mv -f "$_br_apk_dst.part" "$_br_apk_dst"; }; then
    rm -f "$_br_apk_dst.part"
    log "hook: Latitude 7320 adaptive brightness NOT enabled (cannot stage $_br_apk in /vendor/overlay)"
    return 1
  fi
  GBOS_BRIGHTNESS_SELECTED=1
  if [ -e "$_br_ddc_dst" ] && ! cmp -s "$_br_ddc_src" "$_br_ddc_dst"; then
    log "hook: Latitude 7320 adaptive brightness enabled; Google's own display_port_0.xml kept (its curve applies)"
    return 0
  fi
  if ! cmp -s "$_br_ddc_src" "$_br_ddc_dst" &&
     { ! cp "$_br_ddc_src" "$_br_ddc_dst.part" || ! chmod 0644 "$_br_ddc_dst.part" ||
       ! mv -f "$_br_ddc_dst.part" "$_br_ddc_dst"; }; then
    rm -f "$_br_ddc_dst.part"
    log "hook: Latitude 7320 adaptive brightness enabled with Google's desktop curve (cannot stage display_port_0.xml)"
    return 0
  fi
  log "hook: Latitude 7320 adaptive brightness enabled (overlay $_br_apk, panel curve display_port_0.xml)"
}
gbos_enable_latitude7320_brightness

# Settings > System > Software update > "gbOS86 updates": a static overlay of Google's Settings (usb/display/
# gbos-updater-settings.apk, tools/build_settings_updater_overlay.sh) turns on the "additional system update" entry Settings
# keeps for device makers and points it at the gbOS86 Updater. Only with the updater installed; SETTINGS_UPDATER=0 skips it.
# /vendor/overlay is writable when the Latitude sensor step overlaid /vendor (above); otherwise a tmpfs takes its place with
# Google's overlays bound back in (as /vendor/apex below). Runs after the sensor step: its overlayfs would hide this tmpfs.
gbos_settings_updater_entry() {
  _su_dir=${NEWROOT:-/new}/vendor/overlay
  _su_apk=gbos-updater-settings.apk
  _su_src=$G/display/$_su_apk
  [ "${SETTINGS_UPDATER:-1}" = 0 ] && { log "hook: Settings updater entry disabled (SETTINGS_UPDATER=0)"; return 0; }
  [ -s "$G/gbos86-updater.apk" ] && [ -s "$_su_src" ] || return 0
  cmp -s "$_su_src" "$_su_dir/$_su_apk" && { log "hook: Settings updater entry in place"; return 0; }
  if ! { cp "$_su_src" "$_su_dir/$_su_apk.part" 2>/dev/null && mv -f "$_su_dir/$_su_apk.part" "$_su_dir/$_su_apk"; }; then
    rm -f "$_su_dir/$_su_apk.part" 2>/dev/null
    if ! { mkdir -p /tmp/vovl && mount --bind "$_su_dir" /tmp/vovl && mount -t tmpfs -o mode=0755 tmpfs "$_su_dir"; }; then
      log "hook: Settings updater entry NOT added (cannot make /vendor/overlay writable)"; return 1
    fi
    for _su_f in /tmp/vovl/*; do
      [ -f "$_su_f" ] || continue
      touch "$_su_dir/${_su_f##*/}" && mount --bind "$_su_f" "$_su_dir/${_su_f##*/}" \
        || log "hook: Settings updater entry: could not keep Google's overlay ${_su_f##*/}"
    done
    cp "$_su_src" "$_su_dir/$_su_apk" || { log "hook: Settings updater entry NOT added (copy failed)"; return 1; }
  fi
  chmod 0644 "$_su_dir/$_su_apk"
  log "hook: Settings updater entry added (Settings > System > Software update > gbOS86 updates; $_su_apk in /vendor/overlay)"
}
gbos_settings_updater_entry

# ChromeOS EC accelerometers (cros-ec-accel* via IIO_CROS_EC_SENSORS): Google's stock Desktop-IIO-Subhal
# handles them natively, but Lapis sets config_supportAutoRotation=false by default. Stage the signed static
# rotation-policy RRO into /vendor/overlay and mark GBOS_SENSOR_ROTATION_POLICY_SELECTED=1 so tablet_mode.sh
# unlocks auto-rotation.
gbos_enable_cros_ec_rotation_policy() {
  [ "${GBOS_SENSOR_ROTATION_POLICY_SELECTED:-0}" = 1 ] && return 0
  _cr_sys=${SYSFS:-/sys}
  _cr_found=
  for _cr_f in "$_cr_sys"/bus/iio/devices/iio:device*/name; do
    [ -f "$_cr_f" ] || continue
    case "$(cat "$_cr_f" 2>/dev/null)" in
      cros-ec-accel*) _cr_found=$(cat "$_cr_f" 2>/dev/null); break ;;
    esac
  done
  [ -n "$_cr_found" ] || return 0
  _cr_dir=${NEWROOT:-/new}/vendor/overlay
  _cr_apk=gbos-latitude7320-rotation-policy.apk
  _cr_src=$G/display/$_cr_apk
  if [ ! -s "$_cr_src" ]; then
    log "hook: ChromeOS EC accelerometer ($_cr_found) found, but missing $_cr_src"
    return 0
  fi
  if ! cmp -s "$_cr_src" "$_cr_dir/$_cr_apk" 2>/dev/null; then
    if ! { cp "$_cr_src" "$_cr_dir/$_cr_apk.part" 2>/dev/null && mv -f "$_cr_dir/$_cr_apk.part" "$_cr_dir/$_cr_apk"; }; then
      rm -f "$_cr_dir/$_cr_apk.part" 2>/dev/null
      if ! { mkdir -p /tmp/vovl-rot && mount --bind "$_cr_dir" /tmp/vovl-rot && mount -t tmpfs -o mode=0755 tmpfs "$_cr_dir"; }; then
        log "hook: ChromeOS EC auto-rotation overlay NOT added (cannot make /vendor/overlay writable)"
        return 1
      fi
      for _cr_o in /tmp/vovl-rot/*; do
        [ -f "$_cr_o" ] || continue
        touch "$_cr_dir/${_cr_o##*/}" && mount --bind "$_cr_o" "$_cr_dir/${_cr_o##*/}" \
          || log "hook: ChromeOS EC auto-rotation overlay: could not keep Google's overlay ${_cr_o##*/}"
      done
      cp "$_cr_src" "$_cr_dir/$_cr_apk" || { log "hook: ChromeOS EC auto-rotation overlay NOT added (copy failed)"; return 1; }
    fi
    chmod 0644 "$_cr_dir/$_cr_apk"
  fi
  GBOS_SENSOR_ROTATION_POLICY_SELECTED=1
  log "hook: ChromeOS EC accelerometer ($_cr_found) detected; auto-rotation policy overlay staged ($_cr_apk)"
}
gbos_enable_cros_ec_rotation_policy

# True on an Apple T2 Mac (PCI 106b:1801, e.g. MacBookAir8,1).
gbos_t2_mac() {
  for _t2_d in "${SYSFS:-/sys}"/bus/pci/devices/*; do
    [ -r "$_t2_d/vendor" ] && [ -r "$_t2_d/device" ] || continue
    case "$(cat "$_t2_d/vendor" 2>/dev/null):$(cat "$_t2_d/device" 2>/dev/null)" in
      0x106b:0x1801|0x106B:0x1801) return 0 ;;
    esac
  done
  return 1
}

# Real sleep on such a Mac (T2_SLEEP=auto or s3): what turns the screen on after S3. The kernel's "Power Button" input devices send
# KEY_WAKEUP after every sleep, and Google's list makes Android ignore them (its own laptops report the button twice). Here they are the
# only thing that tells Android about a wake, so they come off the list (ACPI_POWER_BUTTON=1, unless gbos.cfg itself names the button in
# IGNORE_INPUT_DEVICES); but first the kernel has to keep quiet when only an alarm of Android's woke it (many times an hour):
# button.user_wake_only, kernel/t2linux/patches/9102. Sets GBOS_T2_S3_WAKE=1 when it does.
gbos_t2_s3_wake() {
  GBOS_T2_S3_WAKE=
  case "${T2_SLEEP:-auto}" in auto|s3|deep) ;; *) return 0 ;; esac
  gbos_t2_mac || return 0
  _t2w=${SYSFS:-/sys}/module/button/parameters/user_wake_only
  [ -w "$_t2w" ] || return 0
  echo 1 > "$_t2w" 2>/dev/null || true
  case "$(cat "$_t2w" 2>/dev/null)" in Y|1) GBOS_T2_S3_WAKE=1 ;; *) return 0 ;; esac
  case "${IGNORE_INPUT_DEVICES:-}" in *"Power Button"*) ;; *) ACPI_POWER_BUTTON=1 ;; esac
}
gbos_t2_s3_wake

# Input devices Android should never open (gbos.cfg IGNORE_INPUT_DEVICES="name, name", exact names from
# /proc/bus/input/devices). A wireless mouse's receiver often has a full keyboard interface ("2.4G Receiver" 3554:fc06
# on the Latitude 7320 owner's mouse): Gboard then stays in its physical-keyboard mode and shows no on-screen keyboard,
# whatever show_ime_with_hard_keyboard says (boots 28 and 32, 2026-11-27). Google's /vendor/etc/excluded-input-devices.xml
# (InputManagerService reads it at start; Google lists "Power Button") gets a copy with the names added, bind-mounted
# from /dev (initramfs /tmp is gone after switch_root).
# ACPI_POWER_BUTTON=1 takes Google's "Power Button" entry out of that copy, for laptops whose power key only arrives on
# the ACPI button (PNP0C0C), such as the Yoga 7 2-in-1 14ILL10: without it the button does nothing.
gbos_ignore_input_devices() {
  [ -n "${IGNORE_INPUT_DEVICES:-}" ] || [ "${ACPI_POWER_BUTTON:-0}" = 1 ] || return 0
  _ii_dst=${NEWROOT:-/new}/vendor/etc/excluded-input-devices.xml
  _ii_dir=${GBOS_INPUT_IGNORE_DIR:-/dev/.gbos-input}
  if [ ! -f "$_ii_dst" ] || ! grep -q '</devices>' "$_ii_dst"; then
    log "hook: IGNORE_INPUT_DEVICES NOT applied (no $_ii_dst with <devices>)"; return 0
  fi
  mkdir -p "$_ii_dir" || { log "hook: IGNORE_INPUT_DEVICES NOT applied (cannot create $_ii_dir)"; return 0; }
  # A previous bind may still reference the last output inode.
  _ii_new=$_ii_dir/excluded-input-devices.xml.tmp
  _ii_list=
  printf '%s\n' "${IGNORE_INPUT_DEVICES:-}" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | awk 'NF && !seen[$0]++' > "$_ii_dir/names" || return 0
  while IFS= read -r _ii_n; do
    _ii_list="$_ii_list${_ii_list:+, }\"$(printf '%s' "$_ii_n" | sed 's/"/\\"/g')\""
  done < "$_ii_dir/names"
  sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g; s/.*/    <device name="&"\/>/' "$_ii_dir/names" > "$_ii_dir/entries" || return 0
  # Only edit the known line-oriented vendor format. A new layout must
  # never result in a partial file being bound over the original.
  _ii_keep=0
  [ "${ACPI_POWER_BUTTON:-0}" = 1 ] && _ii_keep=1
  if ! awk -v f="$_ii_dir/entries" -v keep="$_ii_keep" '
    /^[[:space:]]*<devices>[[:space:]]*$/ { if (opened++) exit 1 }
    /^[[:space:]]*<\/devices>[[:space:]]*$/ {
      if (!opened || closed++) exit 1
      while ((rc = getline line < f) > 0) if (!seen[line]) print line
      if (rc < 0) exit 1
    }
    opened && !closed && /^[[:space:]]*<device[[:space:]]/ {
      item=$0
      sub(/^[[:space:]]*/, "    ", item)
      sub(/[[:space:]]*$/, "", item)
      sub(/[[:space:]]*\/>$/, "/>", item)
      seen[item]=1
    }
    keep && opened && !closed && /^[[:space:]]*<device[[:space:]]+name="Power Button"[[:space:]]*\/>[[:space:]]*$/ { next }
    { print }
    END { if (opened != 1 || closed != 1) exit 1 }
  ' "$_ii_dst" > "$_ii_new"; then
    log "hook: input exclusions NOT applied (unexpected vendor XML or write error)"
    return 0
  fi
  if cmp -s "$_ii_dst" "$_ii_new"; then return 0; fi
  chmod 0644 "$_ii_new" || return 0
  mv -f "$_ii_new" "$_ii_dir/excluded-input-devices.xml" || return 0
  if mount --bind "$_ii_dir/excluded-input-devices.xml" "$_ii_dst"; then
    log "hook: input devices ignored by Android: ${_ii_list:-none added}"
    [ "$_ii_keep" = 0 ] || log "hook: ACPI power button no longer excluded"
  else
    log "hook: input exclusions NOT applied (bind mount failed)"
  fi
}
gbos_ignore_input_devices

# --- driverless NVIDIA GPU (tested by tools/test_nvidia_sleep.sh) ---
# gbOS86 has no NVIDIA driver, so a hybrid laptop's dGPU stays powered in D0: a Legion 5 Pro idled at ~38 W instead of ~19 W
# (issue 178). For an NVIDIA display device with no driver: unbind its HDMI audio function (its outputs cannot be driven anyway)
# and enable runtime PM on both functions and the port above. NVIDIA_SLEEP in gbos.cfg: auto (default, laptops only), 1, 0.
# SYSFS= and DEVSND= are only for tests.
gbos_nvidia_sleep() {
  _nv_sys=${SYSFS:-/sys}; _nv_snd=${DEVSND:-/dev/snd}
  case "${NVIDIA_SLEEP:-auto}" in
    0) return 0 ;;
    1) ;;
    *) case "$(cat "$_nv_sys/class/dmi/id/chassis_type" 2>/dev/null)" in 8|9|10|14|31|32) ;; *) return 0 ;; esac ;;
  esac
  for _nv_g in "$_nv_sys"/bus/pci/devices/*; do
    [ "$(cat "$_nv_g/vendor" 2>/dev/null)" = 0x10de ] || continue
    case "$(cat "$_nv_g/class" 2>/dev/null)" in 0x03*) ;; *) continue ;; esac
    [ -e "$_nv_g/driver" ] && continue
    for _nv_f in "${_nv_g%.*}".*; do
      case "$(cat "$_nv_f/class" 2>/dev/null)" in
        0x04*)
          for _nv_c in "$_nv_f"/sound/card*; do
            [ -e "$_nv_c" ] && [ -e "$_nv_f/driver" ] || continue
            _nv_n=${_nv_c##*card}
            echo "${_nv_f##*/}" > "$_nv_f/driver/unbind" 2>/dev/null \
              && rm -f "$_nv_snd/controlC$_nv_n" "$_nv_snd/pcmC${_nv_n}D"* "$_nv_snd/hwC${_nv_n}D"*
          done ;;
      esac
      [ -w "$_nv_f/power/control" ] && echo auto > "$_nv_f/power/control"
    done
    _nv_up=$(readlink -f "$_nv_g" 2>/dev/null); _nv_up=${_nv_up%/*}
    [ -w "$_nv_up/power/control" ] && echo auto > "$_nv_up/power/control"
    log "hook: NVIDIA GPU ${_nv_g##*/} has no driver: runtime power saving on (NVIDIA_SLEEP=0 to leave it)"
  done
}
# --- end driverless NVIDIA GPU ---
gbos_nvidia_sleep

gbos_sensor_ueventd

# Google's vendor modules are built for Google's kernel and cannot be loaded by the gbOS86 kernel.
# Use a tmpfs mounted directly over the vendor directory: a bind source in initramfs /tmp is removed
# by switch_root, allowing ueventd to see the incompatible modules again.
. $G/mask_vendor_modules.sh
gbos_mask_vendor_modules || true

gbos_configure_boot_debug() {
  GBOS_LOGCAT_START=
  GBOS_DEBUG_DIAGNOSTIC_START=
  GBOS_DRM_DEBUG_STOP=
  # Tags left out of the logcat files (filterspecs, so logd and the crash buffer still have them): pixel-thermal logs every sensor
  # read at INFO (10,085 lines, 13% of boot 19's logcat), and keystore2 logs the same RKP/TEE failures (no Trusty here) at ERROR
  # (940 lines). LOGCAT_FULL=1 in gbos.cfg keeps both.
  GBOS_LOGCAT_FILTER=' pixel-thermal:W keystore2:F'
  [ "${LOGCAT_FULL:-0}" = 1 ] && GBOS_LOGCAT_FILTER=
  if [ "${DEBUG_LOGS:-0}" = 1 ]; then
    GBOS_LOGCAT_START='    start gbos_logcat
    start gbos_logcat_boot'
    GBOS_DEBUG_DIAGNOSTIC_START='    start gbos_audiodiag
    start gbos_displaydiag
    start gbos_aidiag'
    GBOS_DRM_DEBUG_STOP='    write /sys/module/drm/parameters/debug 0'
  fi
}

# App Cast (phone app streaming) attestation capture, default off. APPCAST_DEBUG=1 in gbos.cfg starts
# gbos_appcast_log (its own filterspec, so GBOS_LOGCAT_FILTER's keystore2:F does not suppress it) and
# raises the multidevice/attestation tags to VERBOSE, so the certificate-chain failure lands in
# logs/boot-$N/appcast.txt. See docs/superpowers/specs/2026-12-03-appcast-attestation-design.md.
gbos_configure_appcast_debug() {
  GBOS_APPCAST_START=
  GBOS_APPCAST_PROPS=
  if [ "${APPCAST_DEBUG:-0}" = 1 ]; then
    GBOS_APPCAST_START='    start gbos_appcast_log'
    GBOS_APPCAST_PROPS='    setprop persist.log.tag.MultideviceSync VERBOSE
    setprop persist.log.tag.Phenotype VERBOSE
    setprop persist.log.tag.keystore2 VERBOSE
    setprop persist.log.tag.RemoteProvisioning VERBOSE
    setprop persist.log.tag.IRPC VERBOSE'
  fi
}

# Google's init.lapis.rc writes its own laptop's CPU power limits on every boot ("on init": PL1 25 W and
# PL2 55 W to intel-rapl:0 and intel-rapl-mmio:0, plus a TCC offset). gbOS never runs on a Lapis: on the
# Latitude 7320 (a 7-15 W i7-1180G7) those writes landed after the RAPL drivers loaded (boot-8), and on
# 45 W laptops they would lower the limit. Copy the file without those writes so the firmware's own
# limits stay in force. $1 = source rc, $2 = filtered copy.
gbos_filter_lapis_power_limits() {
  grep -v -E '^[[:space:]]*write[[:space:]]+/sys/(class/powercap/[^[:space:]]+/constraint_[0-9]+_(power_limit_uw|time_window_us)|devices/[^[:space:]]+/tcc_offset_degree_celsius)[[:space:]]' "$1" > "$2"
}

# Monitoring-only thermal config for the Dell Latitude 7320 Detachable (usb/thermal/): the Pixel thermal
# HAL otherwise uses Google's Lapis profile, whose zones (TSR0-TSR4) do not exist here. $1 = new root,
# $2 = config file, $3 = DMI product name (tests). Installs over both paths the HAL may read.
gbos_latitude_thermal_config() {
  _tc_root=$1; _tc_cfg=$2; _tc_product=$3
  [ "$_tc_product" = "Latitude 7320 Detachable" ] || return 1
  [ -s "$_tc_cfg" ] || { log "hook: Latitude thermal config missing ($_tc_cfg)"; return 1; }
  _tc_done=0
  for _tc_dst in "$_tc_root/vendor/etc/thermal/lapis/thermal_info_config.json" "$_tc_root/vendor/etc/thermal_info_config.json"; do
    [ -f "$_tc_dst" ] && mount --bind "$_tc_cfg" "$_tc_dst" && _tc_done=$((_tc_done + 1))
  done
  [ "$_tc_done" -gt 0 ] && log "hook: Latitude 7320 thermal config installed ($_tc_done path(s))"
}

# --- thermal HAL config (tested by tools/test_power.sh) ---
# Every other machine: the Pixel thermal HAL reads Google's Lapis profile (zones TSR0-TSR4, which do not exist here) or an empty
# default, so Android knows no temperature at all. Give it the CPU package sensor when the kernel has one (x86_pkg_temp_thermal,
# loaded by hwdetect.sh's long-modalias match: a thermal zone of type x86_pkg_temp). Report only: every threshold is NAN, so Android
# never throttles or powers off because of it (Intel CPUs run at 95-100 C under load by design); the CPU's own thermal control stays
# in charge. Nothing without the zone: the HAL rejects a config whose sensor it cannot find. Ported from itakosu55/gbos-x86-dynabook
# cba560b. THERMAL= is only for tests.
gbos_thermal_config() {
  for _tz in "${THERMAL:-/sys/class/thermal}"/thermal_zone*; do
    [ "$(cat "$_tz/type" 2>/dev/null)" = x86_pkg_temp ] || continue
    cat <<'JSON'
{
    "Comment": "gbOS86 (usb/hook.sh): CPU package temperature from x86_pkg_temp_thermal, reported only (no thresholds)",
    "Sensors": [
        {
            "Name": "x86_pkg_temp",
            "Type": "CPU",
            "HotThreshold": ["NAN", "NAN", "NAN", "NAN", "NAN", "NAN", "NAN"],
            "Multiplier": 0.001,
            "Monitor": false
        }
    ]
}
JSON
    return 0
  done
  return 1
}
# --- end thermal HAL config ---
# $1 = new root. THERMAL_CONFIG=0 in gbos.cfg keeps Google's files. Same two paths as gbos_latitude_thermal_config.
# (THERMAL_HAL is the other switch: 1 replaces Google's thermal HAL itself, gbos_thermal_hal_select.)
gbos_generic_thermal_config() {
  [ "${THERMAL_CONFIG:-1}" = 0 ] && { log "hook: thermal HAL: Google's config kept (THERMAL_CONFIG=0)"; return 0; }
  if ! gbos_thermal_config > /tmp/thermal_info_config.json; then
    log "hook: thermal HAL: no x86_pkg_temp thermal zone (zones: $(cat /sys/class/thermal/thermal_zone*/type 2>/dev/null | tr '\n' ' ')), Google's config kept"
    return 0
  fi
  _gt_done=0
  for _gt_dst in "$1/vendor/etc/thermal/lapis/thermal_info_config.json" "$1/vendor/etc/thermal_info_config.json"; do
    [ -f "$_gt_dst" ] && mount --bind /tmp/thermal_info_config.json "$_gt_dst" && _gt_done=$((_gt_done + 1))
  done
  log "hook: thermal HAL: CPU package sensor x86_pkg_temp, report only ($_gt_done path(s))"
}
# Open thermal HAL (thermal/ in the repo, usb/gbos_thermal_hal on the stick), off unless THERMAL_HAL=1 in gbos.cfg. Google's Pixel
# thermal HAL reads zones that don't exist on a PC and retried thousands of times per boot (HANDOFF.md 2026-12-03). The open
# one answers from /sys/class/thermal and stays quiet when there is nothing to read. Both register android.hardware.thermal.
# IThermal/default, so Google's service is switched off by emptying its .rc (gbos_thermal_hal_hide_google). Not a bind over
# the binary: that .rc service has no seclabel and a stick file has no domain transition, so ours gets an explicit one, as soft_gk does.
# gbos_thermal_hal_select sets GBOS_THERMAL_HAL_RC (the gbos.rc service block) and leaves it empty when Google's HAL stays.
gbos_thermal_hal_select() {
  GBOS_THERMAL_HAL_RC=
  [ "${THERMAL_HAL:-0}" = 1 ] || { log "hook: thermal HAL: Google's (THERMAL_HAL=0)"; return 0; }
  if [ ! -x "$G/gbos_thermal_hal" ]; then
    log "hook: THERMAL_HAL=1 but gbos/gbos_thermal_hal is missing or not executable: Google's thermal HAL stays"
    return 0
  fi
  GBOS_THERMAL_HAL_RC="# Open thermal HAL (thermal/thermal_hal.cpp) in place of Google's vendor.thermal-hal (hidden below).
service gbos_thermal_hal /postinstall/gbos/gbos_thermal_hal
    class hal
    user system
    group system
    priority -10
    seclabel u:r:hal_thermal_default:s0
    interface aidl android.hardware.thermal.IThermal/default"
  log "hook: thermal HAL: open gbos_thermal_hal selected (THERMAL_HAL=1)"
}
# $1 = new root. Empties Google's thermal-service rc (its service and the property trigger that starts it).
gbos_thermal_hal_hide_google() {
  [ -n "${GBOS_THERMAL_HAL_RC:-}" ] || return 0
  : > /tmp/empty.rc
  if mount --bind /tmp/empty.rc "$1/vendor/etc/init/android.hardware.thermal-service.pixel.rc"; then
    log "hook: thermal HAL: Google's android.hardware.thermal-service.pixel not started"
  else
    log "hook: thermal HAL: cannot hide Google's thermal-service rc, both HALs will try to register IThermal/default"
  fi
}

gbos_configure_kvm_trace() {
  GBOS_KVM_TRACE_SETUP=
  GBOS_KVM_TRACE_ON=
  GBOS_KVM_TRACE_STOP=
  if [ "${KVM_TRACE:-0}" = 1 ]; then
    GBOS_KVM_TRACE_SETUP='    write /sys/kernel/tracing/buffer_size_kb 8192
    write /sys/kernel/tracing/events/kvm/kvm_inj_exception/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_emulate_insn/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_userspace_exit/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_exit/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_pio/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_mmio/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_hypercall/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_fast_mmio/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_inj_virq/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_pic_set_irq/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_ioapic_set_irq/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_msi_set_irq/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_set_irq/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_apic_accept_irq/enable 1'
    GBOS_KVM_TRACE_ON='    write /sys/kernel/tracing/tracing_on 1'
    GBOS_KVM_TRACE_STOP='    write /sys/kernel/tracing/tracing_on 0'
  fi
}

# --- software rendering for GPUs Google's image has no driver for (AMD) -- gbos_gpu_* functions ---
# Google's image renders through ANGLE -> Vulkan, and its only Vulkan driver is Intel's ANV (/vendor/lib64/hw/vulkan.intel.so);
# buffers come from minigbm (gralloc, /vendor/lib64/libminigbm_gralloc.so), which has no amdgpu backend. On a laptop whose GPU
# is not Intel's, "software GPU" mode swaps in (a) SwiftShader, a CPU Vulkan driver, over vulkan.intel.so (ro.hardware.vulkan=intel
# keeps working, no prop change) and (b) a gralloc whose generic linear-buffer backend answers to DRM driver "amdgpu" and which
# lets the CPU driver lock any buffer (tools/patch_gralloc_amdgpu.py; likewise libgbm.so, tools/patch_libgbm_amdgpu.py).
# GPU_SOFTWARE in gbos.cfg: auto (default: only when no Intel GPU is present and another GPU driver is bound, or Intel Gen <= 8
# which lacks Vulkan support in Google's image), 1 (force, even on Intel), 0 (never). SYSFS= and NEWROOT= are only for tools/test_gpu_select.sh.
GBOS_GRALLOC_SHA=d48536951fd0e9643e71a5c8843e90833ce3e212e182782185470e2fbbfad673
GBOS_LIBGBM_SHA=64a0f2537a5917822cb3f538dc74229e7ccf4ca45a30265bb97f742678ba294e
# vulkan.intel.so is replaced whole (nothing of it is reused), so every Google build's copy is listed: 16833189, 17068098.
# tools/port_build.py checks these three against a new build (FAIL when the new copy is not listed).
GBOS_VKINTEL_SHA="5c687450523ea9ed9e8d4d9cc98ef4fef6c8d592d46db4bf425ad571dc6f7c73 1fd3a1230c4bbd3815d958d305548b7dd2d74f6ad84e7dfa6f96819352dfa5b3"
# "cardN driver" per DRM card (connectors like card0-eDP-1 are skipped); driver "none" = no driver bound.
gbos_gpu_cards() {
  for c in ${SYSFS:-/sys}/class/drm/card*; do
    [ -e "$c" ] || continue
    case ${c##*/} in card*-*) continue;; esac
    d=$(readlink $c/device/driver 2>/dev/null); d=${d##*/}
    echo "${c##*/} ${d:-none}"
  done
}
# A driver that really drives a GPU, as opposed to the firmware framebuffer (simpledrm) or the virtual test driver (vkms).
gbos_gpu_real() { case "$1" in none|simpledrm|simple-framebuffer|efifb|vesafb|vkms) return 1;; esac; return 0; }
# PCI display controllers (class 0x03xxxx) by vendor: "yes" when one is Intel's.
gbos_gpu_intel_pci() {
  for d in ${SYSFS:-/sys}/bus/pci/devices/*; do
    [ -e "$d/class" ] || continue
    case "$(cat $d/class)" in 0x03*) [ "$(cat $d/vendor)" = 0x8086 ] && return 0;; esac
  done
  return 1
}
# Checks if an Intel GPU has native Vulkan hardware support in Google's image (Gen 9 Skylake+).
# Older Intel GPUs (Gen 8 Broadwell, Haswell, Valleyview, Cherryview, Ivy Bridge, Sandy Bridge)
# are rejected by Google's vulkan.intel.so (devinfo->ver < 9) and must fall back to SwiftShader.
gbos_gpu_intel_has_vulkan() {
  [ "${1:-}" = xe ] && return 0

  # Check kernel dmesg for integrated display version (< 9 is Gen 8 or older)
  _ver=$(dmesg 2>/dev/null | grep -m1 -o 'integrated display version [0-9]*' | awk '{print $4}')
  if [ -n "$_ver" ] && [ "$_ver" -lt 9 ] 2>/dev/null; then return 1; fi
  if dmesg 2>/dev/null | grep -qiE 'Found (broadwell|haswell|ivybridge|sandybridge|valleyview|cherryview)'; then return 1; fi

  # Check PCI device IDs of Intel display controllers (legacy Gen <= 8)
  for _d in ${SYSFS:-/sys}/bus/pci/devices/*; do
    [ -e "$_d/class" ] || continue
    case "$(cat "$_d/class" 2>/dev/null)" in 0x03*)
      [ "$(cat "$_d/vendor" 2>/dev/null)" = 0x8086 ] || continue
      _dev=$(cat "$_d/device" 2>/dev/null | tr '[A-Z]' '[a-z]')
      case "$_dev" in
        0x16*) return 1;; # Broadwell Gen 8
        0x04*|0x0a*|0x0c*|0x0d*) return 1;; # Haswell Gen 7.5
        0x0f*|0x22*) return 1;; # Valleyview / Cherryview
        0x015*|0x016*) return 1;; # Ivy Bridge Gen 7
        0x010*|0x011*|0x012*) return 1;; # Sandy Bridge Gen 6
      esac
      ;;
    esac
  done
  return 0
}
# Sets GPU_SW=1 (software rendering wanted) or 0 and logs why. $1 = seconds to wait for a non-Intel driver to bind.
gbos_gpu_decide() {
  GPU_SW=0
  case "${GPU_SOFTWARE:-auto}" in
    0) log "hook: software rendering: off (GPU_SOFTWARE=0)"; return 0;;
    1) GPU_SW=1; log "hook: software rendering: on (GPU_SOFTWARE=1, forced)"; return 0;;
  esac
  w=0; real=; intel=
  while :; do
    real=; intel=
    for e in $(gbos_gpu_cards | tr ' ' ','); do
      drv=${e#*,}
      case "$drv" in i915|xe) intel=$drv;; *) gbos_gpu_real "$drv" && real="$real ${e%%,*}:$drv";; esac
    done
    # Intel (bound, or at least present on the PCI bus): check if supported by image Vulkan driver (Gen 9+)
    if [ -n "$intel" ]; then
      if gbos_gpu_intel_has_vulkan "$intel"; then
        log "hook: software rendering: off (auto; Intel GPU driver $intel bound, Gen 9+ hardware Vulkan supported)"
        return 0
      else
        GPU_SW=1
        log "hook: software rendering: on (auto; Intel GPU driver $intel bound, but Gen <= 8 lacks Vulkan in image; hasvk or SwiftShader)"
        return 0
      fi
    fi
    if gbos_gpu_intel_pci; then
      if gbos_gpu_intel_has_vulkan ""; then
        log "hook: software rendering: off (auto; Intel display controller present)"
        return 0
      else
        GPU_SW=1
        log "hook: software rendering: on (auto; Intel display controller present, but Gen <= 8 lacks Vulkan in image; using SwiftShader)"
        return 0
      fi
    fi
    [ -n "$real" ] && break
    [ $w -ge ${1:-0} ] && break
    sleep 1; w=$((w+1))
  done
  if [ -n "$real" ]; then
    GPU_SW=1; log "hook: software rendering: on (auto; no Intel GPU, DRM:$real, after ${w}s)"
  else
    log "hook: software rendering: off (auto; no DRM GPU driver bound after ${w}s; cards: $(gbos_gpu_cards | tr '\n' ';'))"
  fi
}
# Bind patched/$2 over $3 when it exists and $3 is the exact original ($4 = its sha256). $1 = what it is, for the log.
gbos_gpu_bind() {
  if [ ! -f "$G/patched/$2" ]; then log "hook: software rendering: gbos/patched/$2 missing ($1 not replaced; stick too old?)"; return 1; fi
  case " $4 " in *" $(sha256sum "$3" | cut -d' ' -f1) "*) ;; *) false;; esac || { log "hook: software rendering: $1 NOT replaced (unexpected original, new Google build?)"; return 1; }
  mount --bind "$G/patched/$2" "$3" && log "hook: software rendering: $1 replaced" || { log "hook: software rendering: $1 bind FAILED"; return 1; }
}
# radv, hasvk or swiftshader: which Vulkan driver to use (GPU_VULKAN=radv|hasvk|swiftshader forces one). auto = RADV when the stick has
# it and amdgpu is bound; hasvk (Mesa's Vulkan driver for Intel Gen 7/7.5/8: Haswell, Broadwell; tools/radv-android/build.sh with
# VK=intel_hasvk) when the stick has it and i915 drives an Intel GPU older than Gen 9; otherwise SwiftShader.
gbos_gpu_vulkan() {
  case "${GPU_VULKAN:-auto}" in
    swiftshader|radv|hasvk) echo "$GPU_VULKAN"; return 0;;
  esac
  if [ -f "$G/patched/vulkan.radv.so" ] && gbos_gpu_cards | grep -q ' amdgpu$'; then echo radv
  elif [ -f "$G/patched/vulkan.hasvk.so" ] && gbos_gpu_cards | grep -q ' i915$' && ! gbos_gpu_intel_has_vulkan i915; then echo hasvk
  else echo swiftshader; fi
}
# (a) gralloc: minigbm gets a backend for DRM driver "amdgpu" (linear dumb buffers); libgbm (camera/codec HALs) likewise.
# (b) SwiftShader over the Intel Vulkan driver. Without (a) or (b) nothing can draw, so any failure there cancels the prop changes.
gbos_gpu_enable() {
  V=${NEWROOT:-/new}/vendor
  gbos_gpu_bind "gralloc (libminigbm_gralloc, amdgpu backend)" libminigbm_gralloc.amdgpu.so $V/lib64/libminigbm_gralloc.so $GBOS_GRALLOC_SHA || GPU_SW=0
  gbos_gpu_bind "libgbm (amdgpu backend)" libgbm.amdgpu.so $V/lib64/libgbm.so $GBOS_LIBGBM_SHA
  # RADV or hasvk (Mesa, real GPU; see gbos_gpu_vulkan) when chosen and bindable; otherwise SwiftShader. GPU_VK says which one draws
  # (the CPU stays on Google's power default unless it is SwiftShader; only SwiftShader counts as software rendering for the UI:
  # ro.gbos.software_rendering below, optimize.sh turns the animations off only then; issue 53). GPU_VULKAN in gbos.cfg: auto
  # (default), radv, hasvk, swiftshader.
  GPU_VK=
  case "$(gbos_gpu_vulkan)" in
    radv) gbos_gpu_bind "Vulkan driver (RADV, AMD GPU)" vulkan.radv.so $V/lib64/hw/vulkan.intel.so "$GBOS_VKINTEL_SHA" && GPU_VK=radv;;
    hasvk) gbos_gpu_bind "Vulkan driver (hasvk, Intel Gen 7.5/8 GPU)" vulkan.hasvk.so $V/lib64/hw/vulkan.intel.so "$GBOS_VKINTEL_SHA" && GPU_VK=hasvk;;
  esac
  if [ -z "$GPU_VK" ]; then
    gbos_gpu_bind "Vulkan driver (SwiftShader, CPU)" vulkan.swiftshader.so $V/lib64/hw/vulkan.intel.so "$GBOS_VKINTEL_SHA" && GPU_VK=swiftshader || GPU_SW=0
  fi
}
# Detect whether an active DRM connector on an xe-driven GPU advertises HDR10 (ST.2084) or HLG in its EDID
# (handles both standard CTA-861 0x02 extension blocks and DisplayID 0x70 -> CTA 0x81 blocks, e.g. OLED eDP panels).
# HDR_DISPLAY in gbos.cfg: 0 (default, SDR as before), auto (HDR when the EDID advertises it), 1 (force persistent HDR),
# dynamic (on-demand SDR<->HDR). Opt-in: persistent HDR washes out SDR content on some panels and needs the xe patches in the kernel.
gbos_edid_has_hdr() {
  [ -r "$1" ] || return 1
  od -An -v -tu1 "$1" 2>/dev/null | awk '
    { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
    function check_cta(s, e,   p, tag, len, eotf) {
      p = s
      while (p < e) {
        tag = int(b[p] / 32); len = b[p] % 32
        if (len == 0 && b[p] == 0) break
        if (tag == 7 && len >= 2 && p + 2 < e && b[p + 1] == 6) {
          eotf = b[p + 2]
          if (int(eotf / 4) % 4 != 0) return 1
        }
        p += 1 + len
      }
      return 0
    }
    END {
      if (n < 256) exit 1
      for (blk = 128; blk + 128 <= n; blk += 128) {
        if (b[blk] == 2 && b[blk + 2] >= 4 && b[blk + 2] <= 127) {
          if (check_cta(blk + 4, blk + b[blk + 2])) exit 0
        } else if (b[blk] == 112) {
          dend = blk + 5 + b[blk + 2]
          if (dend > blk + 127) dend = blk + 127
          d = blk + 5
          while (d + 3 <= dend) {
            dtag = b[d]; dlen = b[d + 2]
            if (dtag == 129 && d + 3 + dlen <= dend) {
              if (check_cta(d + 3, d + 3 + dlen)) exit 0
            }
            if (dtag == 0 && dlen == 0) break
            d += 3 + dlen
          }
        }
      }
      exit 1
    }
  '
}
gbos_xe_connected_edids() { # [--edp-only]
  _xe_edp_only=0
  [ "${1:-}" = "--edp-only" ] && _xe_edp_only=1
  for _hc in $(gbos_gpu_cards | awk '$2 == "xe" { print $1 }'); do
    for _hconn in ${SYSFS:-/sys}/class/drm/${_hc}-eDP-* ${SYSFS:-/sys}/class/drm/${_hc}-*; do
      [ -e "$_hconn/edid" ] || continue
      case "${_hconn##*/}" in
        *-eDP-*) ;;
        *) [ "$_xe_edp_only" = 1 ] && continue ;;
      esac
      if [ -f "$_hconn/status" ] && [ "$(cat "$_hconn/status" 2>/dev/null)" != connected ]; then
        continue
      fi
      echo "$_hconn/edid"
    done
  done | awk '!seen[$0]++'
}
gbos_gpu_has_hdr_display() {
  [ "${GPU_SW:-0}" = 1 ] && return 1
  case "${HDR_DISPLAY:-0}" in
    0|false) return 1;;
    1|true|dynamic)
      gbos_gpu_cards 2>/dev/null | awk '$2 == "xe" { found=1 } END { exit !found }'
      return $?;;
  esac
  for _hed in $(gbos_xe_connected_edids); do
    if gbos_edid_has_hdr "$_hed"; then
      return 0
    fi
  done
  return 1
}
# Shared AWK library: Bradford chromatic adaptation to D65 and 3x3 linear BT.2020 -> Panel Primaries CTM
# formatted as 9 comma-separated 1e-6 micro-unit integers (each row summing to 1000000 for neutral white).
gbos_bt2020_to_panel_awk_lib() {
  cat <<'EOF_HDR_AWK'
    function mat3_mul(A, B, C,   r, c, k) {
      for (r = 0; r < 3; r++)
        for (c = 0; c < 3; c++)
          C[r*3+c] = A[r*3]*B[c] + A[r*3+1]*B[3+c] + A[r*3+2]*B[6+c]
    }
    function mat3_vec(A, v, o,   r) {
      for (r = 0; r < 3; r++)
        o[r] = A[r*3]*v[0] + A[r*3+1]*v[1] + A[r*3+2]*v[2]
    }
    function mat3_inv(A, Inv,   det) {
      Inv[0] =  (A[4]*A[8] - A[5]*A[7])
      Inv[1] = -(A[1]*A[8] - A[2]*A[7])
      Inv[2] =  (A[1]*A[5] - A[2]*A[4])
      Inv[3] = -(A[3]*A[8] - A[5]*A[6])
      Inv[4] =  (A[0]*A[8] - A[2]*A[6])
      Inv[5] = -(A[0]*A[5] - A[2]*A[3])
      Inv[6] =  (A[3]*A[7] - A[4]*A[6])
      Inv[7] = -(A[0]*A[7] - A[1]*A[6])
      Inv[8] =  (A[0]*A[4] - A[1]*A[3])
      det = A[0]*Inv[0] + A[1]*Inv[3] + A[2]*Inv[6]
      if (det > -1e-9 && det < 1e-9) return 0
      for (r = 0; r < 9; r++) Inv[r] /= det
      return 1
    }
    function bradford_to_d65(Msrc, Ws, Md65,   B, Bi, Wd, cs, cd, D, T1, BA, i) {
      B[0]= 0.8951; B[1]= 0.2664; B[2]=-0.1614
      B[3]=-0.7502; B[4]= 1.7135; B[5]= 0.0367
      B[6]= 0.0389; B[7]=-0.0685; B[8]= 1.0296
      if (!mat3_inv(B, Bi)) return 0
      Wd[0] = 0.3127 / 0.3290; Wd[1] = 1.0; Wd[2] = (1.0 - 0.3127 - 0.3290) / 0.3290
      mat3_vec(B, Ws, cs)
      mat3_vec(B, Wd, cd)
      if (cs[0] <= 1e-6 || cs[1] <= 1e-6 || cs[2] <= 1e-6) return 0
      for (i = 0; i < 9; i++) D[i] = 0
      D[0] = cd[0] / cs[0]; D[4] = cd[1] / cs[1]; D[8] = cd[2] / cs[2]
      mat3_mul(Bi, D, T1)
      mat3_mul(T1, B, BA)
      mat3_mul(BA, Msrc, Md65)
      return 1
    }
    function primaries_to_xyz(rx, ry, gx, gy, bx, by, wx, wy, M, Ws,   V, Vi, S) {
      if (ry <= 0.02 || gy <= 0.02 || by <= 0.02 || wy <= 0.02) return 0
      V[0] = rx / ry; V[1] = gx / gy; V[2] = bx / by
      V[3] = 1.0;     V[4] = 1.0;     V[5] = 1.0
      V[6] = (1.0 - rx - ry) / ry; V[7] = (1.0 - gx - gy) / gy; V[8] = (1.0 - bx - by) / by
      Ws[0] = wx / wy; Ws[1] = 1.0; Ws[2] = (1.0 - wx - wy) / wy
      if (!mat3_inv(V, Vi)) return 0
      mat3_vec(Vi, Ws, S)
      if (S[0] <= 0.01 || S[1] <= 0.01 || S[2] <= 0.01) return 0
      M[0] = V[0]*S[0]; M[1] = V[1]*S[1]; M[2] = V[2]*S[2]
      M[3] = V[3]*S[0]; M[4] = V[4]*S[1]; M[5] = V[5]*S[2]
      M[6] = V[6]*S[0]; M[7] = V[7]*S[1]; M[8] = V[8]*S[2]
      return 1
    }
    function bt2020_to_panel_micro(Mp_d65,   M2020, W2, Mpi, C, q, i, r, s) {
      if (!primaries_to_xyz(0.708, 0.292, 0.170, 0.797, 0.131, 0.046, 0.3127, 0.3290, M2020, W2)) return ""
      if (!mat3_inv(Mp_d65, Mpi)) return ""
      mat3_mul(Mpi, M2020, C)
      for (i = 0; i < 9; i++) {
        if (C[i] < -4.0 || C[i] > 4.0) return ""
        q[i] = int(C[i] * 1000000.0 + (C[i] >= 0 ? 0.5 : -0.5))
      }
      for (r = 0; r < 3; r++) {
        s = q[r*3] + q[r*3+1] + q[r*3+2]
        q[r*3+r] += (1000000 - s)
      }
      return sprintf("%d,%d,%d,%d,%d,%d,%d,%d,%d", q[0], q[1], q[2], q[3], q[4], q[5], q[6], q[7], q[8])
    }
EOF_HDR_AWK
}
# Compute 3x3 BT.2020 -> EDID Block 0 native primaries matrix (9 micro-unit ints) from a binary EDID file.
gbos_edid_bt2020_ctm() {
  [ -r "$1" ] || return 1
  od -An -v -tu1 "$1" 2>/dev/null | awk "$(gbos_bt2020_to_panel_awk_lib)"'
    { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
    END {
      if (n < 128) exit 1
      if (b[0] != 0 || b[1] != 255 || b[2] != 255 || b[3] != 255 ||
          b[4] != 255 || b[5] != 255 || b[6] != 255 || b[7] != 0) exit 1
      rx = (b[27] * 4 + int(b[25] / 64) % 4) / 1024.0
      ry = (b[28] * 4 + int(b[25] / 16) % 4) / 1024.0
      gx = (b[29] * 4 + int(b[25] /  4) % 4) / 1024.0
      gy = (b[30] * 4 + (b[25] % 4))         / 1024.0
      bx = (b[31] * 4 + int(b[26] / 64) % 4) / 1024.0
      by = (b[32] * 4 + int(b[26] / 16) % 4) / 1024.0
      wx = (b[33] * 4 + int(b[26] /  4) % 4) / 1024.0
      wy = (b[34] * 4 + (b[26] % 4))         / 1024.0
      area = (rx - bx) * (gy - by) - (gx - bx) * (ry - by)
      if (area < 0) area = -area
      if (area < 0.04) exit 1
      if (!primaries_to_xyz(rx, ry, gx, gy, bx, by, wx, wy, Msrc, Ws)) exit 1
      if (!bradford_to_d65(Msrc, Ws, Md65)) exit 1
      out = bt2020_to_panel_micro(Md65)
      if (out == "") exit 1
      print out
    }
  '
}
# Parse an ICC v2/v4 or Windows Advanced Color (MHC2) .icc/.icm profile into shell-safe lines:
#   CTM=<9 comma-separated micro-ints>
#   MAX_NITS=<float>
#   SDR_NITS=<float>
gbos_icc_parse() {
  [ -r "$1" ] || return 1
  od -An -v -tu1 "$1" 2>/dev/null | awk "$(gbos_bt2020_to_panel_awk_lib)"'
    { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
    function u32(p) {
      return ((b[p] * 256 + b[p+1]) * 256 + b[p+2]) * 256 + b[p+3]
    }
    function s15f16(p,   v) {
      v = u32(p)
      if (v >= 2147483648.0) v -= 4294967296.0
      return v / 65536.0
    }
    function sig4(p) {
      return sprintf("%c%c%c%c", b[p], b[p+1], b[p+2], b[p+3])
    }
    END {
      if (n < 132 || sig4(36) != "acsp") exit 1
      tcnt = u32(128)
      if (tcnt < 1 || tcnt > 256 || 132 + tcnt * 12 > n) exit 1
      has_r = 0; has_g = 0; has_b = 0; lumi_y = 0; mhc_peak = 0
      for (t = 0; t < tcnt; t++) {
        tp = 132 + t * 12
        tsig = sig4(tp); toff = u32(tp + 4); tsz = u32(tp + 8)
        if (toff + tsz > n || tsz < 12) continue
        ttype = sig4(toff)
        if (tsig == "rXYZ" && ttype == "XYZ " && tsz >= 20) {
          rx = s15f16(toff + 8); ry = s15f16(toff + 12); rz = s15f16(toff + 16); has_r = 1
        } else if (tsig == "gXYZ" && ttype == "XYZ " && tsz >= 20) {
          gx = s15f16(toff + 8); gy = s15f16(toff + 12); gz = s15f16(toff + 16); has_g = 1
        } else if (tsig == "bXYZ" && ttype == "XYZ " && tsz >= 20) {
          bx = s15f16(toff + 8); by = s15f16(toff + 12); bz = s15f16(toff + 16); has_b = 1
        } else if (tsig == "lumi" && ttype == "XYZ " && tsz >= 20) {
          lumi_y = s15f16(toff + 12)
        } else if (tsig == "MHC2" && ttype == "MHC2" && tsz >= 20) {
          mhc_peak = s15f16(toff + 16)
        }
      }
      got = 0
      if (has_r && has_g && has_b) {
        Msrc[0] = rx; Msrc[1] = gx; Msrc[2] = bx
        Msrc[3] = ry; Msrc[4] = gy; Msrc[5] = by
        Msrc[6] = rz; Msrc[7] = gz; Msrc[8] = bz
        Ws[0] = rx + gx + bx; Ws[1] = ry + gy + by; Ws[2] = rz + gz + bz
        if (Ws[1] > 0.5 && Ws[1] < 1.5 && bradford_to_d65(Msrc, Ws, Md65)) {
          ctm = bt2020_to_panel_micro(Md65)
          if (ctm != "") { printf "CTM=%s\n", ctm; got = 1 }
        }
      }
      if (mhc_peak > 80.0 && mhc_peak <= 10000.0) {
        printf "MAX_NITS=%.3f\n", mhc_peak; got = 1
        if (lumi_y > 50.0 && lumi_y < mhc_peak * 0.95)
          printf "SDR_NITS=%.3f\n", lumi_y
      } else if (lumi_y > 100.0 && lumi_y <= 10000.0) {
        printf "MAX_NITS=%.3f\n", lumi_y; got = 1
      }
      exit (got ? 0 : 1)
    }
  '
}
gbos_hdr_find_icc() {
  _hfi_dir=${GBOS_HDR_ICC_DIR:-${G:-/gbos/gbos}}
  if [ -n "${HDR_ICC:-}" ]; then
    case "$HDR_ICC" in
      /*) [ -r "$HDR_ICC" ] && { echo "$HDR_ICC"; return 0; } ;;
      *)  [ -r "$_hfi_dir/$HDR_ICC" ] && { echo "$_hfi_dir/$HDR_ICC"; return 0; } ;;
    esac
    command -v log >/dev/null 2>&1 && log "hook: HDR ICC profile '$HDR_ICC' not found in $_hfi_dir"
    return 1
  fi
  for _hfi_cand in "$_hfi_dir/display.icm" "$_hfi_dir/display.icc"; do
    [ -r "$_hfi_cand" ] && { echo "$_hfi_cand"; return 0; }
  done
  return 1
}
gbos_hdr_custom_ctm() {
  awk -v raw="$1" 'BEGIN {
    gsub(/,/, " ", raw)
    n = split(raw, a, /[ \t]+/)
    j = 0
    for (i = 1; i <= n; i++) if (a[i] != "") v[++j] = a[i]
    if (j != 9) exit 1
    use_micro = 0
    for (i = 1; i <= 9; i++) {
      if (v[i] !~ /^-?[0-9]+(\.[0-9]+)?$/) exit 1
      fv = v[i] + 0.0
      if (fv > 10.0 || fv < -10.0) use_micro = 1
    }
    for (i = 1; i <= 9; i++) {
      fv = v[i] + 0.0
      if (!use_micro) fv = fv * 1000000.0
      if (fv < -4000000.0 || fv > 4000000.0) exit 1
      q[i] = int(fv + (fv >= 0 ? 0.5 : -0.5))
    }
    printf "%d,%d,%d,%d,%d,%d,%d,%d,%d\n", q[1], q[2], q[3], q[4], q[5], q[6], q[7], q[8], q[9]
  }'
}
# Extract "MAX_NITS FALL_NITS" from CTA Extended Tag 0x06 (HDR Static Metadata Data Block: nits = 50 * 2^(cv/32))
# in either a CTA-861 (0x02) extension block or DisplayID (0x70 -> CTA 0x81) block. Defaults to "530.095 400.000"
# when an HDR block omits optional luminance bytes.
gbos_edid_hdr_nits() {
  [ -r "$1" ] || return 1
  od -An -v -tu1 "$1" 2>/dev/null | awk '
    { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
    function cv_nits(cv,   q, r, x, p2, term, s, k) {
      q = int(cv / 32); r = cv - q * 32
      p2 = 1.0; for (k = 0; k < q; k++) p2 *= 2.0
      x = (r / 32.0) * 0.6931471805599453
      s = 1.0; term = 1.0
      for (k = 1; k <= 12; k++) { term = term * x / k; s += term }
      return 50.0 * p2 * s
    }
    function parse_cta(s, e,   p, tag, len, eotf, mx, fa) {
      p = s
      while (p < e) {
        tag = int(b[p] / 32); len = b[p] % 32
        if (len == 0 && b[p] == 0) break
        if (tag == 7 && len >= 2 && p + 2 < e && b[p + 1] == 6) {
          eotf = b[p + 2]
          if (int(eotf / 4) % 4 != 0) {
            mx = (len >= 4 && p + 4 < e && b[p + 4] > 0) ? cv_nits(b[p + 4]) : 530.095
            fa = (len >= 5 && p + 5 < e && b[p + 5] > 0) ? cv_nits(b[p + 5]) : (mx * 0.754582)
            if (fa >= mx * 0.95) fa = mx * 0.80
            if (fa < mx * 0.40) fa = mx * 0.50
            printf "%.3f %.3f\n", mx, fa
            return 1
          }
        }
        p += 1 + len
      }
      return 0
    }
    END {
      if (n < 256) exit 1
      for (blk = 128; blk + 128 <= n; blk += 128) {
        if (b[blk] == 2 && b[blk + 2] >= 4 && b[blk + 2] <= 127) {
          if (parse_cta(blk + 4, blk + b[blk + 2])) exit 0
        } else if (b[blk] == 112) {
          dend = blk + 5 + b[blk + 2]
          if (dend > blk + 127) dend = blk + 127
          d = blk + 5
          while (d + 3 <= dend) {
            dtag = b[d]; dlen = b[d + 2]
            if (dtag == 129 && d + 3 + dlen <= dend) {
              if (parse_cta(d + 3, d + 3 + dlen)) exit 0
            }
            if (dtag == 0 && dlen == 0) break
            d += 3 + dlen
          }
        }
      }
      exit 1
    }
  '
}
# Resolve "MAX_NITS SDR_NITS SOURCE" using the 3-tier cascade:
#   1) HDR_MAX_NITS / HDR_SDR_NITS manual overrides in gbos.cfg
#   2) Imported .icc/.icm profile (MHC2 / lumi tags)
#   3) Connected xe EDID CTA Tag 0x06 luminance bytes (fallback 530.095 / 400.000)
gbos_hdr_resolve_nits() {
  _hrn_edid=""
  for _hed in $(gbos_xe_connected_edids); do
    _hrn_edid=$(gbos_edid_hdr_nits "$_hed") && [ -n "$_hrn_edid" ] && break
  done
  _hrn_mx=${_hrn_edid% *}; _hrn_fa=${_hrn_edid#* }
  _hrn_src="edid"
  if [ -z "$_hrn_edid" ]; then
    _hrn_mx="530.095"; _hrn_fa="400.000"; _hrn_src="default"
  fi
  _hrn_icc_path=$(gbos_hdr_find_icc 2>/dev/null || true)
  if [ -n "$_hrn_icc_path" ]; then
    _hrn_icc_out=$(gbos_icc_parse "$_hrn_icc_path" 2>/dev/null || true)
    _hrn_imx=$(printf '%s\n' "$_hrn_icc_out" | sed -n 's/^MAX_NITS=//p' | head -n 1)
    _hrn_ifa=$(printf '%s\n' "$_hrn_icc_out" | sed -n 's/^SDR_NITS=//p' | head -n 1)
    if [ -n "$_hrn_imx" ]; then
      _hrn_mx=$_hrn_imx; _hrn_src="icc:${_hrn_icc_path##*/}"
      if [ -n "$_hrn_ifa" ]; then
        _hrn_fa=$_hrn_ifa
      else
        _hrn_fa=$(awk -v mx="$_hrn_mx" -v cur="$_hrn_fa" 'BEGIN {
          if (cur + 0 > 50 && cur + 0 < mx * 0.95) printf "%.3f", cur + 0
          else printf "%.3f", mx * 0.75458
        }')
      fi
    fi
  fi
  case "${HDR_MAX_NITS:-}" in
    '') ;;
    *[!0-9.]*) command -v log >/dev/null 2>&1 && log "hook: HDR_MAX_NITS='$HDR_MAX_NITS' ignored (must be numeric)" ;;
    *) _hrn_mx=$HDR_MAX_NITS; _hrn_src="gbos.cfg"
       if [ -z "${HDR_SDR_NITS:-}" ]; then
         _hrn_fa=$(awk -v mx="$_hrn_mx" -v cur="$_hrn_fa" 'BEGIN {
           if (cur + 0 > 50 && cur + 0 < mx * 0.95) printf "%.3f", cur + 0
           else printf "%.3f", mx * 0.75458
         }')
       fi ;;
  esac
  case "${HDR_SDR_NITS:-}" in
    '') ;;
    *[!0-9.]*) command -v log >/dev/null 2>&1 && log "hook: HDR_SDR_NITS='$HDR_SDR_NITS' ignored (must be numeric)" ;;
    *) _hrn_fa=$HDR_SDR_NITS; _hrn_src="gbos.cfg" ;;
  esac
  echo "$_hrn_mx $_hrn_fa $_hrn_src"
}
gbos_hdr_displayconfig_xml() {
  awk -v mx="${1:-530.095}" -v fa="${2:-400.0}" 'BEGIN {
    if (mx <= 100.0) mx = 530.095
    if (fa <= 50.0 || fa >= mx * 0.95) fa = mx * 0.75458
    tp = fa / mx
    q1 = mx / 4.0
    h2 = fa / 2.0
    r2 = mx / h2
    r3 = mx / fa
    printf "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
    printf "<displayConfiguration>\n"
    printf "    <name>Internal HDR Display</name>\n"
    printf "    <screenBrightnessMap interpolation=\"linear\">\n"
    printf "        <point>\n            <value>0.0</value>\n            <nits>1.0</nits>\n        </point>\n"
    printf "        <point>\n            <value>1.0</value>\n            <nits>%.3f</nits>\n        </point>\n", mx
    printf "    </screenBrightnessMap>\n"
    printf "    <screenBrightnessDefault>0.30</screenBrightnessDefault>\n"
    printf "    <highBrightnessMode enabled=\"true\">\n"
    printf "        <transitionPoint>%.5f</transitionPoint>\n", tp
    printf "        <minimumLux>10000</minimumLux>\n"
    printf "        <timing>\n            <timeWindowSecs>1200</timeWindowSecs>\n            <timeMaxSecs>300</timeMaxSecs>\n            <timeMinSecs>60</timeMinSecs>\n        </timing>\n"
    printf "        <allowInLowPowerMode>true</allowInLowPowerMode>\n"
    printf "        <minimumHdrPercentOfScreen>0</minimumHdrPercentOfScreen>\n"
    printf "        <sdrHdrRatioMap>\n"
    printf "            <point>\n                <sdrNits>1.0</sdrNits>\n                <hdrRatio>2.5</hdrRatio>\n            </point>\n"
    printf "            <point>\n                <sdrNits>%.1f</sdrNits>\n                <hdrRatio>4.0</hdrRatio>\n            </point>\n", q1
    printf "            <point>\n                <sdrNits>%.1f</sdrNits>\n                <hdrRatio>%.5f</hdrRatio>\n            </point>\n", h2, r2
    printf "            <point>\n                <sdrNits>%.1f</sdrNits>\n                <hdrRatio>%.5f</hdrRatio>\n            </point>\n", fa, r3
    printf "        </sdrHdrRatioMap>\n"
    printf "    </highBrightnessMode>\n"
    printf "    <screenBrightnessRampFastDecrease>0.60</screenBrightnessRampFastDecrease>\n"
    printf "    <screenBrightnessRampFastIncrease>0.60</screenBrightnessRampFastIncrease>\n"
    printf "    <screenBrightnessRampSlowDecrease>0.05</screenBrightnessRampSlowDecrease>\n"
    printf "    <screenBrightnessRampSlowIncrease>0.05</screenBrightnessRampSlowIncrease>\n"
    printf "    <screenBrightnessRampIncreaseMaxMillis>800</screenBrightnessRampIncreaseMaxMillis>\n"
    printf "    <screenBrightnessRampDecreaseMaxMillis>800</screenBrightnessRampDecreaseMaxMillis>\n"
    printf "</displayConfiguration>\n"
  }'
}
# Google's Lapis vendor image ships display_port_1..10.xml and 3 internal display_id_*.xml files, omitting
# display_port_0.xml for generic eDP-1 (port 0). Without a screenBrightnessMap and highBrightnessMode sdrHdrRatioMap,
# DisplayManager leaves hdrSdrRatio=NaN and SurfaceFlinger stays in ColorMode::SRGB (7) with no HDR headroom.
gbos_hdr_displayconfig() {
  _hd_dir="${1:-/new}/vendor/etc/displayconfig"
  [ -d "$_hd_dir" ] || return 0
  if [ -e "$_hd_dir/display_port_0.xml" ]; then
    command -v log >/dev/null 2>&1 && log "hook: HDR displayconfig: existing display_port_0.xml kept"
    return 0
  fi
  _hd_custom_xml="${GBOS_HDR_ICC_DIR:-${G:-/gbos/gbos}}/display_port_0.xml"
  _hd_tmp=${GBOS_HDR_DC_TMP:-/tmp/gbos-displayconfig}
  if [ -r "$_hd_custom_xml" ]; then
    if ! { rm -rf "$_hd_tmp" && mkdir -p "$_hd_tmp" && cp -a "$_hd_dir/." "$_hd_tmp/" &&
           cp -f "$_hd_custom_xml" "$_hd_tmp/display_port_0.xml" &&
           chmod 0644 "$_hd_tmp/display_port_0.xml"; }; then
      command -v log >/dev/null 2>&1 && log "hook: HDR displayconfig: staging custom display_port_0.xml failed"
      return 1
    fi
    _hd_desc="custom $_hd_custom_xml"
  else
    _hd_res=$(gbos_hdr_resolve_nits)
    _hd_mx=${_hd_res%% *}; _hd_rest=${_hd_res#* }
    _hd_fa=${_hd_rest%% *}; _hd_src=${_hd_rest#* }
    if ! { rm -rf "$_hd_tmp" && mkdir -p "$_hd_tmp" && cp -a "$_hd_dir/." "$_hd_tmp/" &&
           gbos_hdr_displayconfig_xml "$_hd_mx" "$_hd_fa" > "$_hd_tmp/display_port_0.xml" &&
           chmod 0644 "$_hd_tmp/display_port_0.xml"; }; then
      command -v log >/dev/null 2>&1 && log "hook: HDR displayconfig: staging display_port_0.xml failed"
      return 1
    fi
    _hd_desc="peak ${_hd_mx} nits, sustained SDR ${_hd_fa} nits (${_hd_src})"
  fi
  if ! mount -t tmpfs -o mode=0755,nosuid,nodev tmpfs "$_hd_dir"; then
    command -v log >/dev/null 2>&1 && log "hook: HDR displayconfig: tmpfs mount over $_hd_dir failed"
    return 1
  fi
  if ! cp -a "$_hd_tmp/." "$_hd_dir/"; then
    umount "$_hd_dir" 2>/dev/null
    command -v log >/dev/null 2>&1 && log "hook: HDR displayconfig: populating $_hd_dir failed"
    return 1
  fi
  command -v log >/dev/null 2>&1 && log "hook: HDR displayconfig: display_port_0.xml installed (${_hd_desc})"
  return 0
}
# Apply eDP linear-light BT.2020 -> Panel Primaries gamut CTM (/sys/module/xe/parameters/edp_hdr_ctm)
# using the 3-tier cascade: HDR_GAMUT manual override -> imported .icc/.icm -> automatic TCON/EDID check.
gbos_hdr_apply_gamut() {
  _hag_ctm_sys=${XE_EDP_HDR_CTM_PATH:-${SYSFS:-/sys}/module/xe/parameters/edp_hdr_ctm}
  _hag_tcon_sys=${XE_EDP_TCON_BT2020_PATH:-${SYSFS:-/sys}/module/xe/parameters/edp_tcon_bt2020}
  _hag_ident="1000000,0,0,0,1000000,0,0,0,1000000"
  _hag_mode=${HDR_GAMUT:-auto}
  _hag_ctm=""
  _hag_why=""
  case "$_hag_mode" in
    tcon|bt2020|identity|off|0)
      _hag_ctm=$_hag_ident
      _hag_why="HDR_GAMUT=$_hag_mode (identity; panel TCON handles BT.2020)" ;;
    icc)
      _hag_icc=$(gbos_hdr_find_icc 2>/dev/null || true)
      if [ -n "$_hag_icc" ]; then
        _hag_ctm=$(gbos_icc_parse "$_hag_icc" 2>/dev/null | sed -n 's/^CTM=//p' | head -n 1)
        [ -n "$_hag_ctm" ] && _hag_why="HDR_GAMUT=icc (${_hag_icc##*/})"
      fi
      if [ -z "$_hag_ctm" ]; then
        for _hed in $(gbos_xe_connected_edids --edp-only); do
          _hag_ctm=$(gbos_edid_bt2020_ctm "$_hed" 2>/dev/null || true) && [ -n "$_hag_ctm" ] && break
        done
        [ -n "$_hag_ctm" ] && _hag_why="HDR_GAMUT=icc fallback to eDP EDID Block 0 primaries"
      fi ;;
    edid|panel)
      for _hed in $(gbos_xe_connected_edids --edp-only); do
        _hag_ctm=$(gbos_edid_bt2020_ctm "$_hed" 2>/dev/null || true) && [ -n "$_hag_ctm" ] && break
      done
      [ -n "$_hag_ctm" ] && _hag_why="HDR_GAMUT=$_hag_mode (eDP EDID Block 0 primaries)" ;;
    auto|'')
      _hag_icc=$(gbos_hdr_find_icc 2>/dev/null || true)
      if [ -n "$_hag_icc" ]; then
        _hag_ctm=$(gbos_icc_parse "$_hag_icc" 2>/dev/null | sed -n 's/^CTM=//p' | head -n 1)
        [ -n "$_hag_ctm" ] && _hag_why="imported ICC profile (${_hag_icc##*/})"
      fi
      if [ -z "$_hag_ctm" ]; then
        _hag_tcon=0
        [ -r "$_hag_tcon_sys" ] && _hag_tcon=$(cat "$_hag_tcon_sys" 2>/dev/null || echo 0)
        if [ "${_hag_tcon:-0}" = 1 ]; then
          _hag_ctm=$_hag_ident
          _hag_why="auto: Intel AUX HDR TCON BT.2020 active (identity pipe CTM)"
        else
          for _hed in $(gbos_xe_connected_edids --edp-only); do
            _hag_ctm=$(gbos_edid_bt2020_ctm "$_hed" 2>/dev/null || true) && [ -n "$_hag_ctm" ] && break
          done
          if [ -n "$_hag_ctm" ]; then
            _hag_why="auto: native-gamut eDP panel (edp_tcon_bt2020=${_hag_tcon:-0}), applied EDID Block 0 primaries"
          else
            _hag_ctm=$_hag_ident
            _hag_why="auto: no eDP EDID primaries found (identity pipe CTM)"
          fi
        fi
      fi ;;
    *)
      if _hag_ctm=$(gbos_hdr_custom_ctm "$_hag_mode" 2>/dev/null) && [ -n "$_hag_ctm" ]; then
        _hag_why="custom 3x3 matrix from HDR_GAMUT"
      else
        command -v log >/dev/null 2>&1 && log "hook: HDR_GAMUT='$_hag_mode' invalid; leaving identity pipe CTM"
        _hag_ctm=$_hag_ident
        _hag_why="invalid HDR_GAMUT fallback (identity)"
      fi ;;
  esac
  [ -n "$_hag_ctm" ] || { _hag_ctm=$_hag_ident; _hag_why="fallback identity"; }
  if [ -w "$_hag_ctm_sys" ]; then
    if printf '%s\n' "$_hag_ctm" > "$_hag_ctm_sys" 2>/dev/null; then
      command -v log >/dev/null 2>&1 && log "hook: HDR gamut: edp_hdr_ctm=$_hag_ctm ($_hag_why)"
      return 0
    fi
  fi
  command -v log >/dev/null 2>&1 && log "hook: HDR gamut: resolved $_hag_ctm ($_hag_why; $_hag_ctm_sys not writable)"
  return 0
}
# --- end software rendering ---

# Let the DRM driver (amdgpu probes for several seconds and loads ~20 firmware files) finish before deciding.
gbos_gpu_decide ${GPU_WAIT:-25}
[ "$GPU_SW" = 1 ] && gbos_gpu_enable
# CPU governor/EPP after boot (gbos_cpu_power in optimize.sh, CPURC below): "performance" only when the CPU draws every frame or
# CPU_PERFORMANCE=1 in gbos.cfg; otherwise Google's powertool default. ro.gbos.cpu_performance=1 (vendor build.prop) tells optimize.sh.
CPUPERF=0
# (hasvk: the Intel GPU draws, so Google's default stays)
if { [ "$GPU_SW" = 1 ] && [ "${GPU_VK:-}" != hasvk ]; } || [ "${CPU_PERFORMANCE:-0}" = 1 ]; then CPUPERF=1; fi
log "hook: CPU after boot: $([ $CPUPERF = 1 ] && echo "performance (software rendering=${GPU_SW:-0}, CPU_PERFORMANCE=${CPU_PERFORMANCE:-0})" || echo "Google's powertool default")"

# Set up DRM device nodes cleanly before switch_root
gbos_drm_setup() {
  mkdir -p -m 0755 /dev/dri
  for _c in /sys/class/drm/card[0-9]* /sys/class/drm/renderD[0-9]*; do
    [ -f "$_c/dev" ] || continue
    _name=${_c##*/}
    _dev=$(cat "$_c/dev")
    [ -c "/dev/dri/$_name" ] || mknod -m 0666 "/dev/dri/$_name" c ${_dev%:*} ${_dev#*:}
  done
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
    log "hook: primary display on $_prim ($_pdev), mapped to /dev/dri/card0"
  fi
  chmod 0666 /dev/dri/* 2>/dev/null || true
}
gbos_drm_setup

# --- terminal GPU acceleration ---
# Expose Google's Terminal GPU-accelerated renderer (Gfxstream) RRO ONLY when the hardware Vulkan
# stack is verified end-to-end (never when software rendering is active or render nodes are unverified).
# Test overrides: SYSFS, DEV_DRI, DEV_KVM, DEV_UDMABUF, NEWROOT, G, TERMINAL_GPU_APK.
gbos_terminal_gpu_ensure_overlay_rw() {
  _tg_dir="$1"
  [ -d "$_tg_dir" ] || return 1
  if ( : > "$_tg_dir/.gbos_rw_probe" ) 2>/dev/null; then
    rm -f "$_tg_dir/.gbos_rw_probe" 2>/dev/null || true
    return 0
  fi
  mkdir -p /tmp/gbos-tovl || return 1
  mount --bind "$_tg_dir" /tmp/gbos-tovl || return 1
  mount -t tmpfs -o mode=0755 tmpfs "$_tg_dir" || { umount /tmp/gbos-tovl 2>/dev/null || true; return 1; }
  for _tg_f in /tmp/gbos-tovl/*; do
    [ -f "$_tg_f" ] || continue
    touch "$_tg_dir/${_tg_f##*/}" && mount --bind "$_tg_f" "$_tg_dir/${_tg_f##*/}"       || log "hook: terminal GPU: could not keep Google's overlay ${_tg_f##*/}"
  done
  return 0
}

gbos_terminal_gpu_select() {
  _tg_new=${NEWROOT:-/new}
  _tg_sys=${SYSFS:-/sys}
  _tg_dri=${DEV_DRI:-/dev/dri}
  _tg_kvm=${DEV_KVM:-/dev/kvm}
  _tg_udma=${DEV_UDMABUF:-/dev/udmabuf}
  _tg_apk=${TERMINAL_GPU_APK:-$G/display/gbos-terminal-gfxstream.apk}
  _tg_ovl_dir=$_tg_new/vendor/overlay
  _tg_ovl_name=gbos-terminal-gfxstream.apk
  _tg_vk_want=${GBOS_VKINTEL_SHA:-"5c687450523ea9ed9e8d4d9cc98ef4fef6c8d592d46db4bf425ad571dc6f7c73 1fd3a1230c4bbd3815d958d305548b7dd2d74f6ad84e7dfa6f96819352dfa5b3"}

  # Remove any stale staged overlay if writable before running checks
  rm -f "$_tg_ovl_dir/$_tg_ovl_name" "$_tg_ovl_dir/$_tg_ovl_name.part" 2>/dev/null || true

  if [ "${TERMINAL_GPU:-auto}" = 0 ]; then
    log "hook: terminal GPU acceleration: unavailable (TERMINAL_GPU=0)"
    return 1
  fi
  if [ "${GPU_SW:-0}" = 1 ] || [ "${GPU_SOFTWARE:-auto}" = 1 ]; then
    log "hook: terminal GPU acceleration: unavailable (software rendering active: GPU_SW=${GPU_SW:-0} GPU_SOFTWARE=${GPU_SOFTWARE:-auto})"
    return 1
  fi

  # Ensure /dev/kvm and /dev/udmabuf device nodes if kernel exposes them in sysfs
  if [ ! -c "$_tg_kvm" ] && [ -f "$_tg_sys/class/misc/kvm/dev" ]; then
    _tg_kd=$(cat "$_tg_sys/class/misc/kvm/dev" 2>/dev/null)
    [ -n "$_tg_kd" ] && mknod -m 0666 "$_tg_kvm" c "${_tg_kd%:*}" "${_tg_kd#*:}" 2>/dev/null || true
  fi
  [ -c "$_tg_kvm" ] || { log "hook: terminal GPU acceleration: unavailable (reason=kvm_device_unavailable)"; return 1; }

  if [ ! -c "$_tg_udma" ] && [ -f "$_tg_sys/class/misc/udmabuf/dev" ]; then
    _tg_ud=$(cat "$_tg_sys/class/misc/udmabuf/dev" 2>/dev/null)
    [ -n "$_tg_ud" ] && mknod -m 0666 "$_tg_udma" c "${_tg_ud%:*}" "${_tg_ud#*:}" 2>/dev/null || true
  fi
  [ -c "$_tg_udma" ] || { log "hook: terminal GPU acceleration: unavailable (reason=udmabuf_unavailable)"; return 1; }

  # Verify a real Intel Gen 9+ DRM render node (i915 or xe) is bound and accessible
  _tg_render=
  _tg_drv=
  _tg_pci=
  for _tg_rc in "$_tg_sys"/class/drm/renderD[0-9]*; do
    [ -e "$_tg_rc" ] || continue
    _tg_rname=${_tg_rc##*/}
    _tg_rd=$(readlink "$_tg_rc/device/driver" 2>/dev/null); _tg_rd=${_tg_rd##*/}
    case "$_tg_rd" in i915|xe) ;; *) continue;; esac
    [ "$(cat "$_tg_rc/device/vendor" 2>/dev/null)" = "0x8086" ] || continue
    gbos_gpu_intel_has_vulkan "$_tg_rd" || continue
    _tg_pdev=$(cat "$_tg_rc/device/device" 2>/dev/null)
    if [ ! -c "$_tg_dri/$_tg_rname" ] && [ -f "$_tg_rc/dev" ]; then
      _tg_rdev=$(cat "$_tg_rc/dev" 2>/dev/null)
      mkdir -p -m 0755 "$_tg_dri" 2>/dev/null || true
      [ -n "$_tg_rdev" ] && mknod -m 0666 "$_tg_dri/$_tg_rname" c "${_tg_rdev%:*}" "${_tg_rdev#*:}" 2>/dev/null || true
    fi
    if [ -c "$_tg_dri/$_tg_rname" ]; then
      chmod 0666 "$_tg_dri/$_tg_rname" 2>/dev/null || true
      _tg_render=$_tg_dri/$_tg_rname
      _tg_drv=$_tg_rd
      _tg_pci=$_tg_pdev
      break
    fi
  done
  [ -n "$_tg_render" ] || {
    log "hook: terminal GPU acceleration: unavailable (reason=intel_render_node_unavailable cards=$(gbos_gpu_cards 2>/dev/null | tr '
' ';'))"
    return 1
  }

  # Verify host Vulkan loader and unmodified Google Intel Vulkan HAL (never SwiftShader/unverified)
  [ -f "$_tg_new/system/lib64/libvulkan.so" ] || {
    log "hook: terminal GPU acceleration: unavailable (reason=host_vulkan_loader_unavailable)"
    return 1
  }
  [ -f "$_tg_new/vendor/lib64/hw/vulkan.intel.so" ] || {
    log "hook: terminal GPU acceleration: unavailable (reason=intel_vulkan_hal_missing)"
    return 1
  }
  _tg_vk_have=$(sha256sum "$_tg_new/vendor/lib64/hw/vulkan.intel.so" 2>/dev/null | cut -d' ' -f1)
  case " $_tg_vk_want " in *" $_tg_vk_have "*) ;; *) false;; esac || {
    log "hook: terminal GPU acceleration: unavailable (reason=intel_vulkan_hal_unverified have=$_tg_vk_have want=$_tg_vk_want)"
    return 1
  }

  # Verify AVF APEX and signed RRO APK exist
  _tg_virt=0
  for _tg_ax in "$_tg_new/system/apex/com.google.android.virt"* "$_tg_new/system/apex/com.android.virt"*; do
    [ -e "$_tg_ax" ] && { _tg_virt=1; break; }
  done
  [ "$_tg_virt" = 1 ] || { log "hook: terminal GPU acceleration: unavailable (reason=virt_apex_unavailable)"; return 1; }
  [ -s "$_tg_apk" ] || { log "hook: terminal GPU acceleration: unavailable (reason=overlay_apk_unavailable)"; return 1; }

  gbos_terminal_gpu_ensure_overlay_rw "$_tg_ovl_dir" || {
    log "hook: terminal GPU acceleration: unavailable (reason=vendor_overlay_not_writable)"
    return 1
  }
  if cp "$_tg_apk" "$_tg_ovl_dir/$_tg_ovl_name.part" 2>/dev/null      && chmod 0644 "$_tg_ovl_dir/$_tg_ovl_name.part" 2>/dev/null      && mv -f "$_tg_ovl_dir/$_tg_ovl_name.part" "$_tg_ovl_dir/$_tg_ovl_name" 2>/dev/null; then
    log "hook: terminal GPU acceleration: enabled (overlay=$_tg_ovl_name driver=$_tg_drv pci=${_tg_pci:-unknown} render_node=$_tg_render vulkan_sha256=verified)"
    return 0
  fi
  rm -f "$_tg_ovl_dir/$_tg_ovl_name.part" 2>/dev/null || true
  log "hook: terminal GPU acceleration: unavailable (reason=overlay_copy_failed)"
  return 1
}
# --- end terminal GPU acceleration ---
gbos_terminal_gpu_select || true

# Full CPU speed while Android boots, on every machine. Only for the boot: at boot_completed gbos.rc hands the CPUs back to Google's
# powertool (optimize.sh cpu balanced, see gbos_cpu_power there), except in software rendering or with CPU_PERFORMANCE=1 in gbos.cfg.
for _g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
  echo performance > "$_g" 2>/dev/null || true
done
for _e in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do
  echo performance > "$_e" 2>/dev/null || true
done

# --- power button ---
# POWER_BUTTON in gbos.cfg: what a short press of the power button does while the screen is on. Google's desktop policy
# (config_shortPressOnPowerBehavior=6 in /product/overlay/FrameworkDesktopOverlay.apk) locks on the first press and turns the
# screen off only on the second (Latitude 7320 boot 11, 2026-12-02). PhoneWindowManager reads Settings.Global
# power_button_short_press before that resource, so no overlay is needed: 1 = go to sleep at once.
#   sleep  screen off on the first press          lock  Google's behaviour (the setting is removed)
#   auto   (default) sleep on the Latitude 7320 Detachable (a tablet: one press should turn it off), Google's elsewhere (untouched)
# Prints the settings command for the gbos_powerbtn service, or nothing.
gbos_power_button_cmd() { # $1 = POWER_BUTTON, $2 = sysfs root (tests)
  _pb=$1
  if [ "$_pb" = auto ]; then
    [ "$(cat "${2:-/sys}/class/dmi/id/product_name" 2>/dev/null)" = "Latitude 7320 Detachable" ] && _pb=sleep || return 0
  fi
  case "$_pb" in
    sleep) echo "settings put global power_button_short_press 1" ;;
    lock) echo "settings delete global power_button_short_press" ;;
    *) log "hook: POWER_BUTTON=$_pb ignored (auto, sleep or lock)" ;;
  esac
}
# --- end power button ---

# --- charge limit ---
# CHARGE_LIMIT in gbos.cfg (idea from mateusseiboth/android_device_pc_x86_64, power/ChargeLimit.cpp): stop charging at N % (50-100)
# through the kernel's charge_control_end_threshold (dell-laptop, thinkpad_acpi, asus-wmi, huawei-wmi, lg-laptop, system76, msi-ec...),
# starting again 5 % lower where the firmware has a start threshold. Google's charge-control HAL is disabled here, so nothing else sets
# it. Dell: the thresholds only count in its "Custom" charge mode, so that mode is selected; 100 selects "Standard" again. The firmware
# keeps the values (Windows sees them too); unset = leave the firmware alone. Log: stage0-dmesg.txt "hook: charge limit".
gbos_charge_limit_apply() { # $1 = limit, $2 = power_supply dir; prints how many batteries took it
  _cl_n=0
  for _cl_b in "$2"/*; do
    [ "$(cat "$_cl_b/type" 2>/dev/null)" = Battery ] || continue
    [ -e "$_cl_b/charge_control_end_threshold" ] || continue
    _cl_t=$_cl_b/charge_types
    if [ "$1" = 100 ]; then
      grep -qw Standard "$_cl_t" 2>/dev/null && echo Standard > "$_cl_t" 2>/dev/null
      echo 100 > "$_cl_b/charge_control_end_threshold" 2>/dev/null
    else
      # Start, end, start again: each firmware wants start below end, and the order that works depends on the old values.
      _cl_s=$_cl_b/charge_control_start_threshold
      [ -e "$_cl_s" ] && echo $(($1 - 5)) > "$_cl_s" 2>/dev/null
      echo "$1" > "$_cl_b/charge_control_end_threshold" 2>/dev/null
      [ -e "$_cl_s" ] && echo $(($1 - 5)) > "$_cl_s" 2>/dev/null
      grep -qw Custom "$_cl_t" 2>/dev/null && echo Custom > "$_cl_t" 2>/dev/null
    fi
    log "hook: charge limit ${_cl_b##*/}: end $(cat "$_cl_b/charge_control_end_threshold" 2>/dev/null)%, start $(cat "$_cl_b/charge_control_start_threshold" 2>/dev/null || echo -)%, mode $(cat "$_cl_t" 2>/dev/null || echo -) (CHARGE_LIMIT=$1)"
    _cl_n=$((_cl_n + 1))
  done
  echo $_cl_n
}
gbos_charge_limit() { # $1 = CHARGE_LIMIT, $2 = power_supply dir (tests), $3 = seconds to wait for the vendor driver
  _cl_ps=${2:-/sys/class/power_supply}
  [ -n "$1" ] || return 0
  case "$1" in *[!0-9]*) log "hook: charge limit: CHARGE_LIMIT=$1 ignored (a number from 50 to 100)"; return 0;; esac
  if [ "$1" -lt 50 ] || [ "$1" -gt 100 ]; then log "hook: charge limit: CHARGE_LIMIT=$1 ignored (a number from 50 to 100)"; return 0; fi
  [ "$(gbos_charge_limit_apply "$1" "$_cl_ps")" -gt 0 ] && return 0
  # The vendor driver (dell_laptop, thinkpad_acpi...) adds the threshold when it binds; coldplug may still be loading it.
  (
    _cl_w=${3:-20}
    while [ "$_cl_w" -gt 0 ]; do
      sleep 1; _cl_w=$((_cl_w - 1))
      [ "$(gbos_charge_limit_apply "$1" "$_cl_ps")" -gt 0 ] && exit 0
    done
    log "hook: charge limit: no battery with charge_control_end_threshold (this laptop's driver has no charge limit)"
  ) &
}
# --- end charge limit ---
gbos_charge_limit "${CHARGE_LIMIT:-}"

gbos_configure_boot_debug
gbos_configure_appcast_debug
gbos_configure_kvm_trace
if [ "${DEBUG_LOGS:-0}" = 1 ]; then
  # KMS-only diagnostics during initial modesets; disabled again at boot_completed.
  echo 0x04 > /sys/module/drm/parameters/debug 2>/dev/null && log "hook: drm.debug=0x04 (KMS) until boot_completed"
else
  log "hook: verbose diagnostics disabled (DEBUG_LOGS=0)"
fi

# Fake ChromeOS boot disk for the boot HAL: misc + vbmeta_a/vbmeta_b with cgpt slot attributes. It runs on a RAM copy (8 MB): a read-write
# loop on the file itself kept it open for writing all boot, so the read-only remount at shutdown (stick_fat.sh) always failed with EBUSY
# and the volume stayed dirty (HANDOFF.md 2026-11-18). The boot HAL's writes are not kept, as on a freshly written stick.
# BOOTDISK_RAM=0 loops the file on the volume (the shutdown watcher then detaches it before the remount).
if [ -f $G/bootdisk.img ]; then
  _bdi=$G/bootdisk.img
  [ "${BOOTDISK_RAM:-1}" != 0 ] && mkdir -p /tmp && cp $G/bootdisk.img /tmp/bootdisk.img 2>/dev/null && _bdi=/tmp/bootdisk.img
  # The partitions appear within milliseconds; a fixed "sleep 1" cost a full second every boot (NVMe boot 30). At most 2 s.
  losetup -P /dev/loop6 $_bdi
  _w=0; while [ ! -e /sys/class/block/loop6p3 ] && [ $_w -lt 40 ]; do sleep 0.05; _w=$((_w+1)); done
  mdev -s
  mknod -m 600 /dev/block/loop6 b 7 6 2>/dev/null
  i=1
  for n in misc vbmeta_a vbmeta_b; do
    [ -e /dev/block/loop6p$i ] || mknod -m 600 /dev/block/loop6p$i b $(tr : ' ' < /sys/class/block/loop6p$i/dev)
    ln -sf /dev/block/loop6p$i /dev/block/by-name/$n
    i=$((i+1))
  done
  for b in boot_a boot_b vendor_boot_a vendor_boot_b init_boot_a init_boot_b; do
    ln -sf /dev/block/loop6p1 /dev/block/by-name/$b
  done
  log "hook: bootdisk on loop6 ($_bdi): $(ls /sys/class/block | grep loop6p | tr '\n' ' ')"
fi

# SKIP_SETUP in gbos.cfg: 1 masks the SetupWizard APK directories so Android skips initial setup and launches Desktop directly
# (no Google account is added, so features that need one, such as phone pairing, stay off); 0 runs Google's
# SetupWizard. The masking was made unconditional in 9ab314c, which left SKIP_SETUP=0 without any effect; restored here.
# A gbos.cfg without the line keeps the old behaviour (skip), and gbos.cfg ships SKIP_SETUP=0.
if [ "${SKIP_SETUP:-1}" != 0 ]; then
  mkdir -p /tmp/empty_suw
  for suw_dir in /new/product/priv-app/*SetupWizard* /new/system_ext/priv-app/*SetupWizard* /new/product/priv-app/*setupwizard* /new/system_ext/priv-app/*setupwizard*; do
    if [ -d "$suw_dir" ]; then
      mount --bind /tmp/empty_suw "$suw_dir" && log "hook: masked $suw_dir with empty dir"
    fi
  done
else
  log "hook: SKIP_SETUP=0, Google's SetupWizard runs"
fi

# BLOCK_OTA in gbos.cfg (default 1): the OTA payload hosts resolve to nothing. A system update can never be installed here (no A/B
# partitions), and the SetupWizard's "System update" step otherwise loops on the download (issue 24). The check-in host
# (android.googleapis.com) is not touched, so sign-in and Play Services keep working. Bionic reads /system/etc/hosts, so a copy with
# the extra lines is bind-mounted over it. BLOCK_OTA=0 leaves the hosts file alone. Host list: Google's Android Enterprise network
# requirements (ota.googlezip.net and the ota-cacheN caches). On Google build 16833189 Play services' SystemUpdate found a package on
# ota.googlezip.net and retried it (payload metadata only; update_engine refused it), 8 times in a 2-minute boot (7320, 2026-12-04).
if [ "${BLOCK_OTA:-1}" != 0 ] && [ -f /new/system/etc/hosts ]; then
  { cat /new/system/etc/hosts
    for _h in ota.googlezip.net ota-cache1.googlezip.net ota-cache2.googlezip.net ota-cache3.googlezip.net; do
      echo "0.0.0.0 $_h"; echo ":: $_h"
    done; } > /tmp/gbos_hosts
  chmod 644 /tmp/gbos_hosts
  mount --bind /tmp/gbos_hosts /new/system/etc/hosts && log "hook: OTA hosts blocked (BLOCK_OTA=0 in gbos.cfg to allow)" || log "hook: OTA hosts block failed"
fi

# BLOCK_OTA also hides the offer itself. Google's SetupWizard (SetupWizardPrebuilt, OtaCheckTask / CompatCheckinAndUpdate; class keg
# in build 16833189) shows its "System update" step when the first human user has both Gservices values update_url and
# update_required_setup from check-in, and the downgrade-OTA check needs the same two. The hosts block above only stops the
# download, so the wizard still asked (Latitude 5300, 2026-11-30). GoogleServicesFramework's GservicesProvider keeps a local
# "override" table that wins over check-in (update URI .../override; a null value deletes an override): an empty value for both
# makes the wizard log "OtaCheckTask finished: No OTA update available or required" and go on. Play services' own SystemUpdate
# reads the same keys. Written by a root service at boot_completed (root passes the provider's WRITE_GSERVICES check), retried
# while GSF starts, and kept in GSF's database. BLOCK_OTA=0 deletes the two overrides again. Log: logs/boot-N/gservices-ota.txt.
if [ "${BLOCK_OTA:-1}" != 0 ]; then GBOS_GSERVICES_OTA_BIND="update_url:s: --bind update_required_setup:s:"
else GBOS_GSERVICES_OTA_BIND="update_url:n: --bind update_required_setup:n:"; fi

# Fake crossystem (no ChromeOS firmware on this laptop)
[ -f $G/crossystem ] && mount --bind $G/crossystem /new/vendor/bin/crossystem && log "hook: crossystem faked"

# Tablet mode (usb/tablet_mode.sh, log logs/boot-N/tablet-mode.txt): on-screen keyboard while the keyboard is folded away or
# detached (TABLET_KEYBOARD=ime|unbind|0), on the Latitude 7320 Detachable and on any convertible, detachable or tablet: DMI
# chassis type 30/31/32, or an input device with SW_TABLET_MODE (thinkpad_acpi "ThinkPad Extra Buttons" on the ThinkPad X380
# Yoga, intel_hid/intel_vbtn switches). The EC keyboard stays an input device in tablet mode, so Android would hide the
# on-screen keyboard (Googlebook's own DesktopDeviceStateProvider also reacts to SW_TABLET_MODE). On a tablet/detachable without a
# switch (Panasonic FZ-G2) tablet_mode.sh takes "no keyboard attached besides the EC's i8042 one" as tablet mode. TABLET_POINTER=unbind|0: detach
# the PS/2 touchpad/TrackPoint (psmouse) in tablet mode, which Android leaves on, pointer included (default unbind on a DMI
# convertible, 0 on a notebook found only through its switch; never without a touchscreen).
# TABLET_EXT_KEYBOARD=desktop|0: desktop mode while the cover is off and a USB/Bluetooth keyboard is typed on.
# With the Latitude rotation trial selected it also keeps fixed-to-user-rotation disabled through Google's
# LaptopController resets. TABLET_MODE=0 turns the helper off.
# ROTATION_OVERRIDE=1 additionally sets config.override_forced_orient (read only by DisplayRotation.configure in
# services.jar: "default" then stops meaning fixed on a PC, for every display, external monitors included).
gbos_tablet_capable() { # $1 = sysfs root; prints why, returns 1 on a plain laptop or desktop
  if [ "$(cat "$1/class/dmi/id/sys_vendor" 2>/dev/null)" = "Dell Inc." ] &&
     [ "$(cat "$1/class/dmi/id/product_name" 2>/dev/null)" = "Latitude 7320 Detachable" ]; then
    echo "Latitude 7320 Detachable"; return 0
  fi
  if [ "$(cat "$1/class/dmi/id/sys_vendor" 2>/dev/null)" = "Microsoft Corporation" ] &&
     [ "$(cat "$1/class/dmi/id/product_name" 2>/dev/null)" = "Surface Pro 8" ]; then
    echo "Surface Pro 8"; return 0
  fi
  _tc=$(cat "$1/class/dmi/id/chassis_type" 2>/dev/null)
  case "$_tc" in 30|31|32) echo "chassis type $_tc"; return 0 ;; esac
  # capabilities/sw is a hex bitmap (words separated by spaces); SW_TABLET_MODE is bit 1 of the last word.
  for _tf in "$1"/class/input/input*/capabilities/sw; do
    [ -f "$_tf" ] || continue
    _tw=$(cat "$_tf" 2>/dev/null); _tw=${_tw##* }
    case "$_tw" in *[2367abefABEF]) echo "SW_TABLET_MODE on $(cat "${_tf%/capabilities/sw}/name" 2>/dev/null)"; return 0 ;; esac
  done
  return 1
}
gbos_tablet_mode_config() {
  GBOS_TABLET_MODE_START=
  GBOS_TABLET_MODE_SERVICE=
  GBOS_ROTATION_OVERRIDE_PROP=
  _tm_sys=${SYSFS:-/sys}
  _tm_why=$(gbos_tablet_capable "$_tm_sys") || return 0
  if [ "${TABLET_MODE:-1}" = 0 ]; then
    log "hook: tablet mode helper disabled (TABLET_MODE=0)"
    return 0
  fi
  if [ ! -f "$G/tablet_mode.sh" ]; then
    log "hook: tablet mode helper missing ($G/tablet_mode.sh)"
    return 0
  fi
  case "${TABLET_KEYBOARD:-ime}" in
    ime|unbind|0) _tm_kbd=${TABLET_KEYBOARD:-ime} ;;
    *) log "hook: TABLET_KEYBOARD=$TABLET_KEYBOARD unknown, using ime"; _tm_kbd=ime ;;
  esac
  # Default: detach the PS/2 touchpad only on a machine that is a convertible by DMI (or the Latitude). A plain notebook found
  # only through its SW_TABLET_MODE switch may have firmware that reports tablet mode by mistake; there it stays on unless
  # TABLET_POINTER=unbind is set. tablet_mode.sh also never detaches it without a touchscreen.
  case "$_tm_why" in SW_TABLET_MODE*) _tm_ptr_def=0 ;; *) _tm_ptr_def=unbind ;; esac
  case "${TABLET_POINTER:-}" in
    unbind|0) _tm_ptr=$TABLET_POINTER ;;
    "") _tm_ptr=$_tm_ptr_def ;;
    *) log "hook: TABLET_POINTER=$TABLET_POINTER unknown, using $_tm_ptr_def"; _tm_ptr=$_tm_ptr_def ;;
  esac
  case "${TABLET_EXT_KEYBOARD:-desktop}" in
    desktop|0) _tm_ext=${TABLET_EXT_KEYBOARD:-desktop} ;;
    *) log "hook: TABLET_EXT_KEYBOARD=$TABLET_EXT_KEYBOARD unknown, using desktop"; _tm_ext=desktop ;;
  esac
  _tm_rot=0
  [ "${GBOS_SENSOR_ROTATION_POLICY_SELECTED:-0}" = 1 ] && _tm_rot=1
  if [ "$_tm_rot" = 1 ] && [ "${ROTATION_OVERRIDE:-0}" = 1 ]; then
    GBOS_ROTATION_OVERRIDE_PROP="    setprop config.override_forced_orient true"
  fi
  GBOS_TABLET_MODE_START="    start gbos_tablet_mode"
  GBOS_TABLET_MODE_SERVICE="service gbos_tablet_mode /system/bin/sh /postinstall/gbos/tablet_mode.sh /postinstall/gbos/logs/boot-$N/tablet-mode.txt $_tm_rot $_tm_kbd $_tm_ptr $_tm_ext
    user root
    group root input
    seclabel u:r:shell:s0
    oneshot
    disabled"
  log "hook: tablet mode helper queued ($_tm_why; rotation=$_tm_rot keyboard=$_tm_kbd pointer=$_tm_ptr external_keyboard=$_tm_ext override_forced_orient=${ROTATION_OVERRIDE:-0})"
}

# Desktop PCs (issue 105): Google's desktop framework (DesktopDeviceStatePolicy in desktop-services.jar) takes the lid state from
# InputManager's SW_LID. With no input device that has the switch, the state is unknown, and InputManager reports that as closed
# ("DesktopDeviceStateProvider: Receive updated lidOpen: false"). With a monitor connected Android then treats the PC as a laptop
# folded shut and turns off the composer's display 0 (the first connected monitor, reported as "Built-in Screen"): one monitor
# stays black, and after a hot-plug the next one takes its place. A uinput device that has SW_LID, created by Android's own
# uinput command (/system/bin/uinput) at "on boot", before system_server asks, reports the lid open (a new switch reads 0 = open).
# VIRTUAL_LID=auto (default: only without a lid switch, and either a desktop chassis type in DMI or no built-in panel connector
# (eDP, LVDS, DSI)), 1 always, 0 never.
# The device description goes to /dev/gbos-virtual-lid.json (stage0's /dev moves into Android); log logs/boot-N/virtual-lid.txt.
gbos_virtual_lid_config() {
  GBOS_VIRTUAL_LID_START=
  GBOS_VIRTUAL_LID_SERVICE=
  _vl_sys=${SYSFS:-/sys}
  _vl_input=${GBOS_INPUT_DEVICES:-/proc/bus/input/devices}
  _vl_json=${GBOS_VIRTUAL_LID_JSON:-/dev/gbos-virtual-lid.json}
  case "${VIRTUAL_LID:-auto}" in
    0) log "hook: virtual lid off (VIRTUAL_LID=0)"; return 0 ;;
    1) _vl_why="VIRTUAL_LID=1" ;;
    auto)
      # A desktop chassis (SMBIOS type 3-7, 13 all-in-one, 15-17, 23, 24, 35 mini PC, 36 stick PC) has no lid even when its
      # panel is wired as eDP (all-in-ones; issue 153: no lid also suspends DRAS, so there is no sound).
      _vl_desk=
      case "$(cat "$_vl_sys/class/dmi/id/chassis_type" 2>/dev/null)" in
        3|4|5|6|7|13|15|16|17|23|24|35|36) _vl_desk=$(cat "$_vl_sys/class/dmi/id/chassis_type") ;;
      esac
      _vl_conn=0
      for _vl_c in "$_vl_sys"/class/drm/card*-*; do
        [ -e "$_vl_c" ] || continue
        case "${_vl_c##*/}" in
          card*-eDP-*|card*-LVDS-*|card*-DSI-*) [ -n "$_vl_desk" ] || return 0; _vl_conn=$((_vl_conn + 1)) ;;
          card*-Writeback-*) ;;
          *) _vl_conn=$((_vl_conn + 1)) ;;
        esac
      done
      if [ "$_vl_conn" = 0 ]; then
        log "hook: virtual lid: no display connectors found, skipped"
        return 0
      fi
      # "B: SW=" is a hex bitmap; SW_LID is bit 0, so an odd last digit means the device has a lid switch.
      if grep -q -i '^B: SW=.*[13579bdf]$' "$_vl_input" 2>/dev/null; then
        return 0
      fi
      if [ -n "$_vl_desk" ]; then _vl_why="desktop chassis (type $_vl_desk), no lid switch"
      else _vl_why="no built-in panel connector, no lid switch"; fi ;;
    *) log "hook: VIRTUAL_LID='$VIRTUAL_LID' ignored (auto, 1 or 0)"; return 0 ;;
  esac
  if [ ! -f "${GBOS_NEW_ROOT:-/new}/system/bin/uinput" ]; then
    log "hook: virtual lid: /system/bin/uinput missing, skipped"
    return 0
  fi
  # EV_SW = 5, SW_LID = 0 (numbers rather than labels; the command accepts both).
  if ! echo '{"id":1,"command":"register","name":"gbos virtual lid","vid":6353,"pid":1,"bus":"host","configuration":[{"type":"UI_SET_EVBIT","data":[5]},{"type":"UI_SET_SWBIT","data":[0]}]}' > "$_vl_json"; then
    log "hook: virtual lid: cannot write $_vl_json, skipped"
    return 0
  fi
  chmod 0644 "$_vl_json" 2>/dev/null
  GBOS_VIRTUAL_LID_START="    start gbos_virtual_lid"
  # The pipe stays open (sleep), so uinput keeps the device until shutdown.
  GBOS_VIRTUAL_LID_SERVICE="service gbos_virtual_lid /system/bin/sh -c \"(cat /dev/gbos-virtual-lid.json; exec sleep 2147483647) | /system/bin/uinput - > /postinstall/gbos/logs/boot-$N/virtual-lid.txt 2>&1\"
    user root
    group root input
    seclabel u:r:shell:s0
    disabled"
  log "hook: virtual lid switch (open) queued: $_vl_why"
}

# Apple T2 Macs: sleep mode (T2_SLEEP in gbos.cfg, docs/apple-t2.md). Their firmware has ACPI S3 and no S0ix. Before kernel patches 9101
# and 9102, every wake from S3 waited 7.7 s for the Thunderbolt controller, and nothing told Android to turn the screen on.
#   auto (default), s3, deep    real S3. Needs both patches in the running kernel and Android listening to "Power Button"
#                               (gbos_t2_s3_wake); otherwise screen_off, because the screen would stay dark after the first sleep
#   screen_off                  hold a kernel wake lock (gbos_t2_nosleep): the screen goes off, the CPUs idle, no S3
#   s2idle                      suspend with s2idle (experimental; writes /sys/power/mem_sleep)
#   off                         the kernel's S3 as it is, nothing else changed (to compare)
gbos_t2_no_s3() {
  if [ -w "$_t2s_sys/power/wake_lock" ]; then
    echo gbos_t2_nosleep > "$_t2s_sys/power/wake_lock" 2>/dev/null || true
  fi
  GBOS_T2_SLEEP_BOOT="    write /sys/power/wake_lock gbos_t2_nosleep"
}

# SLEEP_DIAG=1 on a T2 Mac: what every sleep and wake spends its time on (kmsg.log; sleepdiag.sh stops the per-device part after a few
# sleeps), and the firmware's ACPI tables to look it up in (logs/boot-N/acpi, Apple's code: never commit them).
gbos_t2_sleep_diag() {
  [ "${SLEEP_DIAG:-0}" = 1 ] || return 0
  for _t2s_f in pm_debug_messages pm_print_times; do
    [ ! -w "$_t2s_sys/power/$_t2s_f" ] || echo 1 > "$_t2s_sys/power/$_t2s_f" 2>/dev/null || true
  done
  mkdir -p "$L/acpi" 2>/dev/null || return 0
  for _t2s_f in "$_t2s_sys"/firmware/acpi/tables/DSDT "$_t2s_sys"/firmware/acpi/tables/SSDT*; do
    [ ! -r "$_t2s_f" ] || cat "$_t2s_f" > "$L/acpi/${_t2s_f##*/}" 2>/dev/null || true
  done
}

gbos_t2_sleep_config() {
  GBOS_T2_SLEEP_BOOT=
  _t2s_sys=${SYSFS:-/sys}
  gbos_t2_mac || return 0
  # Devices sleep and wake one after another: what t2linux recommends for these Macs (pm_async=off), and how S3 was tested.
  [ ! -w "$_t2s_sys/power/pm_async" ] || echo 0 > "$_t2s_sys/power/pm_async" 2>/dev/null || true
  gbos_t2_sleep_diag
  _t2s_mode=${T2_SLEEP:-auto}
  case "$_t2s_mode" in
    screen_off)
      gbos_t2_no_s3
      log "hook: apple t2 sleep: holding kernel wake lock gbos_t2_nosleep (T2_SLEEP=$_t2s_mode; screen-off idle, no ACPI S3)"
      ;;
    s2idle)
      if [ -w "$_t2s_sys/power/mem_sleep" ]; then
        echo s2idle > "$_t2s_sys/power/mem_sleep" 2>/dev/null || true
      fi
      GBOS_T2_SLEEP_BOOT="    write /sys/power/mem_sleep s2idle"
      log "hook: apple t2 sleep: mem_sleep=s2idle (T2_SLEEP=s2idle; experimental)"
      ;;
    auto|s3|deep)
      if [ "${GBOS_T2_S3_WAKE:-}" != 1 ]; then
        gbos_t2_no_s3
        log "hook: apple t2 sleep: T2_SLEEP=$_t2s_mode NOT applied, screen-off idle instead: this kernel has no button.user_wake_only (patch 9102)"
      elif grep -q 'name="Power Button"' "${NEWROOT:-/new}/vendor/etc/excluded-input-devices.xml" 2>/dev/null; then
        gbos_t2_no_s3
        log "hook: apple t2 sleep: T2_SLEEP=$_t2s_mode NOT applied, screen-off idle instead: Android still ignores \"Power Button\""
      else
        log "hook: apple t2 sleep: ACPI S3 on (T2_SLEEP=$_t2s_mode); a person's wake turns the screen on, a clock alarm does not"
      fi
      ;;
    off)
      log "hook: apple t2 sleep: wake lock disabled (T2_SLEEP=off; the kernel's ACPI S3 as it is)"
      ;;
    *)
      gbos_t2_no_s3
      log "hook: apple t2 sleep: T2_SLEEP='$_t2s_mode' unknown, using screen_off (gbos_t2_nosleep)"
      ;;
  esac
}

# System updater (usb/sysupdate.sh, docs/system-update.md). Two optional parts of gbos.rc:
#  - while an update is being tried (gbos/update/state says phase=trying): mark that Android was reached (stage0 then never rolls a new
#    Google build back on its own, /data may be upgraded) and, a minute after boot_completed, record the boot as good (update/boot-ok).
#  - when gbos/gbos86-updater.apk is on the volume: install the app at boot_completed, and the root service the app talks to. The app
#    sets sys.gbos86.sysupdate; the service reads the request from the app's private folder (sysupdate.sh request). Explicit seclabel
#    (init refuses a service without one); no "$" in these lines (init would read it as a property).
gbos_sysupdate_rc() {
  GBOS_SYSUPDATE_RC=; GBOS_SYSUPDATE_START=
  [ -f "$G/sysupdate.sh" ] || return 0
  if [ -f "$G/update/state" ] && grep -qx 'phase=trying' "$G/update/state" 2>/dev/null; then
    sed -n 's/^set=//p' "$G/update/state" > "$G/update/android-started" 2>/dev/null; sync
    GBOS_SYSUPDATE_RC="service gbos_sysupdate_ok /postinstall/busybox sh /postinstall/gbos/sysupdate.sh boot-ok /postinstall/gbos
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled
"
    GBOS_SYSUPDATE_START="    start gbos_sysupdate_ok"
    log "hook: sysupdate: trying set $(sed -n 's/^seq=//p' "$G/update/state") (try $(sed -n 's/^tries=//p' "$G/update/state")); boot-ok service queued"
  fi
  if [ -f "$G/gbos86-updater.apk" ]; then
    GBOS_SYSUPDATE_RC="$GBOS_SYSUPDATE_RC
service gbos_updater_install /postinstall/busybox sh /postinstall/gbos/sysupdate.sh install-app /postinstall/gbos $N
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

service gbos_sysupdate_req /postinstall/busybox sh /postinstall/gbos/sysupdate.sh request
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

on property:sys.gbos86.sysupdate=*
    start gbos_sysupdate_req
"
    GBOS_SYSUPDATE_START="$GBOS_SYSUPDATE_START
    start gbos_updater_install"
    log "hook: sysupdate: updater app service queued (gbos86-updater.apk)"
  fi
}

# Qualcomm ath11k_pci (e.g. QCA6390 on Dell XPS 13 9310): Google's wpa_supplicant config forces aggressive
# roaming (android_force_roaming_enabled=1) and periodic bgscan, while Android's ClientModeImpl and s2idle
# resume re-enable 802.11 power save and PCIe ASPM L1 substates, causing DISASSOC_LOW_ACK, 4WAY_HANDSHAKE_TIMEOUT,
# and htt event stalls. Tune only when ath11k_pci is loaded.
gbos_ath11k_wifi_tuning() {
  _aw_root=${NEWROOT:-/new}
  _aw_pm=${GBOS_PROC_MODULES:-/proc/modules}
  _aw_tmp=${GBOS_TMP:-/tmp}
  _aw_pci=${GBOS_SYS_PCI:-/sys/bus/pci}/drivers/ath11k_pci
  GBOS_ATH11K_PS_RC=
  grep -q '^ath11k_pci ' "$_aw_pm" 2>/dev/null || return 0
  for _aw_d in "$_aw_pci"/*; do
    [ -d "$_aw_d/link" ] || continue
    echo on > "$_aw_d/power/control" 2>/dev/null || true
    for _aw_l in l1_aspm l1_1_aspm l1_2_aspm l1_1_pcipm l1_2_pcipm; do
      [ -w "$_aw_d/link/$_aw_l" ] && echo 0 > "$_aw_d/link/$_aw_l" 2>/dev/null || true
    done
    log "hook: ath11k_pci: disabled PCIe ASPM L1 substates and runtime PM on ${_aw_d##*/}"
  done
  _aw_conf=$_aw_root/vendor/etc/wifi/wpa_supplicant.conf
  if [ -f "$_aw_conf" ]; then
    sed -e 's/^android_force_roaming_enabled=1$/android_force_roaming_enabled=0/' \
        -e 's/^bgscan_enabled=1$/bgscan_enabled=0/' "$_aw_conf" > "$_aw_tmp/wpa_supplicant.conf" \
      && mount --bind "$_aw_tmp/wpa_supplicant.conf" "$_aw_conf" \
      && log "hook: ath11k_pci: disabled forced roaming and bgscan in wpa_supplicant.conf"
  fi
  _aw_ovl=$_aw_root/vendor/etc/wifi/wpa_supplicant_overlay.conf
  if [ -f "$_aw_ovl" ]; then
    grep -v '^bgscan=' "$_aw_ovl" > "$_aw_tmp/wpa_supplicant_overlay.conf" \
      && mount --bind "$_aw_tmp/wpa_supplicant_overlay.conf" "$_aw_ovl" \
      && log "hook: ath11k_pci: removed bgscan from wpa_supplicant_overlay.conf"
  fi
  _aw_reg=
  case "${WIFI_COUNTRY:-}" in
    [A-Z][A-Z]) _aw_reg="/vendor/bin/iw reg set $WIFI_COUNTRY; " ;;
  esac
  _aw_cmd="/system/bin/sh -c \"${_aw_reg}/vendor/bin/iw dev wlan0 set power_save off 2>/dev/null; while true; do sleep 15; /vendor/bin/iw dev wlan0 get power_save 2>/dev/null | grep -q 'Power save: on' && /vendor/bin/iw dev wlan0 set power_save off 2>/dev/null; done\""
  GBOS_ATH11K_PS_RC="service gbos_ath11k_ps $_aw_cmd
    user root
    group root net_admin
    seclabel u:r:shell:s0
    disabled

on property:init.svc.wpa_supplicant=running
    start gbos_ath11k_ps

on property:init.svc.wpa_supplicant_mainline=running
    start gbos_ath11k_ps

on property:sys.boot_completed=1
    exec_background - root root -- /system/bin/settings put global wifi_scan_always_enabled 0"
}

# Bundled third-party APKs (gbos/apps/*.apk, usb/apps_install.sh): install them with pm at boot_completed when the
# folder holds any apk. Root init service (explicit seclabel; init refuses a service without one), oneshot/disabled,
# started from the on property:sys.boot_completed=1 block below. No "$" in these .rc lines (init reads it as a property).
gbos_apps_rc() {
  GBOS_APPS_RC=; GBOS_APPS_START=
  [ -f "$G/apps_install.sh" ] || return 0
  set -- "$G/apps"/*.apk
  [ -e "$1" ] || return 0
  GBOS_APPS_RC="service gbos_apps_install /postinstall/busybox sh /postinstall/gbos/apps_install.sh /postinstall/gbos $N
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled
"
  GBOS_APPS_START="    start gbos_apps_install"
  log "hook: bundled apps install service queued ($(ls "$G/apps"/*.apk 2>/dev/null | wc -l | tr -d ' ') apk)"
}

# Logcat to the stick: expose the USB volume inside Android at /postinstall, and overlay
# /system/etc/init with a copy plus gbos.rc (a logcat service writing to this boot's log dir).
# "vid:pid" (lower-case hex, as in Android's IDC file names) of every touchpad that is not on USB, from /proc/bus/input/devices.
# "gbos_touchpads t2": of an Apple T2 Mac's own trackpad instead, which is on USB inside the T2 (the keyboard has the same name and ids).
# INPUTS= is only for tests.
gbos_touchpads() {
  awk -v RS= -F'\n' -v t2="${1:-}" '{
    bus = ""; v = ""; p = ""; name = ""
    for (i = 1; i <= NF; i++) {
      if ($i ~ /^I: /) { n = split($i, a, " "); for (j = 1; j <= n; j++) {
        if (a[j] ~ /^Bus=/) bus = substr(a[j], 5); if (a[j] ~ /^Vendor=/) v = substr(a[j], 8); if (a[j] ~ /^Product=/) p = substr(a[j], 9) } }
      if ($i ~ /^N: Name=/) name = tolower($i)
    }
    if (t2 != "") { if (tolower(v) == "05ac" && p != "" && name ~ /apple internal keyboard \/ trackpad/) print "05ac:" tolower(p) }
    else if (name ~ /touchpad|trackpad/ && bus != "0003" && v != "" && p != "") print tolower(v) ":" tolower(p)
  }' ${INPUTS:-/proc/bus/input/devices} 2>/dev/null | sort -u
}

# Apple T2 Mac: adds init's lines (post-fs-data) for its trackpad's IDC file to IDCRC. While the camera runs, the T2 hands trackpad reports
# over in bunches, up to 28 ms late. Android's gesture library goes by arrival time, takes a bunch for a jump to another finger
# ("drumroll") and holds its movement back: the pointer of a MacBookAir8,1 nearly stood still (2027-01-01, docs/apple-t2.md). Google
# switches that filter off for Apple's Magic Trackpad (05ac:030e) too. Nothing else is set: the keyboard has the same ids and reads the
# same file, so device.internal would change its wake-ups. init has to write the file itself: its "copy" refuses every file of the
# gbos volume (mounted umask=000: "Skipping insecure file"). TOUCHPAD_FLICK=0 removes it again, since /data keeps it.
gbos_t2_trackpad_rc() {
  gbos_t2_mac || return 0
  for _tp in $(gbos_touchpads t2); do
    _idc=/data/system/devices/idc/Vendor_${_tp%:*}_Product_${_tp#*:}.idc
    if [ "${TOUCHPAD_FLICK:-1}" = 0 ]; then
      IDCRC="$IDCRC
    rm $_idc"
      log "hook: T2 trackpad $_tp: no IDC (TOUCHPAD_FLICK=0)"
      continue
    fi
    IDCRC="$IDCRC
    write $_idc \"gestureProp.Drumroll_Suppression_Enable = 0\"
    chown system system $_idc
    chmod 0644 $_idc"
    log "hook: T2 trackpad $_tp: IDC without the drumroll filter queued"
  done
}

# Supported USB fingerprint sensors: Goodix MOC (27c6), FocalTech (2808) and Validity/Synaptics 9x (138a:0090, 138a:0097,
# 138a:009d, 06cb:009a). USBDEVS is for regression tests.
gbos_goodix_fp() {
  for d in ${USBDEVS:-/sys/bus/usb/devices}/*; do
    _id=$(cat "$d/idVendor" 2>/dev/null):$(cat "$d/idProduct" 2>/dev/null)
    case "$_id" in
      27c6:6384|27c6:633c|27c6:6f94|2808:a99a|2808:6553|138a:0090|138a:0097|138a:009d|06cb:009a) echo "$_id"; return ;;
    esac
  done
}

# ChromeOS SPI/EC Fingerprint MCU (/dev/cros_fp) running RW firmware.
# CROSFP_DEV and CROSFP_VER are overrides for regression tests.
gbos_cros_fp() {
  [ -c "${CROSFP_DEV:-/dev/cros_fp}" ] || return 1
  if [ -r "${CROSFP_VER:-/sys/class/chromeos/cros_fp/version}" ]; then
    grep -q '^Firmware copy:[[:space:]]*RW' "${CROSFP_VER:-/sys/class/chromeos/cros_fp/version}" 2>/dev/null || return 1
  fi
  echo "cros_fp"
}

# Android must not be able to change the gbos volume. stage0_init.sh mounts it umask=000 (every file and directory 0777) and SELinux is
# permissive, while Android runs root code from it: gbos_fp, soft_gk, the diag scripts, apex_patch.sh, and hook.sh and gbos.cfg on the next
# boot. So any app could get root. vfat permissions belong to the superblock and a vfat remount ignores uid/gid/umask (HANDOFF.md 2026-11-18),
# so they can only change in stage0_init.sh (a kernel rebuild). Here, per mount, Android gets:
#   /postinstall              the volume, read-only, nosuid, nodev (a bind remount: stage0's /gbos, which the FAT shutdown watcher and the
#                             kmsg copier use, stays writable). exec stays: gbos_fp, soft_gk and the camera tools run from it.
#   /postinstall/gbos/logs    a 64 KB tmpfs, mode 0700 root: without CAP_DAC_OVERRIDE (apps, system_server) nothing can look inside.
#   .../logs/boot-N           this boot's log directory ($L), read-write, nosuid, nodev, noexec. Every writer in Android is a root service.
# Root keeps full access to the rest in a mount namespace of its own (apps never see it writable):
#   unshare -m sh -c 'mount -o remount,bind,rw /postinstall && ...'        (audio/audio-profile.sh does this)
# POSTINSTALL_RW=1 in gbos.cfg keeps the old world-writable /postinstall (debug only: any app can then get root).
# PI = Android's /postinstall (/new/postinstall), LOGDIR = $L, N = boot number. Sets GBOS_LOGS_PRIVATE=1 when only root can reach logs/boot-N.
# Lines start with "POSTINSTALL:" in stage0-dmesg.txt; "POSTINSTALL-RW" means apps can write something.
# The system updater's way to write the volume from Android (usb/sysupdate.sh su_stick_rw: stage, cancel, boot-ok): /dev/gbos-rw/stick,
# stage0's /gbos read-write (nosuid, nodev, noexec) inside /dev/gbos-rw, a 0700 root directory on /dev's tmpfs: apps and system_server
# (no CAP_DAC_OVERRIDE) cannot go in. The bind's own root is the FAT's umask=000 root directory, so the 0700 directory must stay above
# it, never be the mount point. /dev moves into Android with its mounts (as /dev/gbos-system-log). Without it sysupdate.sh falls back
# to a mount namespace of its own. GBOS_DEV and GBOS_VOL are only for tests.
gbos_root_rw() {
  _rd=${GBOS_DEV:-/dev}/gbos-rw
  if { [ -d "$_rd" ] || mkdir -m 0700 "$_rd"; } && chown 0:0 "$_rd" && chmod 0700 "$_rd" && { [ -d "$_rd/stick" ] || mkdir "$_rd/stick"; } &&
     mount --bind "${GBOS_VOL:-/gbos}" "$_rd/stick"; then
    mount -o remount,bind,nosuid,nodev,noexec "$_rd/stick" 2>/dev/null || log "hook: POSTINSTALL: /dev/gbos-rw/stick stays suid/dev/exec (remount failed)"
    log "hook: POSTINSTALL: the system updater writes the volume through /dev/gbos-rw/stick (root only)"
    return 0
  fi
  log "hook: POSTINSTALL: /dev/gbos-rw/stick FAILED: the system updater falls back to a mount namespace of its own"
  return 1
}

gbos_postinstall_lockdown() { # PI LOGDIR N
  GBOS_LOGS_PRIVATE=0
  if [ "${POSTINSTALL_RW:-0}" = 1 ]; then
    log "hook: POSTINSTALL-RW: /postinstall left writable for every app (POSTINSTALL_RW=1 in gbos.cfg; any app can get root; debug only)"
    return 0
  fi
  if ! mount -o remount,bind,ro,nosuid,nodev "$1"; then
    log "hook: POSTINSTALL-RW: read-only remount of /postinstall FAILED: every app can write gbos/ (and get root)"
    return 1
  fi
  gbos_root_rw
  _pl=$1/gbos/logs/boot-$3
  if mount -t tmpfs -o mode=0700,size=64k,nosuid,nodev,noexec gbos-logs "$1/gbos/logs"; then
    if mkdir -m 0700 "$_pl" && mount --bind "$2" "$_pl"; then
      GBOS_LOGS_PRIVATE=1
      mount -o remount,bind,nosuid,nodev,noexec "$_pl" || log "hook: POSTINSTALL: logs/boot-$3 stays exec (noexec remount failed)"
      log "hook: POSTINSTALL: /postinstall read-only for Android; logs/boot-$3 writable by root only"
      return 0
    fi
    umount "$1/gbos/logs" 2>/dev/null
  fi
  # No root-only gateway: this boot's log directory directly (on the FAT's logs/boot-N); apps can write log files, nothing else.
  if mount --bind "$2" "$_pl"; then
    mount -o remount,bind,nosuid,nodev,noexec "$_pl" 2>/dev/null
    log "hook: POSTINSTALL-RW: /postinstall read-only, but the root-only logs gateway FAILED: apps can write logs/boot-$3"
    return 0
  fi
  log "hook: POSTINSTALL: /postinstall read-only, logs/boot-$3 bind FAILED: no logcat or diag logs from Android this boot"
  return 1
}

# Log file for a service that runs as uid system (gbos_fp appends fingerprint.txt itself; it is the only non-root writer). logs/boot-N is
# root-only (above), and vfat has no per-file owner, so the service gets that one file through /dev/gbos-system-log (mode 0500, owner
# system: it can open the file, O_CREAT included, but not create others): a bind of $L/NAME. Only system and root can reach it, nothing
# else of the volume is writable for them, and the lines still land
# in logs/boot-N/NAME. /dev moves into Android with its mounts (stage0's mount --move). Prints the path to give the service: the logs path
# itself when the logs are not root-only (POSTINSTALL_RW=1 or a fallback) or when the bind fails (then the service logs to logcat only).
# GBOS_DEV is only for tests.
gbos_system_log() { # NAME
  _sd=${GBOS_DEV:-/dev}/gbos-system-log
  if [ "${GBOS_LOGS_PRIVATE:-0}" = 1 ]; then
    if { [ -d "$_sd" ] || mkdir -m 0700 "$_sd"; } && : >> "$L/$1" && : >> "$_sd/$1" && mount --bind "$L/$1" "$_sd/$1" &&
       chmod 0500 "$_sd" && chown 1000:1000 "$_sd"; then
      mount -o remount,bind,nosuid,nodev,noexec "$_sd/$1" 2>/dev/null
      log "hook: POSTINSTALL: logs/boot-$N/$1 writable by system through /dev/gbos-system-log/$1"
      echo "/dev/gbos-system-log/$1"
      return 0
    fi
    log "hook: POSTINSTALL: /dev/gbos-system-log/$1 bind FAILED: that service's file log stays empty (logcat only)"
  fi
  echo "/postinstall/gbos/logs/boot-$N/$1"
}

if mount --bind /gbos /new/postinstall; then
  gbos_postinstall_lockdown /new/postinstall "$L" "$N"
  mkdir -p /tmp/sysinit && cp -a /new/system/etc/init/. /tmp/sysinit/
if [ -f /tmp/sysinit/gscutil.rc ]; then
  rm -f /tmp/sysinit/gscutil.rc && log "hook: gscutil disabled (no Google GSC; avoids /dev/tpm0 wait)"
fi
  rm -f /tmp/sysinit/gscd.rc   # gscd needs Google's security chip (/dev/tpm0); it only crash-loops here
  rm -f /tmp/sysinit/timberslide.rc # timberslide needs ChromeOS EC (/dev/cros_ec); crash-loops on generic PCs
  # check_tpm_clear asks Google's security chip (gscutil/gscd, removed above) whether the TPM was cleared: it always fails here
  # ("HostGscdBusBinderInterfaceUnavailable", exit 76) after 5 s, every boot (Latitude 7320 boot 51), and the TPM is Windows' anyway.
  rm -f /tmp/sysinit/check_tpm_clear.rc
  rm -f /tmp/sysinit/udsattestation.rc # udsattestation needs Titan C security chip; loops on generic PCs
  rm -f /tmp/sysinit/mmd.rc            # disable mmd & 24GB zram/8GB disk swap on pendrive
  # RESOLUTION in gbos.cfg: logical display size (e.g. 2400x1350) that SurfaceFlinger renders at and the
  # display hardware scales to the 1920x1080 panel, so everything looks smaller with stock density.
  case "$RESOLUTION" in [0-9]*x[0-9]*) WMSIZE=$RESOLUTION;; *) WMSIZE=reset;; esac
  # Touchpad flicks: Android's touchpad gesture engine holds motion back for Change_Timeout (200 ms) after touchdown, so a quick flick
  # (40-160 ms) never moves the cursor (Dell Inspiron 14 Plus 7440, Goodix 27C6:0D53, issue 17). Android reads a per-device IDC file
  # from /data/system/devices/idc/Vendor_<vid>_Product_<pid>.idc: one is written for every non-USB touchpad found now, at post-fs-data.
  # TOUCHPAD_FLICK=0 in gbos.cfg turns it off.
  # The Trusty security VM never answers here (software KeyMint/Gatekeeper replace it) but spins one CPU core at 100%: stopped once
  # booted. TRUSTY_VM=1 in gbos.cfg keeps it running (for debugging).
  if [ "${TRUSTY_VM:-0}" = 1 ]; then TRUSTYSTOP="# gbos: Trusty VM kept (TRUSTY_VM=1)"; else TRUSTYSTOP="stop trusty_security_protected_vm_launcher"; fi
  # gbos_skip_setup marks setup as done (user_setup_complete, device_provisioned, ro.setupwizard.mode=DISABLED): only with SKIP_SETUP=1.
  if [ "${SKIP_SETUP:-1}" != 0 ]; then SKIPSETUP_START="    start gbos_skip_setup"; else SKIPSETUP_START="    # gbos: SetupWizard runs (SKIP_SETUP=0)"; fi
  # CPU governor/EPP after boot (gbos_cpu_power in optimize.sh): with a hardware GPU, undo the boot-time "performance" at
  # boot_completed. exec, so it is done before powertool's own boot_completed exec (vendor rc), which then sets Google's default.
  # Software rendering or CPU_PERFORMANCE=1: kept at "performance" (optimize.sh re-applies it after powertool).
  if [ "${CPUPERF:-0}" = 1 ]; then CPURC="# gbos: CPU kept at performance (software rendering or CPU_PERFORMANCE=1), see optimize.sh"
  else CPURC="exec u:r:shell:s0 root root -- /system/bin/sh /postinstall/gbos/optimize.sh cpu balanced"; fi
# Detect Intel IPU7 (Lunar Lake 8086:645d) or IPU7.5 (Panther Lake 8086:b05d) ISP PCI hardware.
gbos_has_ipu7() {
  for _p in ${SYSFS:-/sys}/bus/pci/devices/*; do
    [ "$(cat "$_p/vendor" 2>/dev/null)" = 0x8086 ] || continue
    case "$(cat "$_p/device" 2>/dev/null)" in
      0x645d|0xb05d) return 0 ;;
    esac
  done
  grep -qx 'XPS 13 9350' /sys/class/dmi/id/product_name 2>/dev/null
}

  # The Surface sleep guard is a daemon and must not be restarted on other laptops. The Latitude camera bridge is opt-in.
  if grep -qi 'Surface' /sys/class/dmi/id/product_name 2>/dev/null; then
    SURFACESTART="start gbos_camera
    start gbos_sleep_guard"
  elif grep -qx 'Latitude 7320 Detachable' /sys/class/dmi/id/product_name 2>/dev/null &&
       [ "${CAMERA_BRIDGE:-0}" = 1 ]; then
    SURFACESTART="start gbos_camera"
  elif [ "${CAMERA_IPU7:-1}" != 0 ] && gbos_has_ipu7 &&
       [ -s "$G/ipu7hal/root.tgz" ] && [ -f "$G/ipu7hal/ipu7-camera-bridge.sh" ]; then
    SURFACESTART="start gbos_ipu7_camera"
  else
    SURFACESTART="# gbos: no DMI-approved camera bridge or Surface sleep guard"
  fi
  # IPTSD creates a virtual device with INPUT_PROP_DIRECT. Give Android an explicit built-in touchscreen
  # IDC before InputReader starts; init's copy builtin rejects files sourced from the stick's vfat mount.
  GBOS_IPTS_IDC_START=
  if grep -q 'Name="IPTS 1B96:0979 Touchscreen"' /proc/bus/input/devices 2>/dev/null; then
    GBOS_IPTS_IDC_START="    start gbos_surface_laptop1_touch_idc"
    log "hook: Surface Laptop 1 IPTS touchscreen detected; Android touchscreen IDC queued"
  fi
  IDCRC=
  if [ "${TOUCHPAD_FLICK:-1}" != 0 ]; then
    for tp in $(gbos_touchpads); do
      IDCN=Vendor_${tp%:*}_Product_${tp#*:}.idc
      printf 'device.internal = 1\ntouch.deviceType = touchPad\ngestureProp.Drumroll_Suppression_Enable = 0\ngestureProp.Change_Timeout = 0.02\n' > $L/$IDCN \
        && IDCRC="$IDCRC
    copy /postinstall/gbos/logs/boot-$N/$IDCN /data/system/devices/idc/$IDCN
    chown system system /data/system/devices/idc/$IDCN
    chmod 0644 /data/system/devices/idc/$IDCN" && log "hook: touchpad $tp: IDC with Change_Timeout=0.02 queued"
    done
    if [ -f $G/surface/Vendor_045e_Product_0c9f.idc ]; then
      IDCRC="$IDCRC
    copy /postinstall/gbos/surface/Vendor_045e_Product_0c9f.idc /data/system/devices/idc/Vendor_045e_Product_0c9f.idc
    chown system system /data/system/devices/idc/Vendor_045e_Product_0c9f.idc
    chmod 0644 /data/system/devices/idc/Vendor_045e_Product_0c9f.idc" && log "hook: Surface precision touchpad IDC queued"
    fi
  fi
  gbos_t2_trackpad_rc
  [ -z "$IDCRC" ] || IDCRC="    mkdir /data/system 0775 system system
    mkdir /data/system/devices 0775 system system
    mkdir /data/system/devices/idc 0775 system system$IDCRC"
  # Google's power HAL (libperfmgr) writes the GPU interrupt's CPU affinity through /dev/power/irq-by-name/xe, a link that
  # vendor's set_power_symlinks makes only for the xe driver. On i915 every write failed (1,374 "Failed to write to node" in
  # boot-5's logcat, 2026-11-22) and the media-playback IRQ hint never applied. Point the same name at i915's interrupt; the IRQ
  # number is the same kernel's after switch_root, so it is resolved here and the .rc line needs no shell.
  GBOS_GPU_IRQ_LINK=
  if [ "${GPU_IRQ_LINK:-1}" = 1 ] && ! ls -d ${GBOS_PROC_IRQ:-/proc/irq}/*/xe >/dev/null 2>&1; then
    for _gi in ${GBOS_PROC_IRQ:-/proc/irq}/*/i915; do
      [ -e "$_gi" ] || break
      _gi=${_gi%/i915}; _gi=/proc/irq/${_gi##*/}
      GBOS_GPU_IRQ_LINK="on property:init.svc.vendor.set_power_symlinks=stopped
    symlink $_gi /dev/power/irq-by-name/xe"
      log "hook: power HAL: /dev/power/irq-by-name/xe -> $_gi (i915's interrupt; vendor only links xe)"
      break
    done
  fi
  GBOS_SENSOR_TRIAL_START=
  GBOS_TABLET_MODE_START=
  GBOS_TABLET_MODE_SERVICE=
  GBOS_ROTATION_OVERRIDE_PROP=
  GBOS_VIRTUAL_LID_START=
  GBOS_VIRTUAL_LID_SERVICE=
  GBOS_T2_SLEEP_BOOT=
  GBOS_CAMERA_CAPTURE_START=
  GBOS_CAMERA_CAPTURE_SENSOR=${CAMERA_CAPTURE_SENSOR:-ov5675}
  if [ "${CAMERA_CAPTURE_PROBE:-0}" = 1 ] && [ "${FROM:-}" = stick ] &&
     { [ "$GBOS_CAMERA_CAPTURE_SENSOR" = ov5675 ] || [ "$GBOS_CAMERA_CAPTURE_SENSOR" = ov8856 ]; }; then
    GBOS_CAMERA_CAPTURE_START="    start gbos_camera_capture"
  fi
  if [ "${GBOS_SENSOR_HAL_SELECTED:-0}" = 1 ] && [ -f "$G/sensor_trial_diag.sh" ]; then
    GBOS_SENSOR_TRIAL_START="    start gbos_sensor_trial"
  fi
  # usb/sleepdiag.sh, log logs/boot-N/sleep.txt: what holds the system awake after a screen-off. Default = DEBUG_LOGS
  # (a diagnostic stick), SLEEP_DIAG=1 forces it on, SLEEP_DIAG=0 off.
  GBOS_SLEEPDIAG_START=
  if [ "${SLEEP_DIAG:-${DEBUG_LOGS:-0}}" = 1 ] && [ -f "$G/sleepdiag.sh" ]; then
    GBOS_SLEEPDIAG_START="    start gbos_sleepdiag"
    log "hook: sleep diagnostics queued (sleep.txt)"
  fi
  # SLEEP_TEST=N: once the screen is off, N sleeps in a row (usb/sleepdiag.sh, log logs/boot-N/sleep-test.txt). Only one test per kernel build:
  # a laptop that crashes in it must not begin again after the restart.
  GBOS_SLEEPTEST_START= GBOS_SLEEP_TEST=0
  case "${SLEEP_TEST:-0}" in
    0*|*[!0-9]*) ;;
    *) if grep -qsF "sleeps, kernel $(uname -v)" "$G"/logs/boot-*/sleep-test.txt; then
         log "hook: no sleep test: this kernel has had one (logs/boot-*/sleep-test.txt)"
       else
         GBOS_SLEEP_TEST=$SLEEP_TEST; GBOS_SLEEPTEST_START="    start gbos_sleeptest"
         log "hook: sleep test queued: $SLEEP_TEST sleeps"
       fi ;;
  esac
  # Button key log (gbos_keylog in hwdetect.sh, logs/boot-N/keys.txt): button devices and power/volume/mute keys only. KEY_LOG=0 = off.
  GBOS_KEYLOG_START=
  if [ "${KEY_LOG:-1}" != 0 ] && [ -f "$G/hwdetect.sh" ]; then
    GBOS_KEYLOG_START="    start gbos_keylog"
  fi
  GBOS_POWERBTN_CMD=$(gbos_power_button_cmd "${POWER_BUTTON:-auto}")
  GBOS_POWERBTN_START=
  if [ -n "$GBOS_POWERBTN_CMD" ]; then
    GBOS_POWERBTN_START="    start gbos_powerbtn"
    log "hook: power button: $GBOS_POWERBTN_CMD (POWER_BUTTON=${POWER_BUTTON:-auto})"
  fi
  # usb/phonehub_fix.sh + phonehub-tool.jar, log logs/boot-N/phonehub-fix.txt: Phone Hub flags/settings in /data. PHONEHUB_FIX=0 = off.
  GBOS_PHONEHUB_START=
  if [ "${PHONEHUB_FIX:-1}" != 0 ] && [ -f "$G/phonehub_fix.sh" ] && [ -f "$G/phonehub-tool.jar" ]; then
    GBOS_PHONEHUB_START="    start gbos_phonehub_fix"
    log "hook: phone hub settings service queued (phonehub-fix.txt)"
  fi
  gbos_tablet_mode_config
  gbos_virtual_lid_config
  gbos_t2_sleep_config
  gbos_sysupdate_rc
  gbos_thermal_hal_select
  gbos_ath11k_wifi_tuning
  gbos_apps_rc
  FPRC=
  if [ "${FINGERPRINT:-1}" != 0 ]; then
    if [ -x "$G/gbos_fp" ]; then
      FPDEV=$(gbos_goodix_fp)
      [ -z "$FPDEV" ] && FPDEV=$(gbos_cros_fp || true)
      if [ -n "$FPDEV" ]; then
        # --no-gbos-install lets a live boot delete old-style (GBOS-<id>-...) sensor templates of earlier
        # live boots. Only when neither stage0 ($SYS) nor findfs now sees a GBOSSYS install: an install
        # may still use such a template, and a disk that was slow to appear must not count as "none".
        # --installed: this boot is the NVMe install (stage0 FROM=nvme), the only boot that gets a
        # persistent /data, so the HAL may delete old-style templates of a /data that no longer exists.
        FPARGS=
        if [ "${FROM:-}" = nvme ]; then
          FPARGS=" --installed"
        elif [ -z "${SYS:-}" ] && [ -z "$(findfs LABEL=GBOSSYS 2>/dev/null)" ]; then
          FPARGS=" --no-gbos-install"
        fi
        [ "${FINGERPRINT_REPLACE_FOREIGN:-0}" = 1 ] && FPARGS="$FPARGS --replace-foreign"
        FPLOG=$(gbos_system_log fingerprint.txt)
        case "$FPDEV" in
          138a:*|06cb:*)
            # Validity 9x derives its pre-TLS key from DMI product_name + product_serial; product_serial is
            # mode 0400 root:root, so pass both to gbos_fp (uid system) via a root/system-only file in /dev.
            _fp_dmi_dir=${GBOS_DMI:-/sys/class/dmi/id}
            _fp_prod=$(cat "$_fp_dmi_dir/product_name" 2>/dev/null || true)
            _fp_ser=$(cat "$_fp_dmi_dir/product_serial" 2>/dev/null || true)
            if [ -n "$_fp_prod" ] && [ -n "$_fp_ser" ]; then
              printf '%s\n%s\n' "$_fp_prod" "$_fp_ser" > "${GBOS_DEV:-/dev}/gbos-fp-dmi" 2>/dev/null &&
                chown 1000:1000 "${GBOS_DEV:-/dev}/gbos-fp-dmi" 2>/dev/null &&
                chmod 0400 "${GBOS_DEV:-/dev}/gbos-fp-dmi" 2>/dev/null || true
            fi
            ;;
        esac
        FPRC="# Experimental USB MOC fingerprint HAL for $FPDEV.
service gbos_fp /postinstall/gbos/gbos_fp$FPARGS --log $FPLOG
    class hal
    user system
    group system usb
    seclabel u:r:hal_fingerprint_default:s0
    interface aidl android.hardware.biometrics.fingerprint.IFingerprint/default
    disabled
    oneshot
on post-fs-data
    mkdir /data/vendor/crosfp 0770 system system
    mkdir /data/vendor/crosfp/gbos_fp 0770 system system
    start gbos_fp"
        # usb/ror_clear.sh, log logs/boot-N/ror.txt: undoes Play services' resume-on-reboot request of every boot, which
        # otherwise makes the second unlock of a boot password-only (no fingerprint).
        if [ -f "$G/ror_clear.sh" ]; then
          FPRC="$FPRC
service gbos_ror_clear /system/bin/sh /postinstall/gbos/ror_clear.sh /postinstall/gbos/logs/boot-$N/ror.txt
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled
on property:sys.boot_completed=1
    start gbos_ror_clear"
        fi
        log "hook: fingerprint: starting gbos_fp HAL for $FPDEV${FPARGS:+ ($FPARGS)}"
      else
        log "hook: fingerprint: no supported USB sensor; CrosFP left as-is"
      fi
    else
      log "hook: fingerprint: gbos_fp binary missing; CrosFP left as-is"
    fi
  fi
  # Debug backchannel, off by default: with RUN_SH_BACKCHANNEL=1 in gbos.cfg, a gbos/run.sh put on the volume (from another computer) is
  # moved into this boot's log directory now, and gbos_sync runs logs/boot-N/run.sh as root (output in logs/boot-N/run.log, then deletes it).
  # Only while that directory is reachable by root alone (gbos_postinstall_lockdown above): any other writer of it would get root within 5 s.
  # Only for debugging a laptop with no shell or adb; remove the line afterwards.
  GBOS_RUN_SH=
  if [ "${RUN_SH_BACKCHANNEL:-0}" = 1 ] && [ "${GBOS_LOGS_PRIVATE:-0}" = 1 ]; then
    GBOS_RUN_SH="if [ -f /postinstall/gbos/logs/boot-$N/run.sh ]; then sh /postinstall/gbos/logs/boot-$N/run.sh > /postinstall/gbos/logs/boot-$N/run.log 2>&1; rm -f /postinstall/gbos/logs/boot-$N/run.sh; fi; "
    if [ -f $G/run.sh ]; then mv -f $G/run.sh $L/run.sh || log "hook: RUN_SH_BACKCHANNEL=1: cannot move gbos/run.sh into logs/boot-$N"; fi
    log "hook: RUN_SH_BACKCHANNEL=1: gbos_sync runs gbos/logs/boot-$N/run.sh as root (debug only)"
  elif [ "${RUN_SH_BACKCHANNEL:-0}" = 1 ]; then
    log "hook: RUN_SH_BACKCHANNEL=1 ignored: logs/boot-$N is not root-only this boot (see the POSTINSTALL lines)"
  elif [ -f $G/run.sh ]; then
    log "hook: gbos/run.sh present but ignored (RUN_SH_BACKCHANNEL is not 1 in gbos.cfg)"
  fi
  GBOS_BERBERIS_PROPS=""
  _nb_rc_want=""
  case "${NATIVE_BRIDGE:-auto}" in
    ndk|berberis|libndk_translation.so) _nb_rc_want=ndk ;;
    houdini|libhoudini.so) _nb_rc_want=houdini ;;
    *) grep -q 'AuthenticAMD' "${CPUINFO:-/proc/cpuinfo}" 2>/dev/null && _nb_rc_want=ndk || _nb_rc_want=houdini ;;
  esac
  if [ "$_nb_rc_want" = ndk ] && [ -n "${G:-}" ] && [ -f "$G/berberis17.tar.gz" ]; then
    GBOS_BERBERIS_PROPS="    setprop berberis.mode heavy-optimize"
  fi
  cat > /tmp/sysinit/gbos.rc <<RC
# Rotate at 1 MB: on this stick, data written past ~4 MB of a file that stays open never reaches
# the FAT cluster chain before power-off (fsck: "size ... should at most be 4046848"). Rotating
# closes each file; logcat.txt is newest, then logcat.txt.1, .2, ...
# Rotate at 1 MB, keep last 10 files to reduce USB flash drive write wear and I/O latency
service gbos_logcat /system/bin/logcat -b all -v threadtime -r 1024 -n 10 -f /postinstall/gbos/logs/boot-$N/logcat.txt$GBOS_LOGCAT_FILTER
    user root
    group root log
    seclabel u:r:shell:s0

# The first 10 minutes on their own: logcat.txt's 11 MB ring covered only the last 5.8 h of a 6.9 h boot (boot 19), so the start,
# where most failures are, was gone. 41 files of 1 MB is room for well over 10 minutes; timeout then stops it for the rest of the boot.
service gbos_logcat_boot /system/bin/timeout 600 /system/bin/logcat -b all -v threadtime -r 1024 -n 40 -f /postinstall/gbos/logs/boot-$N/logcat-boot.txt$GBOS_LOGCAT_FILTER
    user root
    group root log
    seclabel u:r:shell:s0
    oneshot

# Crash buffer only (FATAL EXCEPTION / native crashes): small, so it survives a hard power-off.
service gbos_crashlog /system/bin/logcat -b crash -v threadtime -f /postinstall/gbos/logs/boot-$N/crash.txt
    user root
    group root log
    seclabel u:r:shell:s0

# App Cast attestation capture (started only when APPCAST_DEBUG=1, see gbos_configure_appcast_debug).
# Own filterspec: the key tags at VERBOSE plus everything else at INFO (so the streaming app and the
# phone-side verdict still show), independent of GBOS_LOGCAT_FILTER which drops keystore2 to :F.
service gbos_appcast_log /system/bin/logcat -b all -v threadtime -r 1024 -n 20 -f /postinstall/gbos/logs/boot-$N/appcast.txt MultideviceSync:V Phenotype:V keystore2:V RemoteProvisioning:V IRPC:V *:I
    user root
    group root log
    seclabel u:r:shell:s0

# The laptop is usually powered off by hand, so flush the logs to the stick every 5 s.
# GBOS_RUN_SH is empty unless RUN_SH_BACKCHANNEL=1 (see above). hook.sh expands it here, so init never sees a property reference.
service gbos_sync /system/bin/sh -c "while true; do sleep 5; ${GBOS_RUN_SH}sync; done"
    user root
    group root
    seclabel u:r:shell:s0

# Sound diagnostics, 60 s after boot: ALSA cards/PCMs/codec (incl. control names) and audioserver state.
service gbos_audiodiag /system/bin/sh -c "sleep 60; cd /proc/asound; ( head -n 3000 cards pcm devices card*/id card*/codec*; ls -l /dev/snd; grep '^N: Name' /proc/bus/input/devices; dumpsys media.audio_flinger; dumpsys media.audio_policy ) > /postinstall/gbos/logs/boot-$N/audio.txt 2>&1; sh /postinstall/gbos/audio/mixdiag.sh $N"
    user root
    group root audio
    seclabel u:r:shell:s0
    oneshot

# Sensors diagnostics, 60 s after boot: active HAL config, IIO values/access labels, service and framework enumeration.
service gbos_sensordiag /system/bin/sh /postinstall/gbos/sensordiag.sh /postinstall/gbos/logs/boot-$N/sensors.txt
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

service gbos_sleepdiag /system/bin/sh /postinstall/gbos/sleepdiag.sh /postinstall/gbos/logs/boot-$N/sleep.txt
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

service gbos_sleeptest /system/bin/sh /postinstall/gbos/sleepdiag.sh /postinstall/gbos/logs/boot-$N/sleep-test.txt $GBOS_SLEEP_TEST
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Phone Hub flags and settings in Android's /data (usb/phonehub_fix.sh), polls up to 30 min for a signed-in user.
service gbos_phonehub_fix /system/bin/sh /postinstall/gbos/phonehub_fix.sh /postinstall/gbos /postinstall/gbos/logs/boot-$N/phonehub-fix.txt
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

service gbos_sensor_trial /system/bin/sh /postinstall/gbos/sensor_trial_diag.sh /postinstall/gbos/logs/boot-$N/sensor-trial.txt
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

$GBOS_TABLET_MODE_SERVICE

$GBOS_VIRTUAL_LID_SERVICE

$GBOS_SYSUPDATE_RC

$GBOS_APPS_RC

# Gservices overrides for the SetupWizard's OTA step (BLOCK_OTA, see above): retried while GoogleServicesFramework starts.
service gbos_gservices_ota /system/bin/sh -c "for t in 1 2 3 4 5 6 7 8 9 10 11 12; do date; content update --uri content://com.google.android.gsf.gservices/override --bind $GBOS_GSERVICES_OTA_BIND && echo ok && break; sleep 10; done > /postinstall/gbos/logs/boot-$N/gservices-ota.txt 2>&1"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Capture camera probe state as soon as Android finishes booting.
service gbos_cameradiag /system/bin/sh -c ". /postinstall/gbos/hwdetect.sh; ( date; gbos_report_camera_bus_devices; gbos_report_camera_media_graph; gbos_report_camera_debug ) > /postinstall/gbos/logs/boot-$N/camera.txt 2>&1"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

service gbos_camera_capture /system/bin/sh /postinstall/gbos/installer/bin/camera-capture-diag.sh /postinstall/gbos/logs/boot-$N/camera-capture.txt $GBOS_CAMERA_CAPTURE_SENSOR
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# DRM card0 is configured directly in stage0_init before Android init starts.
on early-init
    # /dev/input, /dev/dri and /dev/snd were made by stage0's mdev before Android, so they carry tmpfs instead of their policy
    # labels (input_device, gpu_device, audio_device): boot-5 (2026-11-22) logged denials for touchpad-inhibitor, the composer,
    # surfaceflinger and system_server on them, hidden only by permissive mode.
    restorecon_recursive /dev/input
    restorecon_recursive /dev/dri
    restorecon_recursive /dev/snd
    setprop sys.gbos_dri_fixed 1
$GBOS_ROTATION_OVERRIDE_PROP
on property:sys.gbos_dri_fixed=1
    restart vendor.drm-widevine-hal
$GBOS_GPU_IRQ_LINK

on post-fs-data
$IDCRC
$GBOS_IPTS_IDC_START
on boot
    setprop persist.zygote.zygote_next.start_on_boot false
    start gbos_nativezygote
$GBOS_VIRTUAL_LID_START
$GBOS_T2_SLEEP_BOOT
on property:sys.boot_completed=1
$GBOS_DRM_DEBUG_STOP
$GBOS_KVM_TRACE_STOP
    # Speakup synth hardware probe causes kernel panic if unassigned
    write /sys/accessibility/speakup/synth none
    # CPU governor/EPP back to Google's powertool (hardware GPU), see CPURC in hook.sh.
    $CPURC
    $TRUSTYSTOP
$SKIPSETUP_START
    start gbos_optimize
    start gbos_powerdiag
    start gbos_sensordiag
$GBOS_SLEEPDIAG_START
$GBOS_SLEEPTEST_START
$GBOS_KEYLOG_START
$GBOS_POWERBTN_START
$GBOS_TABLET_MODE_START
$GBOS_SYSUPDATE_START
$GBOS_APPS_START
    start gbos_gservices_ota
$GBOS_PHONEHUB_START
$GBOS_SENSOR_TRIAL_START
    start gbos_cameradiag
$GBOS_CAMERA_CAPTURE_START
    start gbos_devname
    start gbos_talkback
    start gbos_iptsd
    $SURFACESTART
    start gbos_wmsize
$GBOS_DEBUG_DIAGNOSTIC_START
    start gbos_ksu

# update_engine runs normally to satisfy GMS binder without crashing

# Skip SetupWizard completely and launch desktop (animations/blur are handled by optimize.sh, software rendering only)
service gbos_skip_setup /system/bin/sh -c "sleep 1; settings put --user 0 secure user_setup_complete 1; settings put --user 10 secure user_setup_complete 1; settings put secure user_setup_complete 1; settings put global device_provisioned 1; settings put global setup_wizard_has_run 1; settings put global force_resizable_activities 1; settings put global enable_freeform_support 1; settings put global ota_disable_automatic_update 1; settings put global auto_system_update 0; setprop ro.setupwizard.mode DISABLED; am start --user 10 -a android.intent.action.MAIN -c android.intent.category.HOME 2>/dev/null; am start -n com.google.android.apps.nexuslauncher/.NexusLauncherActivity -a android.intent.action.MAIN -c android.intent.category.HOME 2>/dev/null"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot

# GBOS System, Gaming and RAM Optimization Service
service gbos_optimize /system/bin/sh /postinstall/gbos/optimize.sh
    user root
    group root
    seclabel u:r:shell:s0
    oneshot

# Touchpad desktop defaults (optimize.sh touchpad): again once the first real user's storage is unlocked, for a user made after boot.
service gbos_touchpad /system/bin/sh /postinstall/gbos/optimize.sh touchpad
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled
on property:sys.user.10.ce_available=true
    start gbos_touchpad

on property:vendor.powerhal.epp=*
    exec_background u:r:shell:s0 root root -- /system/bin/sh -c "sleep 0.2; /system/bin/sh /postinstall/gbos/optimize.sh cpu guard"
on property:vendor.powerhal.governor=powersave
    exec_background u:r:shell:s0 root root -- /system/bin/sh -c "sleep 0.2; /system/bin/sh /postinstall/gbos/optimize.sh cpu guard"

# Android 17 zygote_next (Native Framework Prototype): its subspecies children die in "Reinitialization" here, so isolated app processes
# (Chrome GPU/sandboxed, WebView) never start: blank app windows. usb/native_zygote.sh keeps the framework flag off and logs zygote_next's
# open fds to logs/boot-N/native-zygote.txt. The script runs for the whole boot (it re-applies the flag every minute), so it is oneshot.
service gbos_nativezygote /system/bin/sh /postinstall/gbos/native_zygote.sh $N
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# AI diagnostics (Magic Pointer / AICore): usb/aidiag.sh writes logs/boot-N/ai-1.txt (90 s) and ai-2.txt (4 min).
# The gbos_aidns_* services run one ping per app uid so aidiag can compare DNS as AICore (10107) with
# as.oss (10118), the Private Compute Services app that does reach Google.
service gbos_aidiag /system/bin/sh /postinstall/gbos/aidiag.sh $N
    user root
    group root
    seclabel u:r:shell:s0
    oneshot

service gbos_aidns_10107 /system/bin/sh -c "(ping -c 1 -W 5 www.google.com; ping -c 2 -W 5 ondevicesafety-pa.googleapis.com) > /dev/aidns_10107.txt 2>&1"
    user 10107
    group inet
    seclabel u:r:shell:s0
    oneshot
    disabled

service gbos_aidns_10118 /system/bin/sh -c "(ping -c 1 -W 5 www.google.com; ping -c 2 -W 5 ondevicesafety-pa.googleapis.com) > /dev/aidns_10118.txt 2>&1"
    user 10118
    group inet
    seclabel u:r:shell:s0
    oneshot
    disabled

service gbos_aidns_10119 /system/bin/sh -c "(ping -c 1 -W 5 www.google.com; ping -c 2 -W 5 ondevicesafety-pa.googleapis.com) > /dev/aidns_10119.txt 2>&1"
    user 10119
    group inet
    seclabel u:r:shell:s0
    oneshot
    disabled

service gbos_aidns_2000 /system/bin/sh -c "(ping -c 1 -W 5 www.google.com; ping -c 2 -W 5 ondevicesafety-pa.googleapis.com) > /dev/aidns_2000.txt 2>&1"
    user 2000
    group inet
    seclabel u:r:shell:s0
    oneshot
    disabled

# KernelSU (the kernel part is built into the kernel, kernel/kernelsu/apply.sh): the userspace
# side is the daemon the kernel starts (/data/adb/ksud) and the manager app, which the kernel
# only accepts with the official signing certificate. Both come from the stick (gbos/ksu/).
# Started twice: at post-fs-data (ksud, before the kernel's init.rc runs it) and after
# boot_completed (the manager app; pm needs the framework).
service gbos_ksu /system/bin/sh /postinstall/gbos/ksu/install.sh $N ${KSU_MANAGER:-1}
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Logical display size (RESOLUTION in gbos.cfg); "reset" = native 1920x1080.
service gbos_wmsize /system/bin/wm size $WMSIZE
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Display diagnostics, 70 s after boot (washed-out colours): DRM atomic state (CTM, gamma, Broadcast RGB,
# colour pipeline), i915 pipe/dither/bpc info, panel EDID, and SurfaceFlinger/colour-mode settings.
# CPU power and temperature, 90 s after boot: cpufreq driver/governor/EPP per policy (gbos_cpu_power in optimize.sh, then Google's
# powertool), the thermal zones and their temperatures (millidegrees C), the gbos-cpu kernel log lines, the thermal/power properties
# and what Android's thermal HAL reports. No shell variables here: init reads $ in an .rc line as a property.
service gbos_powerdiag /system/bin/sh -c "sleep 90; ( grep . /sys/devices/system/cpu/intel_pstate/status /sys/devices/system/cpu/intel_pstate/no_turbo /sys/devices/system/cpu/cpufreq/policy*/scaling_driver /sys/devices/system/cpu/cpufreq/policy*/scaling_governor /sys/devices/system/cpu/cpufreq/policy*/energy_performance_preference /sys/devices/system/cpu/cpufreq/policy*/scaling_cur_freq /sys/class/thermal/thermal_zone*/type /sys/class/thermal/thermal_zone*/temp; dmesg | grep -E 'gbos-cpu|x86_pkg_temp'; getprop | grep -E 'thermal|powertool|powerhal|gbos'; dumpsys thermalservice ) > /postinstall/gbos/logs/boot-$N/power.txt 2>&1"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

service gbos_displaydiag /system/bin/sh -c "sleep 70; ( mount -t debugfs debugfs /sys/kernel/debug; head -n 20000 /sys/kernel/debug/dri/*/state /sys/kernel/debug/dri/*/i915_display_info /sys/kernel/debug/dri/*/i915_display_capabilities /sys/kernel/debug/dri/*/eDP-1/*; echo EDID; od -A x -t x1 /sys/class/drm/card*-eDP-1/edid; dumpsys SurfaceFlinger; dumpsys color_display; dumpsys display; settings list secure; settings list system ) > /postinstall/gbos/logs/boot-$N/display.txt 2>&1"
    user root
    group root graphics
    seclabel u:r:shell:s0
    oneshot

# Touchpad gestures on the Surface Laptop 7: iptsd (a fork) turns the touchpad's raw frames into a multitouch uinput device.
# The script exits at once without surface/iptsd on the stick and when the machine has no such touchpad; oneshot so init does not restart it.
service gbos_iptsd /system/bin/sh /postinstall/gbos/surface/iptsd-run.sh $N
    user root
    group root input
    seclabel u:r:shell:s0
    oneshot
    disabled

# The IPTSD uinput device uses the source HID vendor/product (1B96:0979). Create its
# Android IDC at post-fs-data, before InputReader enumerates the virtual direct-touch device.
service gbos_surface_laptop1_touch_idc /system/bin/sh -c "mkdir -p /data/system/devices/idc && echo 'device.internal = 1' > /data/system/devices/idc/Vendor_1b96_Product_0979.idc && echo 'touch.deviceType = touchScreen' >> /data/system/devices/idc/Vendor_1b96_Product_0979.idc && echo 'touch.orientationAware = 1' >> /data/system/devices/idc/Vendor_1b96_Product_0979.idc && chown system:system /data/system/devices/idc/Vendor_1b96_Product_0979.idc && chmod 0644 /data/system/devices/idc/Vendor_1b96_Product_0979.idc"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Surface Laptop 7 IPU7 webcam bridge daemon
service gbos_camera /system/bin/sh /postinstall/gbos/surface/surface-camera.sh $N
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Dell XPS 13 9350 Lunar Lake IPU7 on-demand webcam bridge
service gbos_ipu7_camera /system/bin/sh /postinstall/gbos/ipu7hal/ipu7-camera-bridge.sh $N
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Surface Laptop 7 lid and sleep guard daemon
service gbos_sleep_guard /system/bin/sh /postinstall/gbos/surface/sleep-guard.sh
    user root
    group root
    seclabel u:r:shell:s0
    disabled

# ACCESSIBILITY=talkback in gbos.cfg: switch Google's TalkBack screen reader on (users 0 and 10, as gbos_skip_setup) so a blind user gets speech
# from the first desktop on, without having to find the setting. Done once per /data (marker file), so turning TalkBack off in Settings
# sticks; in live mode /data is tmpfs, so it is switched on every boot. No shell variables here: init reads $ in an .rc line as a property.
service gbos_talkback /system/bin/sh -c "[ '$ACCESSIBILITY' = talkback ] || exit 0; [ -e /data/local/tmp/.gbos_talkback ] && exit 0; sleep 3; settings put --user 0 secure enabled_accessibility_services com.google.android.marvin.talkback/com.google.android.marvin.talkback.TalkBackService; settings put --user 0 secure accessibility_enabled 1; settings put --user 10 secure enabled_accessibility_services com.google.android.marvin.talkback/com.google.android.marvin.talkback.TalkBackService; settings put --user 10 secure accessibility_enabled 1; touch /data/local/tmp/.gbos_talkback"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Button key log, logs/boot-N/keys.txt (gbos_keylog in hwdetect.sh): events of the button devices and the power/volume/mute keys
# of any device, never other keys. Stops after 600 lines.
service gbos_keylog /system/bin/sh -c ". /postinstall/gbos/hwdetect.sh; gbos_keylog /postinstall/gbos/logs/boot-$N/keys.txt"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Power button short press (POWER_BUTTON in gbos.cfg, gbos_power_button_cmd): Settings.Global power_button_short_press.
service gbos_powerbtn /system/bin/sh -c "sleep 5; $GBOS_POWERBTN_CMD"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# "Device name" in Settings (Settings.Global.device_name): kept in step with DEVICE_MODEL from gbos.cfg.
service gbos_devname /system/bin/sh -c "sleep 15; [ -n '$DEVICE_MODEL' ] && settings put global device_name '$DEVICE_MODEL'"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Software Gatekeeper (gatekeeper/soft_gk.c) in place of the Trusty one, which never answers.
service gbos_soft_gk /postinstall/gbos/soft_gk
    class hal
    user system
    group system
    seclabel u:r:hal_gatekeeper_default:s0
    interface aidl android.hardware.gatekeeper.IGatekeeper/default

$GBOS_THERMAL_HAL_RC

$FPRC

$GBOS_ATH11K_PS_RC

# Trusty security VM (KeyMint/Gatekeeper TEE) as a plain KVM VM: no pKVM on this laptop.
# vendor/build.prop's protected_vm.supported=1 is hidden (see below), so the launcher falls back
# to a non-protected VM; servicemanager starts it on demand for the KeyMint accessors.
on early-init
    setprop ro.boot.hypervisor.vm.supported 1
    # libcutils only uses memfd for apps targeting SDK >= 37; older ones (SetupWizard) go to
    # /dev/ashmem, which needs the Rust ashmem driver. Force memfd (kernel/ashmem_shim answers
    # the ashmem ioctls on memfd).
    setprop sys.use_memfd true
    # Google's product/etc/build.prop sets remote_provisioning.{tee,strongbox}.rkp_only=1: keystore2 then fails every key
    # generation with an attestation challenge ("Trying to get IRPC name" / HARDWARE_TYPE_UNAVAILABLE: the RKP HAL is hidden
    # with Trusty). With 0 it falls back to the KeyMint's own attestation key (km_compat's software one): attested keys
    # generate, with a software-rooted chain that remote verifiers (e.g. the phone side of phone mirroring) still reject.
    setprop remote_provisioning.tee.rkp_only 0
    setprop remote_provisioning.strongbox.rkp_only 0
$GBOS_APPCAST_PROPS
$GBOS_BERBERIS_PROPS
on init && property:trusty.security_vm.enabled=1
    setprop desktop.security_vm.vm_image /system_ext/etc/vm/trusty_vm/desktop_trusty_ext_boot_signed.elf
    setprop trusty.security_vm.vm_cid 200
    setprop trusty.security_vm.nonsecure_vm_ready 1
    setprop ro.hardware.trusty_ipc_dev.gatekeeper VSOCK:200:0
    setprop storageproxyd_system.trusty_ipc_dev VSOCK:200:0

# Start Trusty before clients can connect. KVM tracing is separately opt-in because it is noisy.
on early-fs
$GBOS_KVM_TRACE_SETUP
    # Boot the Trusty VM before any KeyMint/StrongBox client connects (vsock startup race).
    start trusty_security_protected_vm_launcher
$GBOS_KVM_TRACE_ON

on post-fs
$GBOS_LOGCAT_START
    start gbos_sync
    start gbos_crashlog
on post-fs-data
$GBOS_LOGCAT_START
$GBOS_APPCAST_START
    start gbos_sync
    start gbos_crashlog
    # KernelSU: the daemon has to be in /data/adb before the kernel's own init.rc runs it.
    start gbos_ksu
RC
  # Conscrypt (and identical) APEX libcrypto: the APEX is signed, so patch a copy and bind it over the
  # original once apexd has activated every APEX (init.rc's "wait_for_prop apexd.status activated" is in
  # on post-fs-data, before zygote-start). See apex_patch.sh.
  if [ -f $G/apex_patch.sh ] && [ "$(grep -c '^    wait_for_prop apexd.status activated$' /tmp/sysinit/hw/init.rc)" = 1 ]; then
    sed -i 's#^    wait_for_prop apexd.status activated$#&\n    exec u:r:shell:s0 root root -- /system/bin/sh /postinstall/gbos/apex_patch.sh#' /tmp/sysinit/hw/init.rc \
      && log "hook: init.rc runs apex_patch.sh after APEX activation"
  else
    log "hook: apex_patch NOT installed (script missing or init.rc anchor not unique)"
  fi
  mount -t tmpfs -o mode=0755 tmpfs /new/system/etc/init && cp -a /tmp/sysinit/. /new/system/etc/init/ \
    && log "hook: logcat -> gbos/logs/boot-$N/logcat.txt ($(ls /new/system/etc/init | wc -l) rc files)" \
    || log "hook: init overlay FAILED"
else
  log "hook: bind /gbos -> /postinstall FAILED"
fi

# vendor/build.prop overrides. Hide protected_vm.supported=1 (no pKVM here). DENSITY in gbos.cfg
# optionally replaces ro.sf.lcd_density (stock 260); unset keeps stock. To make things smaller without
# touching density, use RESOLUTION instead (gbos_wmsize in gbos.rc above).
# The Latitude's LG LP133WF6 is an sRGB panel, not wide-gamut/HDR like Google's: with these true,
# SurfaceFlinger offers DISPLAY_BT2020 and drm_hwcomposer tags eDP as BT.2020 (pale colours; the
# kernel side is fixed in i915_edp_colorspace.sh). Declare it sRGB-only.
# Auto-detect optimal UI density from connected screen if unset or auto
if [ "$DENSITY" = "auto" ] || [ -z "$DENSITY" ]; then
  DENSITY=
  for _s in /sys/class/drm/card*-*/status; do
    [ -f "$_s" ] || continue
    if grep -q '^connected$' "$_s" 2>/dev/null; then
      _d=$(dirname "$_s")
      if [ -f "$_d/modes" ] && [ -s "$_d/modes" ]; then
        _res=$(head -n1 "$_d/modes" 2>/dev/null | tr -d '\r\n')
        if [ -n "$_res" ]; then
          _w=$(echo "$_res" | cut -d'x' -f1)
          _h=$(echo "$_res" | cut -d'x' -f2)
          if [ "$_w" -le 1366 ]; then
            DENSITY=140
          elif [ "$_w" -le 1600 ]; then
            DENSITY=160
          elif [ "$_w" -le 1920 ]; then
            [ "$_h" -ge 1200 ] && DENSITY=180 || DENSITY=160
          elif [ "$_w" -le 2560 ]; then
            DENSITY=220
          elif [ "$_w" -le 2880 ]; then
            DENSITY=240
          else
            DENSITY=320
          fi
          log "hook: auto-detected resolution ${_res}, calculated density: $DENSITY"
          break
        fi
      fi
    fi
  done
fi
case "$DENSITY" in ''|*[!0-9]*) DENSITY=;; esac

# Auto-detect real laptop device model from DMI if set to auto
if [ "$DEVICE_MODEL" = "auto" ]; then
  _prod=$(cat /sys/class/dmi/id/product_name 2>/dev/null | tr -d '\000\r\n' | sed -e 's/[[:space:]]\+/ /g' -e 's/^ *//; s/ *$//')
  _vend=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null | tr -d '\000\r\n' | sed -e 's/[[:space:]]\+/ /g' -e 's/^ *//; s/ *$//')
  case "$_prod" in
    ''|'None'|'Default string'|'System Product Name'|'To be filled by O.E.M.'|'System Version') _prod="" ;;
  esac
  if [ -n "$_prod" ]; then
    case "$_prod" in
      *"$_vend"*) DEVICE_MODEL="$_prod" ;;
      *) DEVICE_MODEL="$_vend $_prod" ;;
    esac
    DEVICE_MODEL=$(echo "$DEVICE_MODEL" | sed 's/^ *//; s/ *$//')
    command -v log >/dev/null 2>&1 && log "hook: auto-detected device model: $DEVICE_MODEL"
  else
    DEVICE_MODEL=""
  fi
fi
# Auto-detect real laptop serial from DMI if set to auto
if [ "$DEVICE_SERIAL" = "auto" ]; then
  _ser=$(cat /sys/class/dmi/id/product_serial 2>/dev/null | tr -d '\000\r\n' | sed -e 's/[^a-zA-Z0-9]//g')
  case "$_ser" in
    ''|'None'|'Defaultstring'|'SystemSerialNumber'|'TobefilledbyOEM') _ser="" ;;
  esac
  if [ -n "$_ser" ]; then
    DEVICE_SERIAL="$_ser"
    command -v log >/dev/null 2>&1 && log "hook: auto-detected device serial: $DEVICE_SERIAL"
  else
    DEVICE_SERIAL=""
  fi
fi
DROP='^ro.boot.hypervisor.protected_vm.supported=|^ro.surface_flinger.has_wide_color_display=|^ro.surface_flinger.has_HDR_display='
GPU_HDR=false
GPU_HDR_DYNAMIC=0
if gbos_gpu_has_hdr_display; then
  GPU_HDR=true
  [ "${HDR_DISPLAY:-auto}" = dynamic ] && GPU_HDR_DYNAMIC=1
  command -v log >/dev/null 2>&1 && log "hook: HDR display detected on xe (mode=$HDR_DISPLAY, enabling WCG + HDR + COLOR_PIPELINE properties)"
  gbos_hdr_displayconfig "${NEWROOT:-/new}" || true
  gbos_hdr_apply_gamut || true
fi
GPU_XE_NO_HDR=0
if [ "${HDR_DISPLAY:-0}" != 0 ] && [ "${GPU_SW:-0}" != 1 ] && [ "$GPU_HDR" != true ] && gbos_gpu_cards 2>/dev/null | awk '$2 == "xe" { found=1 } END { exit !found }'; then
  GPU_XE_NO_HDR=1
fi
[ "$GPU_HDR" = true ] || [ "$GPU_XE_NO_HDR" = 1 ] && DROP="$DROP|^vendor.hwc.drm.enable_color_pipeline="
[ "$GPU_HDR_DYNAMIC" = 1 ] && DROP="$DROP|^vendor.hwc.drm.persistent_hdr=|^vendor.hwc.drm.force_color_mode="
[ "$GPU_SW" = 1 ] && DROP="$DROP|^ro.surface_flinger.supports_background_blur=|^persist.sys.sf.disable_blurs=|^ro.launcher.blur.appLaunch=|^ro.vendor.hwc.use_overlay_planes=|^vendor.hwc.drm.use_overlay_planes=|^vendor.hwc.drm.scale_with_gpu=|^vendor.hwc.drm.enable_color_pipeline=|^ro.hwui.use_vulkan=|^ro.surface_flinger.default_composition_pixel_format=|^debug.renderengine.backend=|^debug.renderengine.graphite=|^debug.renderengine.graphite_desktop_optin=|^debug.renderengine.vulkan=|^ro.hwui.render_ahead=|^ro.surface_flinger.max_frame_buffer_acquired_buffers=|^debug.sf.enable_gl_backpressure="   # blur on the CPU is far too slow
# drm_hwcomposer logs at VERBOSE on every frame on i915 ("Missing optional LOG_GAMMA_LUT property, falling back to
# GAMMA_LUT": 5,745 lines in two minutes on the Latitude 7320, the largest logcat source). WARN keeps its real warnings,
# which is what debugging the colour pipeline needs; DRMHWC_VERBOSE=1 in gbos.cfg keeps the vendor level.
[ "${DRMHWC_VERBOSE:-0}" != 1 ] && DROP="$DROP|^log.tag.drmhwc=|^persist.log.tag.drmhwc="
[ -n "$DENSITY" ] && DROP="$DROP|^ro.sf.lcd_density="
[ -n "$DEVICE_MODEL" ] && DROP="$DROP|^ro.product.model=|^ro.product.vendor.model=|^ro.product.marketname=|^ro.product.vendor.marketname="
[ -n "$DEVICE_SERIAL" ] && DROP="$DROP|^ro.serialno=|^ro.boot.serialno="
# Monitors (issue 105, a desktop with 2x DP + HDMI and no eDP): Google's drm_hwcomposer reads
# vendor.hwc.drm.internal_display_names (connectors it treats as the built-in, primary screen) and
# vendor.hwc.drm.enable_external_displays; the vendor build.prop sets neither. DISPLAY_PRIMARY=DP-1 (DRM connector names,
# comma-separated, as in hwdetect.txt without "card1-") and DISPLAY_EXTERNAL=1|0 pass them on. Unset: Google's defaults.
HWC_PRIMARY=; HWC_EXTERNAL=
case "${DISPLAY_PRIMARY:-}" in
  '') ;;
  *[!A-Za-z0-9,_-]*) log "hook: DISPLAY_PRIMARY='$DISPLAY_PRIMARY' ignored (connector names such as DP-1 or HDMI-A-1, comma-separated)" ;;
  *) HWC_PRIMARY=$DISPLAY_PRIMARY; DROP="$DROP|^vendor.hwc.drm.internal_display_names="
     log "hook: vendor.hwc.drm.internal_display_names=$HWC_PRIMARY (DISPLAY_PRIMARY)" ;;
esac
case "${DISPLAY_EXTERNAL:-}" in
  '') ;;
  1) HWC_EXTERNAL=true; DROP="$DROP|^vendor.hwc.drm.enable_external_displays=" ;;
  0) HWC_EXTERNAL=false; DROP="$DROP|^vendor.hwc.drm.enable_external_displays=" ;;
  *) log "hook: DISPLAY_EXTERNAL='$DISPLAY_EXTERNAL' ignored (1 or 0)" ;;
esac
[ -n "$HWC_EXTERNAL" ] && log "hook: vendor.hwc.drm.enable_external_displays=$HWC_EXTERNAL (DISPLAY_EXTERNAL)"
# PANEL_ROTATION=90|180|270: a built-in panel mounted sideways or upside down (Chuwi MiniBook X, 1200x1920 DSI, issue 220).
PANEL_ORIENT=
case "${PANEL_ROTATION:-}" in
  ''|0) ;;
  90|180|270) PANEL_ORIENT=ORIENTATION_$PANEL_ROTATION
    DROP="$DROP|^ro.surface_flinger.primary_display_orientation=|^debug.sf.ignore_hwc_physical_display_orientation="
    log "hook: panel rotated $PANEL_ROTATION degrees (PANEL_ROTATION)" ;;
  *) log "hook: PANEL_ROTATION='$PANEL_ROTATION' ignored (90, 180 or 270)" ;;
esac
{ grep -v -E "$DROP" /new/vendor/build.prop
  [ -n "$HWC_PRIMARY" ] && echo "vendor.hwc.drm.internal_display_names=$HWC_PRIMARY"
  [ -n "$HWC_EXTERNAL" ] && echo "vendor.hwc.drm.enable_external_displays=$HWC_EXTERNAL"
  [ -n "$PANEL_ORIENT" ] && echo "ro.surface_flinger.primary_display_orientation=$PANEL_ORIENT"
  [ -n "$PANEL_ORIENT" ] && echo "debug.sf.ignore_hwc_physical_display_orientation=true"
  echo "ro.surface_flinger.has_wide_color_display=${GPU_HDR:-false}"
  echo "ro.surface_flinger.has_HDR_display=${GPU_HDR:-false}"
  if [ "${GPU_SW:-0}" != 1 ]; then
    [ "$GPU_HDR" = true ] && echo "vendor.hwc.drm.enable_color_pipeline=true"
    [ "$GPU_HDR_DYNAMIC" = 1 ] && echo "vendor.hwc.drm.persistent_hdr=false"
    [ "$GPU_XE_NO_HDR" = 1 ] && echo "vendor.hwc.drm.enable_color_pipeline=false"
  fi
  if [ "${DRMHWC_VERBOSE:-0}" != 1 ]; then
    echo "log.tag.drmhwc=WARN"
    echo "persist.log.tag.drmhwc=WARN"
  fi
  # touchpad-inhibitor polls once a second for the detachable keyboard's touchpad and logs 3 lines each time it is absent
  # (2,142 of boot-5's logcat lines, 2026-11-22, pushing real logs out of the rotated files). It must keep running: it is what
  # inhibits the touchpad when the keyboard is attached and folded. ERROR keeps its real failures.
  echo "log.tag.touchpad-inhibitor=ERROR"
  # Read by optimize.sh (gbos_cpu_power): keep the CPU at "performance" after boot.
  if [ "${CPUPERF:-0}" = 1 ]; then echo "ro.gbos.cpu_performance=1"; fi
  # Read by optimize.sh (gbos_power_save): POWER_SAVE=1 enables PCIe ASPM powersupersave + PCI/USB runtime PM.
  [ "${POWER_SAVE:-0}" = 1 ] && echo "ro.gbos.power_save=1"
  # Read by optimize.sh (gbos_touchpad_defaults): TOUCHPAD_DEFAULTS=0 keeps Google's touchpad defaults.
  [ "${TOUCHPAD_DEFAULTS:-1}" = 0 ] && echo "ro.gbos.touchpad_defaults=0"
  if [ "$GPU_SW" = 1 ]; then
    echo "ro.surface_flinger.supports_background_blur=0"
    # Read by optimize.sh: animations and window blur are only switched off while the CPU composites (hardware GPUs keep Google's defaults).
    # Not with RADV: GPU_SW=1 also covers amdgpu with a hardware Vulkan driver (gralloc, HWC props), and setting this there zeroed the
    # animation scales on every boot (issue 53, Ryzen AI 7 350 / Radeon 860M).
    case "$GPU_VK" in radv|hasvk) ;; *) echo "ro.gbos.software_rendering=1";; esac
    echo "persist.sys.sf.disable_blurs=1"
    echo "ro.launcher.blur.appLaunch=0"
    # Hardware cursor & overlay planes:
    # Intel KMS (i915/xe) has a dedicated hardware cursor plane (plane[44], format AR24).
    # DO NOT disable overlay/cursor planes on Intel: disabling them forces drm_hwcomposer to
    # composite the cursor in software via SwiftShader on CPU, pinning all cores at 100% and
    # causing 3-4s mouse lag and ANRs. Non-Intel software rendering (e.g. AMD without overlay caps)
    # stays on the primary plane.
    is_intel_drm=0
    if gbos_gpu_cards 2>/dev/null | grep -qE " (i915|xe)$"; then
      is_intel_drm=1
    fi
    if [ "$is_intel_drm" = 1 ]; then
      echo "ro.vendor.hwc.use_overlay_planes=true"
      echo "vendor.hwc.drm.use_overlay_planes=0"
    else
      echo "ro.vendor.hwc.use_overlay_planes=false"
      echo "vendor.hwc.drm.use_overlay_planes=0"
      echo "vendor.hwc.drm.scale_with_gpu=1"
    fi
    # Google's vendor build.prop has vendor.hwc.drm.enable_color_pipeline=true: drm_hwcomposer then sets the DRM COLOR_PIPELINE client
    # cap and rejects every plane without a COLOR_PIPELINE property ("Plane[N] does not support COLOR_PIPELINE. Rejecting", then
    # "Primary plane for CRTC not found", "No pipelines available. Creating null-display for headless mode": SurfaceFlinger draws into
    # nothing, black screen). amdgpu's planes (kernel 6.18) have none. Seen on a Ryzen 3 3350U, logcat boot-6.
    echo "vendor.hwc.drm.enable_color_pipeline=false"
    # Apps (HWUI) otherwise draw with Vulkan directly and abort at start-up on a driver with one queue per family:
    # "Assertion failed: queueProps[i].queueFamilyProperties.queueCount < kRequestedQueueCount" (SIGABRT in RenderThread of setupwizard,
    # systemui, launcher, 300+ times; SwiftShader reports queueCount=1, RADV too). OpenGL ES through ANGLE (-> the same Vulkan driver) is
    # what SurfaceFlinger already uses successfully here. Seen on the Ryzen 3 3350U, second logs.
    echo "ro.hwui.use_vulkan=false"
    # Default composition pixel format: PixelFormat::RGBX_8888 (2). Intel Gen <= 8 (Broadwell, Haswell, Ivybridge)
    # primary display planes do NOT support DRM_FORMAT_ABGR8888 (AB24 / HAL_PIXEL_FORMAT_RGBA_8888), which causes
    # drmModeAddFB2 to fail with -EINVAL (-22), producing "drmhwc: could not create drm fb -22" and "SurfaceFlinger:
    # present failed for display: BAD_DISPLAY (2)" on every frame. RGBX_8888 maps to DRM_FORMAT_XBGR8888 (XB24),
    # which is natively supported on all Intel display generations, AMD, and CPU rendering.
    echo "ro.surface_flinger.default_composition_pixel_format=2"
    # RenderEngine Skia backend:
    # Google defaults to Graphite over Vulkan on desktop (debug.renderengine.graphite_desktop_optin=true).
    # Graphite compiles Vulkan pipelines asynchronously at runtime, which saturates SwiftShader on CPU.
    # Fall back to Ganesh (SkiaGL) via ANGLE: much lighter and 3-5x faster on 2-core / 4-thread CPUs.
    echo "debug.renderengine.backend=skiaglthreaded"
    echo "debug.renderengine.graphite=false"
    echo "debug.renderengine.graphite_desktop_optin=false"
    echo "debug.renderengine.vulkan=false"
    # Reduce frame queue latency: render immediately without 2-frame buffering
    echo "ro.hwui.render_ahead=0"
    echo "ro.surface_flinger.max_frame_buffer_acquired_buffers=2"
    echo "debug.sf.enable_gl_backpressure=0"
    echo "debug.sf.rounded_corner_opaque_optimization=true"
  fi
  if [ -n "$DENSITY" ]; then echo "ro.sf.lcd_density=$DENSITY"; fi
  if [ -n "$DEVICE_MODEL" ]; then
    echo "ro.product.model=$DEVICE_MODEL"
    echo "ro.product.vendor.model=$DEVICE_MODEL"
    echo "ro.product.marketname=$DEVICE_MODEL"
    echo "ro.product.vendor.marketname=$DEVICE_MODEL"
  fi
  if [ -n "$DEVICE_SERIAL" ]; then
    echo "ro.serialno=$DEVICE_SERIAL"
    echo "ro.boot.serialno=$DEVICE_SERIAL"
  fi
  case "${WIFI_COUNTRY:-}" in
    [A-Z][A-Z]) echo "ro.boot.wificountrycode=$WIFI_COUNTRY" ;;
  esac
} > /tmp/vendor.build.prop && mount --bind /tmp/vendor.build.prop /new/vendor/build.prop \
  && log "hook: vendor build.prop: protected_vm.supported hidden, hdr=${GPU_HDR:-false}, lcd_density=${DENSITY:-stock}, software GPU props=${GPU_SW:-0}"
# Keyboard backlight (tested by tools/test_kbd_backlight.sh): Google's IDC for the built-in keyboard points Android's keyboard
# backlight at the Chromebook EC's LED (/sys/devices/platform/GOOG0002:00/leds/chromeos::kbd_backlight). Elsewhere that path does
# not exist, so Android could never set the backlight and logged "EventHub: Can not write to file" on every key press (Latitude
# 7320, NVMe boot 14: 650 times in two minutes). gbos_kbd_backlight_idc writes a copy that points at this laptop's own
# *::kbd_backlight LED (dell::kbd_backlight here), with brightness steps that land on each of its levels: Android's levels are
# 0-255 and EventHub scales them by the LED's max_brightness (Dell: 2 levels), so Google's 0..54 would all round to off.
# Only used when Android should drive the LED (gbos_kbd_backlight_mode below).
gbos_kbd_backlight_idc() { # SRC_IDC OUT_IDC [SYSFS_ROOT]: prints "LED_DIR MAX" when it wrote OUT_IDC
  _ks=${3:-}
  _kn=$(sed -n 's/^device\.additionalSysfsLedsNode *= *//p' "$1" 2>/dev/null | head -n 1)
  [ -n "$_kn" ] || return 1
  [ -d "$_ks$_kn" ] && return 1                       # Google's LED exists (a real Googlebook): keep its file
  for _kl in "$_ks"/sys/class/leds/*::kbd_backlight; do
    [ -e "$_kl" ] || continue
    _kd=$(readlink -f "$_kl") || continue
    _kd=${_kd#"$_ks"}
    _km=$(cat "$_kl/max_brightness" 2>/dev/null)
    case $_km in ''|*[!0-9]*|0) continue;; esac
    _kv=0; _ki=1
    while [ "$_ki" -le "$_km" ] && [ "$_ki" -le 20 ]; do
      _kv="$_kv,$(( (255 * _ki + _km - 1) / _km ))"; _ki=$((_ki + 1))
    done
    sed -e "s#^device\.additionalSysfsLedsNode *=.*#device.additionalSysfsLedsNode = $_kd#" \
        -e "s#^keyboard\.backlight\.brightnessLevels *=.*#keyboard.backlight.brightnessLevels = $_kv#" "$1" > "$2" || return 1
    echo "$_kd $_km"
    return 0
  done
  return 1
}
# The LED's brightness file is root 0644, but EventHub writes it from system_server (uid system): every write failed with
# "EventHub: Can not write to file, error: Permission denied" (7320, NVMe boot 16: 305 times; SELinux was permissive, so it is
# the file mode). Hand it to system:system 0664, as Google's init does for the Chromebook EC's LED. sysfs keeps the owner
# across switch_root, and ueventd has no rule for this LED that would reset it.
gbos_kbd_backlight_owner() { # LED_DIR [SYSFS_ROOT]
  _kf=${2:-}$1/brightness
  [ -f "$_kf" ] || return 1
  chown 1000:1000 "$_kf" && chmod 0664 "$_kf"
}
# Who drives the LED (issues 152, 156, 166: the backlight went off on the next key press or touchpad move). Android's
# KeyboardBacklightController writes the LED on every user activity, and until someone presses Android's own backlight
# up/down keys (which these laptops don't have) it writes the ambient light value, which stays 0 without a light sensor.
# A change made by the laptop's Fn key happens in the firmware and Android never reads it back, so the next key press turns
# the light off again. So Android only gets the LED when it has a light sensor (the Latitude 7320's sensor HAL, selected
# above); otherwise the IDC loses its LED line, the firmware and its Fn keys keep the backlight, and EventHub stops
# writing to the missing Chromebook LED. gbos.cfg KBD_BACKLIGHT=auto (default) | android | firmware.
gbos_kbd_backlight_mode() { # [SYSFS_ROOT]: sets _kbm (android|firmware) and _kbw (why)
  _kms=${1:-}
  case "${KBD_BACKLIGHT:-auto}" in
    android|firmware) _kbm=$KBD_BACKLIGHT; _kbw="KBD_BACKLIGHT=$KBD_BACKLIGHT" ;;
    *)
      [ "${KBD_BACKLIGHT:-auto}" = auto ] || log "hook: KBD_BACKLIGHT=$KBD_BACKLIGHT unknown, using auto"
      if [ "${GBOS_SENSOR_HAL_SELECTED:-0}" = 1 ]; then
        _kbm=android; _kbw="auto: Android has a light sensor"
      elif [ -e "${_kms}/sys/class/leds/chromeos::kbd_backlight" ]; then
        _kbm=android; _kbw="auto: ChromeOS EC backlight (no firmware Fn-key control)"
      else
        _kbm=firmware; _kbw="auto: no light sensor, Android would turn it off on every key press"
      fi ;;
  esac
}
gbos_kbd_backlight_noled() { # SRC_IDC OUT_IDC: copy without Android's keyboard backlight LED
  sed -e '/^device\.additionalSysfsLedsNode *=/d' "$1" > "$2"
}
_kbi=/new/vendor/usr/idc/AT_Translated_Set_2_keyboard.idc
_kbo=/tmp/AT_Translated_Set_2_keyboard.idc
if [ -f "$_kbi" ]; then
  gbos_kbd_backlight_mode
  _kbn=$(sed -n 's/^device\.additionalSysfsLedsNode *= *//p' "$_kbi" 2>/dev/null | head -n 1)
  _kbl=
  if [ -z "$_kbn" ] || [ -d "$_kbn" ]; then
    _kbg=/sys/devices/platform/GOOG0002:00/leds/chromeos::kbd_backlight
    if [ -d "$_kbg" ]; then
      gbos_kbd_backlight_owner "$_kbg" \
        && log "hook: keyboard backlight: Google's IDC kept; GOOG0002:00/leds/chromeos::kbd_backlight/brightness is now system:system 0664" \
        || log "hook: keyboard backlight: Google's IDC kept (could not chown GOOG0002:00 brightness)"
    else
      log "hook: keyboard backlight: Google's IDC kept (no LED line, or its LED exists)"
    fi
  elif [ "$_kbm" = android ] && _kbl=$(gbos_kbd_backlight_idc "$_kbi" "$_kbo"); then
    mount --bind "$_kbo" "$_kbi" \
      && log "hook: keyboard backlight: Android now drives ${_kbl% *} (max_brightness ${_kbl##* }) instead of the Chromebook EC's LED ($_kbw)" \
      || log "hook: keyboard backlight: bind of the keyboard IDC FAILED"
    gbos_kbd_backlight_owner "${_kbl% *}" \
      && log "hook: keyboard backlight: ${_kbl% *}/brightness is now system:system 0664" \
      || log "hook: keyboard backlight: could not hand ${_kbl% *}/brightness to system (Android cannot set it)"
  else
    [ "$_kbm" = android ] && _kbw="$_kbw, but no usable *::kbd_backlight LED"
    gbos_kbd_backlight_noled "$_kbi" "$_kbo" && mount --bind "$_kbo" "$_kbi" \
      && log "hook: keyboard backlight: left to the firmware and its Fn keys, Android does not drive it ($_kbw; LEDs: $(ls /sys/class/leds 2>/dev/null | grep kbd_backlight | tr '\n' ' '))" \
      || log "hook: keyboard backlight: bind of the keyboard IDC without the LED FAILED"
  fi
fi
# --- native bridge (ARM apps) ---
# Google's image runs ARM-only apps through a native bridge and has two: Intel's Houdini (libhoudini.so, the image's
# default) and Google's Berberis (libndk_translation.so, activated by berberis_arm_or_arm64.rc). On AMD CPUs Houdini fails
# to initialize (0x00010002), breaking every arm64-only app such as SettingsIntelligence (Settings search), so auto picks
# Berberis there. NATIVE_BRIDGE in gbos.cfg: auto (default), houdini, ndk (try the other one when an ARM app fails).
gbos_native_bridge_pick() {
  case "${NATIVE_BRIDGE:-auto}" in
    houdini|libhoudini.so) echo houdini;;
    ndk|berberis|libndk_translation.so) echo ndk;;   # berberis / the library names: main's earlier spelling (XPS 13 9310, bb0ad6c)
    *) if grep -q 'AuthenticAMD' "${CPUINFO:-/proc/cpuinfo}" 2>/dev/null; then echo ndk; else echo houdini; fi;;
  esac
}
# Generate ARM64 cpuinfo matching all present host CPUs from a 2-CPU template.
gbos_berberis17_cpuinfo() {
  _ci_tpl=$1; _ci_present=$2; _ci_out=$3
  [ -f "$_ci_tpl" ] || return 1
  _ci_body=$(awk '/^processor[ \t]*:/ { if (_s) exit; _s=1; next } _s && /^[ \t]*$/ { exit } _s { print }' "$_ci_tpl")
  [ -n "$_ci_body" ] || return 1
  _ci_list=""
  [ -f "$_ci_present" ] && IFS= read -r _ci_list < "$_ci_present" 2>/dev/null
  [ -n "$_ci_list" ] || _ci_list="0-1"
  _ci_old_ifs=$IFS
  IFS=,
  : > "$_ci_out" || { IFS=$_ci_old_ifs; return 1; }
  _ci_first=1
  for _ci_rng in $_ci_list; do
    case "$_ci_rng" in
      *-*)
        _ci_a=${_ci_rng%-*}
        _ci_b=${_ci_rng#*-}
        case "$_ci_a$_ci_b" in ''|*[!0-9]*) continue ;; esac
        _ci_i=$_ci_a
        while [ "$_ci_i" -le "$_ci_b" ]; do
          [ "$_ci_first" = 1 ] && _ci_first=0 || printf '\n' >> "$_ci_out"
          printf 'processor\t: %s\n%s\n' "$_ci_i" "$_ci_body" >> "$_ci_out"
          _ci_i=$((_ci_i + 1))
        done
        ;;
      *)
        case "$_ci_rng" in ''|*[!0-9]*) continue ;; esac
        [ "$_ci_first" = 1 ] && _ci_first=0 || printf '\n' >> "$_ci_out"
        printf 'processor\t: %s\n%s\n' "$_ci_rng" "$_ci_body" >> "$_ci_out"
        ;;
    esac
  done
  IFS=$_ci_old_ifs
  [ "$_ci_first" = 0 ]
}
# $1 = root of the mounted Android partitions (/new). Rewrites ro.dalvik.vm.native.bridge in the prop files that name the
# other bridge (bind-mounted copies; the erofs images are untouched) and, when ndk is active with gbos/berberis17.tar.gz,
# overlays the matching Android 17 emulator Berberis stack onto /new/system.
gbos_native_bridge_apply() {
  _nb_want=$(gbos_native_bridge_pick)
  case "$_nb_want" in ndk) _nb_lib=libndk_translation.so; _nb_old=libhoudini.so;; *) _nb_lib=libhoudini.so; _nb_old=libndk_translation.so;; esac
  _nb_b17=0
  _nb_bdir="${TMPDIR:-/tmp}/berberis17"
  if [ "$_nb_want" = ndk ] && [ -n "${G:-}" ] && [ -f "$G/berberis17.tar.gz" ]; then
    if mkdir -p "$_nb_bdir" && mount -t tmpfs -o mode=0755 tmpfs "$_nb_bdir"; then
      if [ -x /gbos/busybox ]; then _nb_tar="/gbos/busybox tar"; else _nb_tar="tar"; fi
      if $_nb_tar -xzf "$G/berberis17.tar.gz" -C "$_nb_bdir"; then
        _nb_b17=1
        log "hook: native bridge: staged berberis17.tar.gz into $_nb_bdir"
      else
        log "hook: native bridge: failed to extract $G/berberis17.tar.gz, using image Berberis"
      fi
    else
      log "hook: native bridge: failed to mount tmpfs at $_nb_bdir, using image Berberis"
    fi
  fi
  if [ "$_nb_b17" != 1 ] && [ ! -f "$1/system/lib64/$_nb_lib" ] && [ ! -f "$1/vendor/lib64/$_nb_lib" ]; then
    log "hook: native bridge: $_nb_lib not in this image, left as it is (NATIVE_BRIDGE=${NATIVE_BRIDGE:-auto})"
    return 1
  fi
  _nb_i=0
  for _nb_f in "$1/system/build.prop" "$1/system/etc/prop.default" "$1/system_ext/etc/build.prop" "$1/product/etc/build.prop" "$1/vendor/default.prop" "$1/vendor/build.prop" "$1/odm/etc/build.prop"; do
    [ -f "$_nb_f" ] && grep -q "^ro\.dalvik\.vm\.native\.bridge=$_nb_old\$" "$_nb_f" 2>/dev/null || continue
    _nb_i=$((_nb_i + 1))
    _nb_pf="${TMPDIR:-/tmp}/nb_prop_${_nb_i}.prop"
    if [ "$_nb_b17" = 1 ] && [ "$_nb_f" = "$1/system/build.prop" ]; then
      sed -e "s/^ro\.dalvik\.vm\.native\.bridge=$_nb_old\$/ro.dalvik.vm.native.bridge=$_nb_lib/" \
          -e "s/^ro\.berberis\.version=.*/ro.berberis.version=16.0.0/" \
          -e "s/^ro\.ndk_translation\.version=.*/ro.ndk_translation.version=16.0.0/" \
          "$_nb_f" > "$_nb_pf" \
        && { grep -q '^ro\.berberis\.flags=' "$_nb_pf" 2>/dev/null || printf '\nro.berberis.flags=accurate-sigsegv\n' >> "$_nb_pf"; } \
        && chmod 0644 "$_nb_pf" \
        && mount --bind "$_nb_pf" "$_nb_f" \
        && log "hook: native bridge: switched to $_nb_lib in ${_nb_f#$1} (berberis17 props, NATIVE_BRIDGE=${NATIVE_BRIDGE:-auto})"
    else
      sed "s/^ro\.dalvik\.vm\.native\.bridge=$_nb_old\$/ro.dalvik.vm.native.bridge=$_nb_lib/" "$_nb_f" > "$_nb_pf" \
        && chmod 0644 "$_nb_pf" \
        && mount --bind "$_nb_pf" "$_nb_f" \
        && log "hook: native bridge: switched to $_nb_lib in ${_nb_f#$1} (NATIVE_BRIDGE=${NATIVE_BRIDGE:-auto})"
    fi
  done
  [ "$_nb_i" = 0 ] && log "hook: native bridge: $_nb_lib (no prop file named $_nb_old; NATIVE_BRIDGE=${NATIVE_BRIDGE:-auto})"
  if [ "$_nb_b17" = 1 ]; then
    for _nb_hl in libndk_translation.so libberberis_exec_region.so; do
      if [ -f "$_nb_bdir/lib64/$_nb_hl" ] && [ -f "$1/system/lib64/$_nb_hl" ]; then
        chmod 0644 "$_nb_bdir/lib64/$_nb_hl" \
          && mount --bind "$_nb_bdir/lib64/$_nb_hl" "$1/system/lib64/$_nb_hl" \
          && log "hook: native bridge: berberis17 bound /system/lib64/$_nb_hl" \
          || log "hook: native bridge: berberis17 FAILED binding /system/lib64/$_nb_hl"
      fi
    done
    if [ -d "$_nb_bdir/lib64_arm64" ] && [ -d "$1/system/lib64/berberis/arm64" ]; then
      if mount -t tmpfs -o mode=0755 tmpfs "$1/system/lib64/berberis/arm64" \
         && cp -a "$_nb_bdir/lib64_arm64/." "$1/system/lib64/berberis/arm64/" \
         && chmod 0644 "$1/system/lib64/berberis/arm64/"*.so; then
        _nb_so_cnt=$(ls -1 "$1/system/lib64/berberis/arm64/"*.so 2>/dev/null | wc -l)
        log "hook: native bridge: berberis17 populated /system/lib64/berberis/arm64 ($_nb_so_cnt .so files)"
      else
        log "hook: native bridge: berberis17 FAILED populating /system/lib64/berberis/arm64"
      fi
    fi
    if [ -d "$1/system/bin" ] && [ -d "$_nb_bdir/bin_arm64" ] && [ -f "$_nb_bdir/bin/ndk_translation_program_runner_binfmt_misc_arm64" ]; then
      mkdir -p "$_nb_bdir/bin_up/arm64" "$_nb_bdir/bin_up/berberis/arm64" "$_nb_bdir/bin_wk" \
        && cp -a "$_nb_bdir/bin_arm64/." "$_nb_bdir/bin_up/arm64/" \
        && cp -a "$_nb_bdir/bin_arm64/." "$_nb_bdir/bin_up/berberis/arm64/" \
        && cp -f "$_nb_bdir/bin/ndk_translation_program_runner_binfmt_misc_arm64" "$_nb_bdir/bin_up/ndk_translation_program_runner_binfmt_misc_arm64" \
        && chmod 0755 "$_nb_bdir/bin_up" "$_nb_bdir/bin_up/arm64" "$_nb_bdir/bin_up/berberis" "$_nb_bdir/bin_up/berberis/arm64" \
           "$_nb_bdir/bin_up/arm64/app_process64" "$_nb_bdir/bin_up/arm64/linker64" \
           "$_nb_bdir/bin_up/berberis/arm64/app_process64" "$_nb_bdir/bin_up/berberis/arm64/linker64" \
           "$_nb_bdir/bin_up/ndk_translation_program_runner_binfmt_misc_arm64" \
        && mount -t overlay overlay -o "lowerdir=$1/system/bin,upperdir=$_nb_bdir/bin_up,workdir=$_nb_bdir/bin_wk" "$1/system/bin" \
        && log "hook: native bridge: berberis17 mounted /system/bin overlay (arm64 + berberis/arm64 + binfmt runner)" \
        || {
          log "hook: native bridge: berberis17 /system/bin overlay failed, falling back to bind mounts"
          if [ -f "$1/system/bin/ndk_translation_program_runner_binfmt_misc_arm64" ]; then
            chmod 0755 "$_nb_bdir/bin/ndk_translation_program_runner_binfmt_misc_arm64" \
              && mount --bind "$_nb_bdir/bin/ndk_translation_program_runner_binfmt_misc_arm64" "$1/system/bin/ndk_translation_program_runner_binfmt_misc_arm64" \
              && log "hook: native bridge: berberis17 bound binfmt runner (fallback)"
          fi
          if [ -d "$1/system/bin/berberis/arm64" ]; then
            mount -t tmpfs -o mode=0755 tmpfs "$1/system/bin/berberis/arm64" \
              && cp -a "$_nb_bdir/bin_arm64/." "$1/system/bin/berberis/arm64/" \
              && chmod 0755 "$1/system/bin/berberis/arm64/app_process64" "$1/system/bin/berberis/arm64/linker64" \
              && log "hook: native bridge: berberis17 populated /system/bin/berberis/arm64 (fallback)"
          fi
        }
    fi
    if [ -f "$_nb_bdir/etc/cpuinfo.arm64.txt" ] && [ -f "$1/system/etc/berberis/cpuinfo.arm64.txt" ]; then
      if gbos_berberis17_cpuinfo "$_nb_bdir/etc/cpuinfo.arm64.txt" "${CPU_PRESENT:-/sys/devices/system/cpu/present}" "$_nb_bdir/cpuinfo.arm64.txt" \
         && chmod 0644 "$_nb_bdir/cpuinfo.arm64.txt" \
         && mount --bind "$_nb_bdir/cpuinfo.arm64.txt" "$1/system/etc/berberis/cpuinfo.arm64.txt"; then
        _nb_cpus=$(grep -c '^processor' "$_nb_bdir/cpuinfo.arm64.txt" 2>/dev/null)
        log "hook: native bridge: berberis17 bound /system/etc/berberis/cpuinfo.arm64.txt (${_nb_cpus:-?} CPUs)"
      else
        log "hook: native bridge: berberis17 FAILED generating/binding cpuinfo.arm64.txt"
      fi
    fi
  fi
  return 0
}
# --- end native bridge ---
gbos_native_bridge_apply /new
# --- grow data (tested by tools/test_grow_data.sh) ---
# A persistent (looper) stick written with Rufus/Etcher/dd keeps the image's GBOS_DATA size, so most of a bigger stick is unused.
# Before stage0 mounts /data (hook.sh runs first), grow GBOS_DATA to the end of the disk and resize its ext4 (offline).
# Only on a USB disk (never the internal NVMe/eMMC/SATA), only when GBOS_DATA is the last partition and at least 1 GiB is free
# after it. /data here is plain ext4 (stage0 mounts it, no metadata encryption), so this also works after the first start.
# Idea from Project Churro (tools/grow-data.sh, run by hand there); our own code. DATA_GROW=0 in gbos.cfg turns it off.
# Tools: sfdisk, partx, e2fsck, resize2fs from gbos/installer (tools/fetch_installer_tools.sh). GBOS_SYSFS_ROOT=, X= are for tests.
gbos_grow_data() {
  [ "${DATA_GROW:-auto}" = 0 ] && return 0
  _gs=${GBOS_SYSFS_ROOT:-/sys}
  _gx=${X:-$G/installer/lib/ld-musl-x86_64.so.1 --library-path $G/installer/lib $G/installer/bin}
  _gd=$(basename "$(readlink -f "$_gs/class/block/$(basename "$DEV")/.." 2>/dev/null)" 2>/dev/null)
  [ -n "$_gd" ] && [ -e "$_gs/class/block/$_gd/size" ] || return 0
  case "$(readlink -f "$_gs/class/block/$_gd" 2>/dev/null)" in */usb*) ;; *) return 0;; esac
  _gp=; _gend=0
  for _q in "$_gs"/class/block/"$_gd"/*/partition; do
    [ -e "$_q" ] || continue; _q=${_q%/partition}
    _e=$(( $(cat "$_q/start") + $(cat "$_q/size") ))
    [ "$_e" -gt "$_gend" ] && _gend=$_e
    grep -qx "PARTNAME=GBOS_DATA" "$_q/uevent" 2>/dev/null && { _gp=${_q##*/}; _gpe=$_e; _gn=$(cat "$_q/partition"); }
  done
  [ -n "$_gp" ] || return 0
  [ "$_gpe" = "$_gend" ] || { log "grow data: GBOS_DATA ($_gp) is not the last partition on $_gd, left as it is"; return 0; }
  # free 512-byte sectors after it, less the 33 of the backup GPT
  _gfree=$(( $(cat "$_gs/class/block/$_gd/size") - _gend - 33 ))
  [ "$_gfree" -ge 2097152 ] || return 0
  for _t in sfdisk partx e2fsck resize2fs; do
    [ -n "${X:-}" ] || [ -x "$G/installer/bin/$_t" ] || { log "grow data: $_gd has $((_gfree / 2048)) MiB free after GBOS_DATA but gbos/installer/bin/$_t is missing"; return 1; }
  done
  log "grow data: $_gp on USB disk $_gd: $((_gfree / 2048)) MiB free after it, growing"
  # the image's backup GPT sits where the image ended: move it to the disk's end first, then grow partition N to the end
  $_gx/sfdisk --relocate gpt-bak-std "/dev/$_gd" >> $L/grow-data.txt 2>&1
  echo ", +" | $_gx/sfdisk --no-reread --no-tell-kernel -N "$_gn" "/dev/$_gd" >> $L/grow-data.txt 2>&1 \
    || { log "grow data: sfdisk FAILED (grow-data.txt), $_gp left as it was"; return 1; }
  $_gx/partx -u -n "$_gn" "/dev/$_gd" >> $L/grow-data.txt 2>&1 || log "grow data: partx -u FAILED (the kernel sees the old size until a restart)"
  $_gx/e2fsck -f -p "/dev/$_gp" >> $L/grow-data.txt 2>&1
  _grc=$?
  [ "$_grc" -le 1 ] || { log "grow data: e2fsck rc=$_grc, ext4 not resized (grow-data.txt)"; return 1; }
  if $_gx/resize2fs "/dev/$_gp" >> $L/grow-data.txt 2>&1; then
    log "grow data: $_gp now $(( $(cat "$_gs/class/block/$_gp/size" 2>/dev/null || echo 0) / 2048 )) MiB, ext4 resized"
  else
    log "grow data: resize2fs FAILED (grow-data.txt): the partition is bigger, the ext4 is not; the next start tries again"
    return 1
  fi
}
# --- end grow data ---
[ "${FROM:-}" = nvme ] && gbos_grow_data
# On non-Intel GPUs (GPU_SW=1, e.g. amdgpu), Intel VA-API (iHD_drv_video.so) cannot open the
# DRM render node and libdesktop_camera_common panics with Option::unwrap() on None in
# HardwareJpegDecoderVaapi. Disable hardware JPEG decoding so the USB camera HAL falls back
# to software MJPEG decoding (mjpg_to_nv12).
if [ "$GPU_SW" = 1 ] && [ -f /new/vendor/etc/camera/internal_usb_camera_info.txtpb ]; then
  sed 's/^use_hardware_jpeg_decoder: true$/use_hardware_jpeg_decoder: false/' /new/vendor/etc/camera/internal_usb_camera_info.txtpb > /tmp/internal_usb_camera_info.txtpb \
    && mount --bind /tmp/internal_usb_camera_info.txtpb /new/vendor/etc/camera/internal_usb_camera_info.txtpb \
    && log "hook: USB camera: disabled VA-API hardware JPEG decoder (non-Intel GPU)"
fi
# Vulkan stream manipulators (VcEffects, StreamAdapter, CropRotate) fail on non-Intel Vulkan
# (RADV/SwiftShader reporting Vulkan 1.1) because vulkano requires Vulkan 1.2 or
# khr_image_format_list for ext_image_drm_format_modifier, aborting camera open (-38).
# Disable stream_manipulators when GPU_SW=1 for direct USB camera passthrough.
if [ "$GPU_SW" = 1 ] && [ -f /new/vendor/etc/camera/effect_config_usb.json ]; then
  cat > /tmp/effect_config_usb.json << 'EOF'
{
    "stream_manipulators": []
}
EOF
  mount --bind /tmp/effect_config_usb.json /new/vendor/etc/camera/effect_config_usb.json \
    && log "hook: USB camera: disabled Vulkan stream_manipulators in effect_config_usb.json (non-Intel GPU)"
fi
# --- camera effects accelerator (tested by tools/test_firmware_lockdown.sh) ---
# Google's video-call effects (background blur, portrait relight, face retouch: VcEffects) run their LiteRT models on the NPU
# ("*_litert_accelerator": "Npu"), which only Googlebooks (Intel Meteor Lake and newer, /dev/accel) have; the Latitude 7320's
# camera HAL loads exactly that config (boot 51). Without an NPU the compile fails, SetEffect stalls and the camera HAL aborts on
# every open while an effect stays on (alesimula/project-churro, Lenovo LOQ 15AHP9). Without an NPU, use LiteRT's CPU path (the
# face detector's already). $1 = config file, $2 = output; returns 1 when nothing names the NPU.
gbos_effects_on_cpu() {
  grep -q '_litert_accelerator": *"Npu"' "$1" 2>/dev/null || return 1
  sed -E 's/(_litert_accelerator": *)"Npu"/\1"Cpu"/g' "$1" > "$2"
}
# Google's effect library picks its config by camera type: effect_config_usb.json for the USB HAL, effect_config_mipi.json for
# the legacy-wrapper (libcamera) provider, which our built-in cameras use with CAMERA_LIBCAMERA. Google's image ships only the USB
# one, so the libcamera cameras got no effects at all (provider.rs "Config file not found", stream_manipulators: [], NVMe boot 16:
# blur FULL set, nothing done). Add a MIPI config that is a copy of the effective USB one (CPU and GPU_SW rewrites included):
# tmpfs over the read-only folder, everything copied back. $1 = camera config folder, $2 = staging folder.
# Returns 1 when there is nothing to do, 2 on failure (the folder is left as it was).
gbos_effects_mipi() {
  [ -f "$1/effect_config_usb.json" ] && [ ! -e "$1/effect_config_mipi.json" ] || return 1
  rm -rf "$2" && mkdir -p "$2" && cp -a "$1/." "$2/" && cp "$2/effect_config_usb.json" "$2/effect_config_mipi.json" || return 2
  mount -t tmpfs -o mode=0755 tmpfs "$1" || return 2
  cp -a "$2/." "$1/" || { umount "$1"; return 2; }
}
# --- end camera effects accelerator ---
if ls /dev/accel/accel* >/dev/null 2>&1; then
  log "hook: camera effects: NPU present ($(ls /dev/accel | tr '\n' ' ')), Google's accelerator kept"
else
  for _ec in /new/vendor/etc/camera/effect_config*.json; do
    [ -f "$_ec" ] || continue
    _eo=/tmp/${_ec##*/}.cpu
    gbos_effects_on_cpu "$_ec" "$_eo" && mount --bind "$_eo" "$_ec" \
      && log "hook: camera effects: ${_ec##*/} on the CPU (no NPU): $(grep -c '"Cpu"' "$_eo") models"
  done
fi
gbos_effects_mipi /new/vendor/etc/camera /tmp/vcam; case $? in
  0) log "hook: camera effects: effect_config_mipi.json added for the libcamera cameras ($(ls /new/vendor/etc/camera | wc -l) entries)" ;;
  2) log "hook: camera effects: effect_config_mipi.json NOT added (copy or mount failed)" ;;
esac
# Intel IPU3 CIO2 tablets/2-in-1s (PCI 8086:9d32/1919: Surface Pro 4/5/6/7) expose a world-facing rear camera
# (OV8865 via ipu3-camera.sh as 1209:0001). Declare android.hardware.camera before system_server reads features.xml.
if [ "${CAMERA_REAR:-1}" != 0 ] && [ -f /new/vendor/etc/permissions/features.xml ] && \
   ! grep -q '"android.hardware.camera"' /new/vendor/etc/permissions/features.xml 2>/dev/null; then
  for _ipci in /sys/bus/pci/devices/*; do
    [ -f "$_ipci/vendor" ] && [ "$(cat "$_ipci/vendor" 2>/dev/null)" = "0x8086" ] || continue
    case "$(cat "$_ipci/device" 2>/dev/null)" in
      0x9d32|0x1919)
        sed 's#</permissions>#    <feature name="android.hardware.camera"/>\n</permissions>#' \
          /new/vendor/etc/permissions/features.xml > /tmp/features_ipu3.xml \
          && mount --bind /tmp/features_ipu3.xml /new/vendor/etc/permissions/features.xml \
          && log "hook: IPU3 camera: declared android.hardware.camera in features.xml"
        break
        ;;
    esac
  done
fi
# Only one Trusty VM may own CID 200: drop the plain launcher's auto-start so the on-demand
# (accessor-registering) launcher runs it, falling back to non-protected by itself.
R=/new/system_ext/etc/init/desktop-trusty_security_vm_launcher.rc
sed 's/^    start trusty_security_vm_launcher$/    # gbos: plain launcher disabled/' $R > /tmp/vm_launcher.rc \
  && mount --bind /tmp/vm_launcher.rc $R \
  && log "hook: plain trusty launcher disabled ($(grep -c 'gbos: plain launcher disabled' $R) triggers)"
# Software KeyMint: Trusty's TEE KeyMint needs Google's security chip for its root of trust and
# hangs without it. Hide the Trusty KeyMint/RKP/SecureClock declarations so keystore2 uses
# km_compat, and use a libkm_compat patched to serve its software KeyMint for every security level.
# All library patches (this one, libz, libcrypto) are bound here from patched/MANIFEST: see gbos_bind_patches above.
gbos_bind_patches
[ -f $G/system_ext_manifest.xml ] && mount --bind $G/system_ext_manifest.xml /new/system_ext/etc/vintf/manifest.xml \
  && log "hook: Trusty KeyMint VINTF declarations hidden"
# StrongBox KeyMint (vendor APEX) needs the security chip too, and keystore2 aborts boot when a
# declared KeyMint won't accept module info. Overlay /vendor/apex without that one APEX.
mkdir -p /tmp/vapex && mount --bind /new/vendor/apex /tmp/vapex \
  && mount -t tmpfs -o mode=0755 tmpfs /new/vendor/apex && for f in /tmp/vapex/*; do
    n=${f##*/}; case $n in com.android.hardware.keymint.strongbox.desktop.apex) continue;; esac
    touch /new/vendor/apex/$n && mount --bind $f /new/vendor/apex/$n
  done && log "hook: vendor apex without strongbox: $(ls /new/vendor/apex | tr '\n' ' ')"
# Weaver is Trusty/GSC-backed and only starts with protected_vm.supported=1 (hidden above), but
# its VINTF declaration stays, so LockSettingsService waits on it forever and the Watchdog kills
# system_server ("System process not responding"). Undeclared, LSS goes without Weaver.
W=/new/vendor/etc/vintf/manifest/android.hardware.weaver-service.android-desktop.xml
[ -f $W ] && echo '<manifest version="9.0" type="device"/>' > /tmp/weaver.xml \
  && mount --bind /tmp/weaver.xml $W && log "hook: Weaver VINTF declaration hidden"
# Secretkeeper is Trusty-backed too (VSOCK:200) and never answers. virtualizationservice waits for it
# in allocateInstanceId, so the Linux Terminal's VM never starts. Undeclared, AVF goes without it.
SK=/new/vendor/etc/vintf/manifest/android.hardware.security.secretkeeper.trusty.xml
[ -f $SK ] && echo '<manifest version="9.0" type="device"/>' > /tmp/secretkeeper.xml \
  && mount --bind /tmp/secretkeeper.xml $SK && : > /tmp/empty.rc \
  && mount --bind /tmp/empty.rc /new/vendor/etc/init/android.hardware.security.secretkeeper.trusty.desktop.rc \
  && log "hook: Secretkeeper VINTF declaration hidden"
# Leave com.google.android.snapshot.xml (ISnapshot, IAqueduct) and com.android.desktop.video_chat.xml (IVideoChatManager)
# alone: system_server implements all three (desktop-services.jar: SnapshotSystemService, DesktopVideoChatManager) and
# servicemanager refuses to register an undeclared VINTF service. Hiding them (2026-11-17 to 11-22) made system_server's
# publish fail ("VINTF declaration error", BOOT FAILURE starting DesktopVideoChatManager), so dras and
# storage_metrics_service waited for them for the whole uptime, and the camera HAL's video-chat client lost its manager.
# Their "Waited one second" lines until system_server is up (~70 s after the HALs start) are expected.
LR=/new/vendor/etc/init/init.lapis.rc
if [ "${KEEP_LAPIS_POWER_LIMITS:-0}" != 1 ] && [ -f "$LR" ] && gbos_filter_lapis_power_limits "$LR" /tmp/init.lapis.rc &&
   ! cmp -s "$LR" /tmp/init.lapis.rc && mount --bind /tmp/init.lapis.rc "$LR"; then
  log "hook: Lapis CPU power-limit writes removed from init.lapis.rc (firmware limits kept)"
fi
gbos_latitude_thermal_config /new "$G/thermal/latitude7320_thermal_info_config.json" \
  "$(cat /sys/class/dmi/id/product_name 2>/dev/null)" || gbos_generic_thermal_config /new
gbos_thermal_hal_hide_google /new
# Gatekeeper is Trusty-backed (VSOCK:200) and enroll never returns, so setting a lock-screen
# password hangs LockSettingsService (and every Settings screen waiting on it). Keep the VINTF
# declaration but don't start the Trusty service: gbos_soft_gk (gbos.rc above) registers
# IGatekeeper/default instead. Without soft_gk on the stick, hide the declaration so enroll fails fast.
GK=/new/vendor/etc/vintf/manifest/android.hardware.gatekeeper-service.trusty.xml
: > /tmp/empty.rc && mount --bind /tmp/empty.rc /new/vendor/etc/init/android.hardware.gatekeeper-service.trusty.rc
if [ -x $G/soft_gk ]; then
  log "hook: Trusty Gatekeeper replaced by software Gatekeeper (soft_gk)"
else
  echo '<manifest version="9.0" type="device"/>' > /tmp/gatekeeper.xml && mount --bind /tmp/gatekeeper.xml $GK \
    && log "hook: Trusty Gatekeeper hidden, no soft_gk (no lock-screen password)"
fi
# Vold's generic USB rule must not see the GBOS stick: its fsck_msdos can "repair" the FAT while
# stage0 has it mounted. Hide only that disk's sysfs block node before Android coldplugs devices;
# this leaves other USB disks visible to vold. If we cannot identify and hide the boot disk,
# fail closed by removing the generic rule.
gbos_hide_boot_usb_from_vold() {
  gh_dev=${1:-}
  [ -n "$gh_dev" ] || return 0
  gh_name=${gh_dev##*/}
  gh_sys=$(readlink -f "/sys/class/block/$gh_name" 2>/dev/null) || {
    log "hook: cannot resolve GBOS stick block device $gh_dev; keeping vold USB rule disabled"
    return 1
  }
  [ -d "$gh_sys" ] || {
    log "hook: GBOS stick sysfs path missing for $gh_dev; keeping vold USB rule disabled"
    return 1
  }
  [ -f "$gh_sys/partition" ] && gh_sys=${gh_sys%/*}
  case $gh_sys in
    */usb*) ;;
    *)
      log "hook: GBOS stick is not on a USB sysfs path ($gh_sys); keeping vold USB rule disabled"
      return 1
      ;;
  esac
  [ -d "$gh_sys" ] || {
    log "hook: GBOS stick parent disk sysfs path missing ($gh_sys); keeping vold USB rule disabled"
    return 1
  }
  mkdir -p /dev/gbos-vold-exclude || {
    log "hook: cannot create vold exclusion mount source; keeping vold USB rule disabled"
    return 1
  }
  if mount --bind /dev/gbos-vold-exclude "$gh_sys"; then
    log "hook: GBOS stick block device hidden from Android vold ($gh_sys)"
    return 0
  fi
  log "hook: cannot hide GBOS stick block device from vold; keeping vold USB rule disabled"
  return 1
}
# The disk vold must not see: the GBOS stick, or else the mounted volume itself when it is on USB. The persistent stick is
# labelled GBOSSYS like an NVMe install, so STICK is empty there and, before this, vold kept its USB rule for it: after unlock
# it found public:8,2 and its fsck_msdos rewrote the FAT under the mounted volume. Chains of files written that boot became
# "free" clusters, reused by later files (boot-13: every logcat file "cluster chain length is 0", kmsg.log ending in another
# file's data; HANDOFF.md 2026-11-24). An internal (non-USB) volume prints nothing: vold's USB rule never matches it.
gbos_vold_boot_disk() { # STICK DEV
  if [ -n "${1:-}" ]; then echo "$1"; return 0; fi
  [ -n "${2:-}" ] || return 0
  gv_sys=$(readlink -f "/sys/class/block/${2##*/}" 2>/dev/null) || return 0
  case $gv_sys in */usb*) echo "$2";; esac
  return 0
}
# Prints /dev/block/<kname> when /data is (or will be) backed by a real block device, or nothing on tmpfs (live mode).
# hook.sh runs before stage0_init.sh mounts /new/data, so when /new/data is not yet in /proc/mounts and FROM=nvme, locate
# GBOS_DATA on the system disk using the same ext4-label / GPT-PARTNAME lookup stage0_init.sh uses.
# Note: stage0_init.sh already uses $SYS for the GBOSSYS block device, so use GBOS_SYSFS_ROOT (not SYS).
# PROC_MOUNTS=, GBOS_SYSFS_ROOT=, GBOS_DEV_ROOT=, GBOS_FINDFS= are only for tests.
gbos_stage0_data_blk() {
  _db_s=${GBOS_SYSFS_ROOT:-/sys}; _db_d=${GBOS_DEV_ROOT:-/dev}
  _db_src=$(awk '$2=="/new/data"{print $1; exit}' "${PROC_MOUNTS:-/proc/mounts}" 2>/dev/null)
  if [ -n "$_db_src" ]; then
    case "$_db_src" in /dev/*) _db_k=${_db_src##*/} ;; *) return 0 ;; esac
  elif [ "${FROM:-}" = nvme ]; then
    _db_k=; _db_pd=
    [ -n "${DEV:-}" ] && _db_pd=$(basename "$(readlink -f "$_db_s/class/block/${DEV##*/}/.." 2>/dev/null)" 2>/dev/null)
    if [ -n "$_db_pd" ]; then
      for _db_q in "$_db_s"/class/block/"$_db_pd"/*/partition; do
        [ -e "$_db_q" ] || continue; _db_n=${_db_q%/partition}; _db_n=${_db_n##*/}
        [ -b "$_db_d/$_db_n" ] || continue
        if [ "$(dd if="$_db_d/$_db_n" bs=1 skip=1080 count=2 2>/dev/null | od -An -tx1 | tr -d ' \n')" = 53ef ] \
          && [ "$(dd if="$_db_d/$_db_n" bs=1 skip=1144 count=16 2>/dev/null | tr -d '\000')" = GBOS_DATA ]; then
          _db_k=$_db_n; break
        fi
      done
      if [ -z "$_db_k" ]; then
        for _db_q in "$_db_s"/class/block/"$_db_pd"/*/partition; do
          [ -e "$_db_q" ] || continue; _db_n=${_db_q%/partition}; _db_n=${_db_n##*/}
          if grep -qx 'PARTNAME=GBOS_DATA' "$_db_s/class/block/$_db_n/uevent" 2>/dev/null \
            && { [ -b "$_db_d/$_db_n" ] || [ -n "${GBOS_DEV_ROOT:-}" ]; }; then
            _db_k=$_db_n; break
          fi
        done
      fi
    fi
    if [ -z "$_db_k" ] && [ "${GBOS_FINDFS:-1}" = 1 ]; then
      _db_p=$(findfs LABEL=GBOS_DATA 2>/dev/null) || _db_p=
      case "$_db_p" in /dev/*) _db_k=${_db_p##*/} ;; esac
    fi
  else
    return 0
  fi
  case "$_db_k" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
  [ -e "$_db_s/class/block/$_db_k" ] && echo "/dev/block/$_db_k"
  return 0
}
# $1 = fstab, $2 = 1 keeps vold's USB rule (the GBOS stick is hidden from it), $3 = 1 when the machine has a built-in eMMC disk,
# $4 = /dev/block/<kname> for /data when stage0 mounted a block-backed /new/data: vold's VolumeManager::getStorageSize() (Settings >
# Storage) requires dirname(realpath(blk_device)) == "/dev/block" and /sys/block/<disk>/size, while first_stage_mount makes second-stage
# init's mount_all skip re-mounting /data and drops wait/check/formattable/fileencryption/checkpoint. Empty $4 (live tmpfs) keeps the
# >16-char LABEL fallback.
# Google's fstab also gives vold a second NVMe drive (nvme[1-9]: a Googlebook's expansion slot) and every MMC host (SD slot and
# eMMC). On a PC those are internal disks (Windows, data), which vold would mount read-write or offer to format: the NVMe rule always
# goes, the MMC one when an eMMC disk is present (SD card readers keep working on other machines). Idea from alesimula/project-churro.
gbos_stage0_fstab_overlay() {
  _fo_mmc='/^[^#]*mmc_host[^[:space:]]*[[:space:]].*voldmanaged=/d'
  [ "${3:-0}" = 1 ] || _fo_mmc='/^#gbos-never-matches#/d'
  _fo_data='s#^/dev/block/by-name/userdata[[:space:]][[:space:]]*#LABEL=gbos-data-mounted-by-stage0 #'
  [ -n "${4:-}" ] && _fo_data="s#^/dev/block/by-name/userdata[[:space:]][[:space:]]*\(/data[[:space:]][^[:space:]]*[[:space:]][^[:space:]]*\)[[:space:]].*#$4 \1 first_stage_mount,quota,reservedsize=128M#"
  if [ "${2:-0}" = 1 ]; then
    sed \
      -e '/^[^#]*\/nvme\/nvme\[1-9\][^[:space:]]*[[:space:]].*voldmanaged=/d' \
      -e "$_fo_mmc" \
      -e "$_fo_data" "$1"
  else
    sed \
      -e '/voldmanaged=usb/d' \
      -e '/^[^#]*\/nvme\/nvme\[1-9\][^[:space:]]*[[:space:]].*voldmanaged=/d' \
      -e "$_fo_mmc" \
      -e "$_fo_data" "$1"
  fi
}
# 1 when a built-in eMMC disk is present (an MMC card of type "MMC"; SD cards say "SD"). SYS= is only for tests.
gbos_has_emmc() {
  for _he in "${SYS:-/sys}"/bus/mmc/devices/*/type; do
    [ "$(cat "$_he" 2>/dev/null)" = MMC ] && { echo 1; return 0; }
  done
  echo 0
}
F=/new/vendor/etc/fstab.android-desktop
VOLD_USB_OK=0
VOLD_BOOT_DISK=$(gbos_vold_boot_disk "${STICK:-}" "${DEV:-}")
if gbos_hide_boot_usb_from_vold "$VOLD_BOOT_DISK"; then VOLD_USB_OK=1; fi
FSTAB_OVERLAY_OK=0
GBOS_EMMC=$(gbos_has_emmc)
GBOS_DATA_BLK=$(gbos_stage0_data_blk)
if gbos_stage0_fstab_overlay "$F" "$VOLD_USB_OK" "$GBOS_EMMC" "$GBOS_DATA_BLK" > /tmp/fstab.android-desktop; then
  log "hook: vold: second-NVMe rule removed$([ "$GBOS_EMMC" = 1 ] && echo ', MMC rule removed (built-in eMMC disk present)' || echo ', MMC/SD rule kept (no eMMC disk)')"
  if grep -q -E '^(LABEL=gbos-data-mounted-by-stage0|/dev/block/[^[:space:]]+) /data ' /tmp/fstab.android-desktop; then
    log "hook: duplicate userdata wait skipped (stage0 already mounted /data${GBOS_DATA_BLK:+ on $GBOS_DATA_BLK})"
  else
    log "hook: userdata wait skip NOT applied (fstab entry changed)"
  fi
  if mount --bind /tmp/fstab.android-desktop "$F"; then
    FSTAB_OVERLAY_OK=1
    if [ "$VOLD_USB_OK" = 1 ] && grep -q 'voldmanaged=usb' /tmp/fstab.android-desktop; then
      if [ -n "$VOLD_BOOT_DISK" ]; then
        log "hook: boot disk $VOLD_BOOT_DISK excluded from vold; vold USB rule retained for external storage"
      else
        log "hook: no GBOS USB stick to exclude; vold USB rule retained"
      fi
    else
      log "hook: vold USB rule removed from fstab (GBOS stick exclusion unavailable)"
    fi
  else
    log "hook: fstab overlay FAILED"
  fi
else
  log "hook: fstab overlay generation FAILED"
fi
if [ "$VOLD_USB_OK" != 1 ] && [ "$FSTAB_OVERLAY_OK" != 1 ]; then
  log "FATAL: neither GBOS USB masking nor fstab exclusion succeeded; stopping before Android"
  while :; do shell "USB storage safety could not be established; power off or reboot"; done
fi
# Audio: the audio HAL (dras) needs a config whose <soundcard> equals the ALSA card id. Google ships only its SOF
# SoundWire card; gbos/audio/gbos-hda-pch is the legacy-HDA one (card id PCH, true for nearly every Intel PCH HDA
# laptop). For any other main card (SOF: sof-hda-dsp, sof-rt5682, ...) a copy is generated with that card's id and
# name and the PCM numbers / mic / jack devices read from /proc/asound and /proc/bus/input/devices (usb/audio/gen_config.sh,
# tools/test_audio_config.sh); the mixer controls are still a best-effort guess (they differ per codec).
# --- audio card selection (tested by tools/test_audio_config.sh) ---
# The main sound card = the first one with a codec that is not HDMI/DisplayPort audio. A laptop with a GPU registers the GPU's
# HDMI/DP audio as card 0 (AMD: "HD-Audio Generic" id Generic, codec "ATI R6xx HDMI"; NVIDIA: "HDA NVidia"), so the name is no
# guide. Cards without HDA codec files (SoundWire/ASoC) fall back to the first card whose name is not HDMI/GPU audio.
# ASOUND= is only for the test.
gbos_audio_card() {
  _as=${ASOUND:-/proc/asound}
  for _n in $(sed -n 's/^ *\([0-9][0-9]*\) \[.*/\1/p' $_as/cards 2>/dev/null); do
    if cat $_as/card$_n/codec#* 2>/dev/null | grep '^Codec:' | grep -q -v -i -E 'hdmi|displayport'; then
      grep "^ *$_n \[" $_as/cards; return 0
    fi
  done
  grep '\[' $_as/cards 2>/dev/null | grep -v -i -E 'hdmi|nvidia|HDA ATI|radeon' | head -n 1
}
# --- end audio card selection ---
A=/new/vendor/etc/audio
AC=gbos-hda-pch
if [ -f $G/audio/gbos-hda-pch/audio_config.xml ]; then
  CARD=$(gbos_audio_card)
  CID=$(echo "$CARD" | sed -n 's/^ *[0-9]* \[\([^] ]*\) *\].*/\1/p'); CNAME=$(echo "$CARD" | sed -n 's/.* - //p')
  # Free the first id by leaving the GPU HDMI audio unbound, then re-probe the internal card.
  case "$CID" in *[!A-Za-z0-9]*)
    CNO=$(echo "$CARD" | sed -n 's/^ *\([0-9][0-9]*\) \[.*/\1/p')
    BCNO=
    for _cn in $(sed -n 's/^ *\([0-9][0-9]*\) \[.*/\1/p' /proc/asound/cards); do
      [ "$_cn" = "$CNO" ] && continue
      if grep -h '^Codec:' /proc/asound/card$_cn/codec#* 2>/dev/null | grep -qiE 'HDMI|DisplayPort'; then BCNO=$_cn; break; fi
    done
    D=/sys/bus/pci/drivers/snd_hda_intel
    MDEV=$(readlink -f /sys/class/sound/card$CNO/device 2>/dev/null); MDEV=${MDEV##*/}
    BDEV=$(readlink -f /sys/class/sound/card$BCNO/device 2>/dev/null); BDEV=${BDEV##*/}
    if [ -n "$BCNO" ] && [ -d $D/$MDEV ] && [ -d $D/$BDEV ] \
       && echo "$BDEV" > $D/unbind && echo "$MDEV" > $D/unbind && echo "$MDEV" > $D/bind; then
      CARD=
      _try=0
      while [ -z "$CARD" ] && [ "$_try" -lt 20 ]; do
        CARD=$(gbos_audio_card)
        [ -n "$CARD" ] || sleep 0.1
        _try=$((_try + 1))
      done
      CID=$(echo "$CARD" | sed -n 's/^ *[0-9]* \[\([^] ]*\) *\].*/\1/p'); CNAME=$(echo "$CARD" | sed -n 's/.* - //p')
      if [ -n "$CID" ]; then
        # Stage0 has no hotplug mdev daemon, so rebuild /dev/snd from the post-reprobe sysfs devices.
        mkdir -p /dev/snd
        rm -f /dev/snd/*
        _snd_ok=1
        for _snd in /sys/class/sound/*; do
          [ -r "$_snd/dev" ] || continue
          _snd_name=${_snd##*/}
          case "$_snd_name" in card[0-9]*) continue;; esac
          _snd_dev=$(cat "$_snd/dev")
          _snd_major=${_snd_dev%:*}; _snd_minor=${_snd_dev#*:}
          case "$_snd_major:$_snd_minor" in *[!0-9:]*|:*) _snd_ok=0; continue;; esac
          mknod -m 0660 "/dev/snd/$_snd_name" c "$_snd_major" "$_snd_minor" || _snd_ok=0
        done
        [ "$_snd_ok" = 1 ] || log "hook: failed to recreate some /dev/snd nodes from sysfs"
        log "hook: HDMI audio left unbound; internal audio card is '$CARD'"
      else
        log "hook: internal audio card did not register after HDMI audio unbind and re-probe"
      fi
    else
      [ -n "$MDEV" ] && [ -d "$D/$MDEV" ] || { [ -n "$MDEV" ] && echo "$MDEV" > $D/bind; }
      log "hook: could not re-probe internal audio card; HDMI audio may be unavailable"
    fi;;
  esac
  if [ -z "$CID" ]; then
    log "hook: no ALSA card; leaving vendor audio configuration untouched"
  else
  mkdir -p /tmp/gbos-audio
  if [ -n "$CID" ] && [ "$CID" != PCH ]; then
    AC=gbos-gen
    # gen_config.sh also remaps PCM numbers, the internal mic (SOF: the DMIC PCM) and the jack input devices to what this card has
    if [ -f $G/audio/gen_config.sh ] && AMSG=$(sh $G/audio/gen_config.sh $G/audio/gbos-hda-pch $G/audio/audio_default.xml /tmp/gbos-audio $AC "$CID" "$CNAME" 2>&1); then
      log "hook: audio $AMSG"
      cat /tmp/gbos-audio/$AC/audio_config.xml > $L/audio_config.generated.xml 2>/dev/null
    else
      log "hook: audio gen_config.sh missing or failed (${AMSG:-no output}), plain card id/name substitution"
      rm -rf /tmp/gbos-audio/$AC; cp -r $G/audio/gbos-hda-pch /tmp/gbos-audio/$AC
      sed -i "s/HDA Intel PCH/$CNAME/g; s/PCH/$CID/g" /tmp/gbos-audio/$AC/*.xml
      sed "s/<soundcard>PCH/<soundcard>$CID/; s#gbos-hda-pch#$AC#" $G/audio/audio_default.xml > /tmp/gbos-audio/audio_default.xml
    fi
    # Machine-specific mixer routes: the HDA template's controls do not exist on SoundWire cards. Keyed by DMI as well as the card id,
    # because other SoundWire laptops also have the card id sofsoundwire.
    if [ "$CID" = sofsoundwire ] && [ -f $G/audio/mixer_paths_surface_laptop_7.xml ] \
       && grep -qi 'Surface Laptop.*7th Edition' /sys/class/dmi/id/product_name 2>/dev/null; then
      cp $G/audio/mixer_paths_surface_laptop_7.xml /tmp/gbos-audio/$AC/mixer_paths.xml \
        && log "hook: audio mixer_paths for the Surface Laptop 7 (RT1320/RT721) installed"
      if [ -f $G/audio/audio_config_surface_laptop_7.xml ]; then
        cp $G/audio/audio_config_surface_laptop_7.xml /tmp/gbos-audio/$AC/audio_config.xml \
          && log "hook: audio audio_config for the Surface Laptop 7 installed"
      fi
    fi
    if [ "$CID" = sofsoundwire ] && [ -f $G/audio/mixer_paths_latitude_7320.xml ] \
       && grep -qi 'Latitude 7320 Detachable' /sys/class/dmi/id/product_name 2>/dev/null \
       && grep -qi '0TNW0H' /sys/class/dmi/id/board_name 2>/dev/null; then
      cp $G/audio/mixer_paths_latitude_7320.xml /tmp/gbos-audio/$AC/mixer_paths.xml \
        && log "hook: audio mixer_paths for Dell Latitude 7320 Detachable (RT1316) installed"
      if [ -f $G/audio/audio_config_latitude_7320.xml ]; then
        cp $G/audio/audio_config_latitude_7320.xml /tmp/gbos-audio/$AC/audio_config.xml \
          && log "hook: audio audio_config for Dell Latitude 7320 Detachable (RT711/RT714) installed"
      fi
    fi
    if [ -f $G/audio/mixer_paths_atlas.xml ] && [ -f $G/audio/audio_config_atlas.xml ] \
       && grep -qi '^Atlas$' /sys/class/dmi/id/product_name 2>/dev/null \
       && grep -q '\[MAX98373' /proc/asound/cards 2>/dev/null; then
      cp $G/audio/mixer_paths_atlas.xml /tmp/gbos-audio/$AC/mixer_paths.xml \
        && cp $G/audio/audio_config_atlas.xml /tmp/gbos-audio/$AC/audio_config.xml \
        && sed "s/<soundcard>PCH/<soundcard>MAX98373/; s#gbos-hda-pch#$AC#" $G/audio/audio_default.xml > /tmp/gbos-audio/audio_default.xml \
        && cat /tmp/gbos-audio/$AC/audio_config.xml > $L/audio_config.generated.xml 2>/dev/null \
        && log "hook: audio config + mixer_paths for Google Atlas (AVS MAX98373/DA7219/DMIC) installed"
      if [ -f $G/audio/atlas_init.sh ]; then
        sh $G/audio/atlas_init.sh "$G" > $L/atlas-audio-init.txt 2>&1 \
          && log "hook: audio atlas_init.sh applied (MAX98373/DMIC/DA7219)"
      fi
    fi
    if [ "$CID" = sofsoundwire ] && [ -f $G/audio/mixer_paths_xps_13_9350.xml ] \
       && grep -qi 'XPS 13 9350' /sys/class/dmi/id/product_name 2>/dev/null \
       && grep -qi '0XPT8R' /sys/class/dmi/id/board_name 2>/dev/null; then
      cp $G/audio/mixer_paths_xps_13_9350.xml /tmp/gbos-audio/$AC/mixer_paths.xml \
        && log "hook: audio mixer_paths for Dell XPS 13 9350 (RT1318/RT714) installed"
      if [ -f $G/audio/audio_config_xps_13_9350.xml ]; then
        cp $G/audio/audio_config_xps_13_9350.xml /tmp/gbos-audio/$AC/audio_config.xml \
          && log "hook: audio audio_config for Dell XPS 13 9350 (RT1318/RT714) installed"
      fi
    fi
    # Cirrus CS42L43 SoundWire codec (Lenovo Yoga Slim 7 14ILL10 and other Lunar/Meteor Lake machines): its muxes start at None, so
    # nothing is heard until they are routed. With "sidecar" CS35L56 amps (spi-cs35l56-left/right on the codec's SPI bus) the speaker
    # goes out on the codec's ASP to the amps; without them the codec drives the speaker itself.
    if [ "$CID" = sofsoundwire ] && [ -n "$(readlink /sys/bus/soundwire/devices/sdw:*:01fa:4243:*/driver 2>/dev/null)" ]; then
      if [ -e /sys/bus/spi/devices/spi-cs35l56-left ]; then CSMP=mixer_paths_sdw_cs42l43_bridge.xml; else CSMP=mixer_paths_sdw_cs42l43.xml; fi
      [ -f $G/audio/$CSMP ] && cp $G/audio/$CSMP /tmp/gbos-audio/$AC/mixer_paths.xml \
        && log "hook: audio mixer_paths for the CS42L43 installed ($CSMP)"
    fi
    # ASRC lives in /tmp of the initramfs, which switch_root deletes: a bind mount of it is empty in Android (dras: "Failed to read
    # /vendor/etc/audio/gbos-gen/audio_config.xml"), so the files are copied into the tmpfs over /vendor/etc/audio below.
    ASRC=/tmp/gbos-audio/$AC; ADEF=/tmp/gbos-audio/audio_default.xml
  else
    ASRC=$G/audio/gbos-hda-pch; ADEF=$G/audio/audio_default.xml
    # The template's Master volume 87 is the usual Realtek maximum. A codec with another step count (ALC298: 127, issues 31/32)
    # gets a copy with its own maxima (usb/audio/volmax.sh); the shipped files stay as they are.
    CNO=$(echo "$CARD" | sed -n 's/^ *\([0-9][0-9]*\) \[.*/\1/p')
    if [ -n "$CNO" ] && [ -f $G/audio/volmax.sh ] && rm -rf /tmp/gbos-audio/$AC && cp -r $ASRC /tmp/gbos-audio/$AC; then
      VMSG=$(sh $G/audio/volmax.sh /proc/asound/card$CNO /tmp/gbos-audio/$AC/mixer_paths.xml) && ASRC=/tmp/gbos-audio/$AC
      log "hook: audio $VMSG"
    fi
    # The template's jack device "HDA Intel PCH Headphone Mic" is the Latitude 5300's combo jack. A board with separate jacks
    # (desktop OptiPlex 3020: "Front Headphone", "Front Mic"; issue 88) has no such device, and dras then gives no sound at all.
    # jacks.sh names the devices this card has (usb/audio/jacks.sh, the same choice gen_config.sh makes for other cards).
    if [ -f $G/audio/jacks.sh ]; then
      [ "$ASRC" = /tmp/gbos-audio/$AC ] || { rm -rf /tmp/gbos-audio/$AC && cp -r $ASRC /tmp/gbos-audio/$AC && ASRC=/tmp/gbos-audio/$AC; }
      [ "$ASRC" = /tmp/gbos-audio/$AC ] && JMSG=$(sh $G/audio/jacks.sh $ASRC/audio_config.xml "$CNAME") && log "hook: audio $JMSG"
    fi
  fi
  mkdir -p /tmp/vaudio && mount --bind $A /tmp/vaudio && mount -t tmpfs -o mode=0755 tmpfs $A \
    && for f in /tmp/vaudio/*; do n=${f##*/}; { [ -d $f ] && mkdir -p $A/$n || touch $A/$n; } && mount --bind $f $A/$n; done \
    && mkdir -p $A/$AC && cp -r $ASRC/. $A/$AC/ \
    && mount --bind $ADEF /new/vendor/etc/data/hal_configs/audio_default.xml \
    && log "hook: audio config $AC (card id ${CID:-none}, name ${CNAME:-none}) active"
  fi
fi
# apgetty (UART shell) has no UART configured here and crash-loops
: > /tmp/empty.rc && mount --bind /tmp/empty.rc /new/system_ext/etc/init/apgetty.rc && log "hook: apgetty disabled"
mount --bind /tmp/empty.rc /new/vendor/etc/init/hal_desktop_charge_control_default.rc 2>/dev/null && log "hook: charge_control disabled"
mount --bind /tmp/empty.rc /new/vendor/etc/init/suspend_notification_service.rc 2>/dev/null && log "hook: suspend_notification disabled"
mount --bind /tmp/empty.rc /new/vendor/etc/init/suspend_diagnostics.rc 2>/dev/null && log "hook: suspend_diagnostics disabled"
# --- pstore release (tested by tools/test_firmware_lockdown.sh) ---
# efi_pstore keeps every oops/panic record in the firmware's EFI variable store (NVRAM) until someone deletes it; nothing did,
# so records piled up across crashes, and a full NVRAM upsets some firmware (no boot entries saved, settings lost). stage0 copies
# them to logs/boot-N/pstore-prev; once each one is there with the same size, delete it from /sys/fs/pstore (= from NVRAM).
# A record that was not copied stays. $1 = pstore dir, $2 = copy dir. Prints "kept deleted".
gbos_pstore_release() {
  _pr_k=0; _pr_d=0
  for _pr_f in "$1"/*; do
    [ -f "$_pr_f" ] || continue
    if [ -f "$2/${_pr_f##*/}" ] && [ "$(wc -c < "$_pr_f")" = "$(wc -c < "$2/${_pr_f##*/}")" ] && rm -f "$_pr_f" 2>/dev/null \
       && [ ! -e "$_pr_f" ]; then _pr_d=$((_pr_d + 1)); else _pr_k=$((_pr_k + 1)); fi
  done
  echo "$_pr_k $_pr_d"
}
# --- end pstore release ---
if grep -q ' /sys/fs/pstore pstore ' /proc/mounts 2>/dev/null; then
  read -r _pr_kept _pr_del <<EOF
$(gbos_pstore_release /sys/fs/pstore "$L/pstore-prev")
EOF
  [ "$_pr_kept$_pr_del" = 00 ] || log "hook: pstore: $_pr_del crash record(s) copied to pstore-prev and deleted from EFI NVRAM, $_pr_kept kept"
fi
# --- firmware lockdown (tested by tools/test_firmware_lockdown.sh) ---
# SAFETY: Googlebooks update their own firmware from Android without asking. fwupd starts at every boot ("on boot": the fwupd-binder
# daemon plus fwupd_blocking_update) with the public LVFS remote enabled and ApprovalRequired=false: on a PC it can match and flash
# the BIOS (UEFI capsule), NVMe SSD, dock and USB-hub firmware (Dell publishes Latitude firmware there). The 7320's boot 51 ran
# fwupdmgr every boot, and the VPD executor ran flashrom against the laptop's SPI flash (it failed only because this kernel has no
# /dev/mem and no SPI-flash driver). futility-executor is the coreboot updater HAL. Idea from alesimula/project-churro
# (features/firmware-lockdown), deliberately without a switch to turn it back on. Kept: the VPD executor service itself
# (system_server's DesktopRepairModeService waits for it and the watchdog would kill system_server); with vpd/flashrom unusable
# every call fails, which system_server already catches. Every tool is bound to /dev/null: exec fails with EACCES.
# $1 = new root. Prints one line per thing done.
gbos_firmware_lockdown() {
  _fl_n=0
  for _fl_rc in fwupd futility-executor fwtool; do
    [ -f "$1/vendor/etc/init/$_fl_rc.rc" ] && mount --bind /tmp/empty.rc "$1/vendor/etc/init/$_fl_rc.rc" \
      && echo "service $_fl_rc.rc hidden"
  done
  _fl_x=$1/vendor/etc/vintf/manifest/vendor.google.desktop.futility-executor.xml
  [ -f "$_fl_x" ] && echo '<manifest version="9.0" type="device"/>' > /tmp/futility-executor.xml \
    && mount --bind /tmp/futility-executor.xml "$_fl_x" && echo "futility-executor VINTF declaration hidden"
  for _fl_b in flashrom futility vpd fwtool elogtool fwupdmgr fwupd-binder fwupd_blocking_update fw-updater-wrapper; do
    [ -f "$1/vendor/bin/$_fl_b" ] && mount --bind /dev/null "$1/vendor/bin/$_fl_b" && _fl_n=$((_fl_n + 1))
  done
  echo "$_fl_n firmware tools made unusable"
}
# --- end firmware lockdown ---
: > /tmp/empty.rc
gbos_firmware_lockdown /new | while read -r _fl_l; do log "hook: firmware lockdown: $_fl_l"; done
log "hook: kvm: $(ls /sys/class/misc | grep -E 'kvm|vhost' | tr '\n' ' ')"

# KVM trace -> kvmtrace.txt is opt-in; it can write tens of megabytes while Trusty starts.
if [ "${KVM_TRACE:-0}" = 1 ]; then
  T=/tmp/tracing; mkdir -p "$T"
  if mount -t tracefs tracefs "$T"; then
    E=$T/events/kvm
    echo 8192 > "$T/buffer_size_kb"
    for ev in kvm_inj_exception kvm_emulate_insn kvm_userspace_exit kvm_exit kvm_pio kvm_mmio kvm_hypercall kvm_fast_mmio kvm_inj_virq kvm_pic_set_irq kvm_ioapic_set_irq kvm_msi_set_irq kvm_set_irq kvm_apic_accept_irq; do
      [ -d "$E/$ev" ] && echo 1 > "$E/$ev/enable"
    done
    ( exec 4<"$T/trace_pipe"; /gbos/busybox dd bs=4096 count=8000 iflag=fullblock <&4 >> "$L/kvmtrace.txt" 2>/dev/null ) &
    log "hook: kvm tracing (all exits) -> kvmtrace.txt"
  else
    log "hook: tracefs mount FAILED"
  fi
else
  log "hook: KVM tracing disabled (KVM_TRACE=0)"
fi
