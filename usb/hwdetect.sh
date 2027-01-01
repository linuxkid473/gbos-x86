# gbOS86 hardware detection: sourced by stage0_init.sh (once the gbos volume is mounted at /gbos) and by hook.sh.
# Needs: $G (gbos dir), log(), $L (boot log dir, optional). Pure busybox ash.
#
# What it does, in order (every step is non-fatal; a laptop just ends up with fewer drivers):
#  1. gbos_modules_mount: bind the stick's full module tree (gbos/modules/lib/modules/<uname -r>, depmod'ed,
#     ~1000 drivers) over /lib/modules, so modprobe can resolve any device's modalias.
#  2. gbos_coldplug: the usual udev trick without udev: read every device's `modalias` from sysfs and
#     `modprobe -a` them, repeated because a loaded driver (HDA controller, USB hub, ...) creates new devices.
#     This finds the right Wi-Fi, Bluetooth, audio (HDA or SOF), touchpad/keyboard (I2C-HID, ISH, PS/2),
#     laptop hotkey/backlight (dell/hp/thinkpad/ideapad/asus/...), card-reader and webcam drivers on any machine.
#     MODOPTS="xe.enable_psr=0 ..." in gbos.cfg (the same module.param=value spelling as on a Linux kernel command line)
#     loads those modules first with the given parameters (gbos_modopts), so a screen/driver quirk fix needs no kernel rebuild.
#  3. firmware: the kernel's firmware loader looks in gbos/firmware (a copy of linux-firmware, trimmed).
#  4. gbos_hw_report: writes hwdetect.txt next to the other boot logs: what got a driver, what didn't,
#     which firmware files were missing.
GBOS_FWPATH=/sys/module/firmware_class/parameters/path

gbos_modules_mount() {
  KVER=$(uname -r)
  grep -q " /lib/modules/$KVER " /proc/mounts 2>/dev/null && return 0
  MDIR=""
  if [ -f "$G/modules/lib/modules/$KVER/modules.dep" ]; then
    MDIR="$G/modules/lib/modules/$KVER"
  elif [ -f "$G/modules/lib/modules/${KVER}+/modules.dep" ]; then
    MDIR="$G/modules/lib/modules/${KVER}+"
  fi
  if [ -n "$MDIR" ]; then
    mkdir -p "/lib/modules/$KVER"
    mount --bind "$MDIR" "/lib/modules/$KVER" 2>/dev/null \
      && log "hwdetect: module tree $KVER ($(find /lib/modules/$KVER -name '*.ko' | wc -l) modules) bound from $MDIR" \
      || log "hwdetect: bind mount of $MDIR to /lib/modules/$KVER FAILED"
    return 0
  fi
  # A tree built for another kernel (e.g. "6.18.21-gbos-whl+" on a "6.18.21-gbos-whl" kernel) is not bound: its modules carry the other
  # release in their vermagic and the kernel refuses them. Say so, because the symptom is only "no driver for anything" (i915, Wi-Fi, audio).
  log "hwdetect: gbos/modules/lib/modules/$KVER missing (found: $(ls $G/modules/lib/modules 2>/dev/null | tr '\n' ' '))," \
      "only the initramfs modules are available: rebuild the stick (tools/deploy_stick.sh) with the modules of this kernel"
  return 1
}

# iwlwifi is only the bus half: once it has its firmware it asks for the op_mode driver named in the ucode
# ("... op_mode iwlmvm") with request_module(), which silently does nothing in this initramfs. Without
# iwlmvm there is no wlan0 (boot-20 on kernel #32: iwlwifi loaded, firmware loaded, no Wi-Fi). Load it ourselves.
gbos_load_opmodes() {
  for m in $(dmesg | sed -n 's/.*op_mode \(iwl[a-z]*\).*/\1/p' | sort -u); do
    grep -q "^$m " /proc/modules && continue
    modprobe -q $m && log "hwdetect: loaded $m (op_mode announced by iwlwifi)" || log "hwdetect: modprobe $m FAILED"
  done
}

# IPU6 creates its ISYS capture pipeline on the auxiliary bus after the PCI core probes.
# Explicitly request it once the core is loaded, rather than relying on auxiliary-bus
# modalias coldplug ordering in the Android init environment.
gbos_load_ipu6_isys() {
  PROC_MODULES=${GBOS_PROC_MODULES:-/proc/modules}
  grep -q '^intel_ipu6 ' "$PROC_MODULES" 2>/dev/null || return 0
  grep -q '^intel_ipu6_isys ' "$PROC_MODULES" 2>/dev/null && return 0
  if modprobe -q intel_ipu6_isys; then
    log "hwdetect: loaded intel_ipu6_isys (IPU6 ISYS capture pipeline)"
  else
    log "hwdetect: modprobe intel_ipu6_isys FAILED (IPU6 ISYS capture pipeline)"
  fi
}

# IPU7 and Intel USBIO create their child devices on the auxiliary bus after the PCI/USB cores probe.
# Request their auxiliary drivers explicitly once the cores are loaded.
gbos_load_ipu7_usbio() {
  PROC_MODULES=${GBOS_PROC_MODULES:-/proc/modules}
  if grep -q '^usbio ' "$PROC_MODULES" 2>/dev/null; then
    for _m in gpio-usbio i2c-usbio; do
      _u=$(echo "$_m" | tr '-' '_')
      grep -q "^${_u} " "$PROC_MODULES" 2>/dev/null && continue
      modprobe -q "$_m" && log "hwdetect: loaded $_m (USBIO auxiliary)" || true
    done
  fi
  if grep -q '^intel_ipu7 ' "$PROC_MODULES" 2>/dev/null; then
    for _m in intel-ipu7-isys intel-ipu7-psys; do
      _u=$(echo "$_m" | tr '-' '_')
      grep -q "^${_u} " "$PROC_MODULES" 2>/dev/null && continue
      modprobe -q "$_m" && log "hwdetect: loaded $_m (IPU7 auxiliary)" || true
    done
  fi
}

# The PCI directory of an Apple T2 chip (106b:1801, e.g. MacBookAir8,1). Prints nothing on any other PC.
gbos_t2_bce() {
  for _d in "${GBOS_SYSFS_ROOT:-/sys}"/bus/pci/devices/*; do
    [ "$(cat "$_d/vendor" 2>/dev/null)" = 0x106b ] && [ "$(cat "$_d/device" 2>/dev/null)" = 0x1801 ] || continue
    echo "$_d"; return 0
  done
}

# Apple T2 BCE stack: BusyBox modprobe ignores MODULE_SOFTDEP, so t2bce_vhci and t2bce_ave (no modalias) and
# t2bce_audio (softdep pre: t2bce_core) must be loaded explicitly once t2bce_core has bound PCI 106b:1801.
gbos_load_t2bce() {
  _pm=${GBOS_PROC_MODULES:-/proc/modules}
  _bce=$(gbos_t2_bce)
  [ -n "$_bce" ] || return 0
  if ! grep -q '^t2bce_core ' "$_pm" 2>/dev/null; then
    modprobe -q t2bce_core && log "hwdetect: loaded t2bce_core (Apple T2 BCE)" || return 0
  fi
  _t=0; while [ $_t -lt 20 ] && [ ! -e "$_bce/driver" ]; do sleep 0.1; _t=$((_t+1)); done
  [ -e "$_bce/driver" ] || return 0
  for _m in t2bce_vhci t2bce_audio t2bce_ave; do
    grep -q "^$_m " "$_pm" 2>/dev/null && continue
    modprobe -q "$_m" && log "hwdetect: loaded $_m (Apple T2)" || true
  done
}

# BusyBox modprobe ignores modules.softdep. Register the PMIC child drivers before
# INT3472 probes so its MFD cells are handled in clock, regulator, GPIO order.
gbos_load_tps68470_children() {
  [ "${GBOS_TPS_REQ:-0}" = 1 ] && return 0
  sys=${GBOS_SYSFS_ROOT:-/sys}
  [ "$(cat "$sys/class/dmi/id/sys_vendor" 2>/dev/null)" = "Dell Inc." ] || return 0
  [ "$(cat "$sys/class/dmi/id/product_name" 2>/dev/null)" = "Latitude 7320 Detachable" ] || return 0
  for m in clk-tps68470 tps68470-regulator gpio-tps68470; do
    if modprobe -q "$m"; then
      log "hwdetect: requested $m (INT3472 PMIC child)"
    else
      log "hwdetect: modprobe $m FAILED (INT3472 PMIC child)"
      return 1
    fi
  done
  GBOS_TPS_REQ=1
  return 0
}

# Some SoundWire codec drivers are not autoloaded from their device modalias. Load them before coldplug
# probes the HDA/SOF controller; otherwise the machine driver can parse its topology before codec DAIs exist.
gbos_load_soundwire_codecs() {
  [ -z "$GBOS_SDW_REQ" ] || return 0
  GBOS_SDW_REQ=1
  if modprobe -a -q serial-multi-instantiate snd-hda-scodec-cs35l41-spi snd-soc-rt1320-sdw snd-soc-rt721-sdca snd-soc-rt711-sdca snd-soc-rt1316-sdw snd-soc-rt1318-sdw snd-soc-rt715-sdca 2>/dev/null; then
    log "hwdetect: SoundWire codec modules requested ($1)"
  else
    log "hwdetect: SoundWire codec module request failed ($1)"
  fi
  # Cirrus (Lenovo Yoga Slim 7 14ILL10 / 83JX and other Lunar/Meteor Lake Lenovo/Dell/ASUS): cs42l43 jack/speaker codec, an MFD
  # (cs42l43-sdw binds the SoundWire device and creates the cs42l43-codec/-pinctrl/-spi children); "sidecar" cs35l56 amps hang off
  # the cs42l43's SPI controller (snd-soc-cs35l56-spi), others sit on SoundWire (snd-soc-cs35l56-sdw). Harmless without the chips.
  if modprobe -a -q cs42l43-sdw snd-soc-cs42l43 pinctrl-cs42l43 spi-cs42l43 snd-soc-cs35l56-spi snd-soc-cs35l56-sdw 2>/dev/null; then
    log "hwdetect: Cirrus SoundWire modules requested (cs42l43-sdw, snd-soc-cs42l43, pinctrl/spi-cs42l43, cs35l56-spi/-sdw)"
  fi
}

# Latitude 7320 Detachable: intel_hid (INTC1051; there is no INT33D6 for intel_vbtn) is the only SW_TABLET_MODE source.
# In auto mode it creates its switch only for chassis types 31/32 and only after the first 0xCC/0xCD notify, which
# boots 8-10 (2026-11-18) never logged ("switch event received"), so Android never reached tablet state.
# enable_sw_tablet_mode=2 reads VGBS at probe, so Android sees the initial state too. The parameter is read-only (0444):
# it must be in modprobe.d before coldplug loads intel_hid. TABLET_SWITCH=0 (gbos.cfg) keeps the kernel's auto mode,
# TABLET_SWITCH=1 selects at-first-event; MODOPTS="intel_hid.enable_sw_tablet_mode=N" wins over both.
# Prints the modprobe.d line (if any).
gbos_tablet_switch_opts() {
  sys=${GBOS_SYSFS_ROOT:-/sys}
  [ "$(cat "$sys/class/dmi/id/sys_vendor" 2>/dev/null)" = "Dell Inc." ] || return 0
  [ "$(cat "$sys/class/dmi/id/product_name" 2>/dev/null)" = "Latitude 7320 Detachable" ] || return 0
  case " $MODOPTS " in
    *" intel_hid.enable_sw_tablet_mode="*)
      log "hwdetect: intel_hid tablet switch from MODOPTS" >&2
      return 0 ;;
  esac
  case "${TABLET_SWITCH:-2}" in
    0) log "hwdetect: TABLET_SWITCH=0: intel_hid tablet switch left in auto mode" >&2; return 0 ;;
    1|2) ;;
    *) log "hwdetect: TABLET_SWITCH=$TABLET_SWITCH unknown, using 2" >&2; TABLET_SWITCH=2 ;;
  esac
  echo "options intel_hid enable_sw_tablet_mode=${TABLET_SWITCH:-2}"
  log "hwdetect: intel_hid enable_sw_tablet_mode=${TABLET_SWITCH:-2} (Latitude 7320 Detachable, chassis_type $(cat "$sys/class/dmi/id/chassis_type" 2>/dev/null))" >&2
}

# Latitude 7320 Detachable side buttons: the firmware can send them to Intel HID (\_SB.HIDD) as 5-button-array notifies
# (power 0xCE/0xCF, and per the DSDT 0xC6/0xC7; NEVT/BTNV, HANDOFF.md 2026-12-02). intel_hid only makes its "Intel HID 5
# button array" input when HEBC reports the array or the DMI is in its own list; neither here, so the notifies were dropped
# silently. On the laptop (update 47) only the power button arrives there; volume comes as i8042 keys (gbos_volkeys_load). enable_5_button_array=1 forces the array (intel_hid then also enables the firmware's buttons with BTNE, as
# Windows' Intel HID Event Filter does). Off unless BUTTON_ARRAY=1 (gbos.cfg): the array's keymap reports 0xCE as an instant
# press+release and ignores 0xCF, so Android never sees the power button held (no long press, 2026-12-03); without the array
# intel_hid's "Intel HID events" input reports 0xCE down and 0xCF up at their real times. Read-only parameter: in modprobe.d
# before coldplug. A MODOPTS "intel_hid.enable_5_button_array=" wins. Prints the modprobe.d line (if any).
gbos_button_array_opts() {
  sys=${GBOS_SYSFS_ROOT:-/sys}
  [ "$(cat "$sys/class/dmi/id/sys_vendor" 2>/dev/null)" = "Dell Inc." ] || return 0
  [ "$(cat "$sys/class/dmi/id/product_name" 2>/dev/null)" = "Latitude 7320 Detachable" ] || return 0
  case " $MODOPTS " in *" intel_hid.enable_5_button_array="*) log "hwdetect: intel_hid button array from MODOPTS" >&2; return 0 ;; esac
  [ "${BUTTON_ARRAY:-0}" = 1 ] || { log "hwdetect: intel_hid button array left to the firmware (power button on Intel HID events; BUTTON_ARRAY=1 forces it)" >&2; return 0; }
  echo "options intel_hid enable_5_button_array=1"
  log "hwdetect: intel_hid enable_5_button_array=1 (Latitude 7320 Detachable side buttons)" >&2
}

# Latitude 7320 Detachable volume buttons: the EC sends them as i8042 scan codes on "AT Translated Set 2 keyboard", the
# keyboard cover's device, and Google's DesktopInputDeviceController (desktop-services.jar) disables that internal full
# keyboard in the TABLET device state ("Disable device: 0, on state 3", then InputReader "Ignoring disabled device";
# HANDOFF.md 2026-12-02). gbos/kmod/gbos-volkeys.ko (kernel/gbos_volkeys) moves volume up/down/mute off that device to
# "gbOS86 volume buttons", which has no letter keys, so Android leaves it enabled. VOLUME_KEYS=0 (gbos.cfg) = not loaded.
gbos_volkeys_load() {
  sys=${GBOS_SYSFS_ROOT:-/sys}
  [ "$(cat "$sys/class/dmi/id/sys_vendor" 2>/dev/null)" = "Dell Inc." ] || return 0
  [ "$(cat "$sys/class/dmi/id/product_name" 2>/dev/null)" = "Latitude 7320 Detachable" ] || return 0
  [ "${VOLUME_KEYS:-1}" = 0 ] && { log "hwdetect: VOLUME_KEYS=0: volume buttons stay on the i8042 keyboard"; return 0; }
  [ -f "$G/kmod/gbos-volkeys.ko" ] || { log "hwdetect: gbos-volkeys.ko missing, volume buttons stay on the i8042 keyboard"; return 0; }
  grep -q '^gbos_volkeys ' /proc/modules 2>/dev/null && return 0
  if ${GBOS_INSMOD:-insmod} "$G/kmod/gbos-volkeys.ko" 2>/dev/null; then
    log "hwdetect: gbos-volkeys loaded (Latitude 7320 volume buttons on their own input device)"
  else
    log "hwdetect: gbos-volkeys load FAILED: $(dmesg 2>/dev/null | grep -i 'volkeys' | tail -1)"
  fi
}

# Button key log for logs/boot-N/keys.txt (gbos.rc service gbos_keylog): what the power, volume and other hardware buttons send.
# Logs every event of the button devices (Intel HID, Dell WMI hotkeys, ACPI power/sleep buttons, gpio-keys: none of them carries
# typed text) and, from any other device, only KEY_POWER / KEY_VOLUMEUP / KEY_VOLUMEDOWN / KEY_MUTE. Never other keys.
# $1 = output file, $2 = most event lines kept (default 600).
gbos_keylog() {
  _kl_out=$1; _kl_max=${2:-600}; _kl_nodes=
  {
    echo "button key log $(date '+%F %T %z' 2>/dev/null); devices:"
    for _kl_e in ${GBOS_SYSFS_ROOT:-/sys}/class/input/event*; do
      _kl_n=$(cat "$_kl_e/device/name" 2>/dev/null)
      echo "/dev/input/${_kl_e##*/} $_kl_n"
      case "$_kl_n" in *"Intel HID"*|"Dell WMI hotkeys"|"Power Button"|"Sleep Button"|*gpio-keys*|*[Bb]utton*) _kl_nodes="$_kl_nodes /dev/input/${_kl_e##*/}:" ;; esac
    done
    echo "button devices (all events logged):${_kl_nodes:- none}"
    echo "== events"
  } > "$_kl_out"
  _kl_awk=awk; [ -x /postinstall/busybox ] && _kl_awk="/postinstall/busybox awk"
  ${GBOS_GETEVENT:-getevent} -lt 2>/dev/null | $_kl_awk -v max="$_kl_max" -v nodes="$_kl_nodes " '
    / SYN_REPORT / { next }
    {
      dev = ""; if (match($0, /\/dev\/input\/event[0-9]+:/)) dev = substr($0, RSTART, RLENGTH)
      if (!(dev != "" && index(nodes, " " dev " ")) && $0 !~ /KEY_(POWER|VOLUMEUP|VOLUMEDOWN|MUTE)( |$)/) next
      print; fflush()
      if (++n >= max) { print "(stopped after " max " lines)"; exit }
    }' >> "$_kl_out"
}

# Latitude 7320 Detachable: the BIOS enables SoundWire link 2 and declares an RT1308 amp there that is not fitted (Windows
# enumerates only RT711 link 0, RT1316 link 1, RT714 link 3; the mono topology does not use link 2). Started empty, link 2 logs
# "Bus clash for control word" x11 and, 3 s later, "Clock stop failed -110" before the driver powers it down anyway.
# sdw_link_skip_mask (gbOS soundwire_intel parameter, kernel/isa_emu_patch/sdw_link_skip.py) leaves it off from the start; the
# link stays in the link mask, so the same machine driver and topology are selected. A soundwire-intel.ko without the parameter
# ignores it ("unknown parameter"). MODOPTS="soundwire_intel.sdw_link_skip_mask=0" restores the upstream behaviour.
# Prints the modprobe.d line (if any).
gbos_sdw_link_opts() {
  sys=${GBOS_SYSFS_ROOT:-/sys}
  [ "$(cat "$sys/class/dmi/id/sys_vendor" 2>/dev/null)" = "Dell Inc." ] || return 0
  [ "$(cat "$sys/class/dmi/id/product_name" 2>/dev/null)" = "Latitude 7320 Detachable" ] || return 0
  case " $MODOPTS " in
    *" soundwire_intel.sdw_link_skip_mask="*|*" soundwire-intel.sdw_link_skip_mask="*)
      log "hwdetect: SoundWire link skip mask from MODOPTS" >&2
      return 0 ;;
  esac
  echo "options soundwire_intel sdw_link_skip_mask=4"
  log "hwdetect: soundwire_intel sdw_link_skip_mask=4 (Latitude 7320 Detachable: link 2 has no codec)" >&2
}

# Synaptics InterTouch (PS/2 touchpad handed over to RMI4 over SMBus). ThinkPad X1 Extreme Gen 2 (LENOVO 20QV, Synaptics
# fw 10.32, board id 3512, kernel #68, HANDOFF.md 2026-12-09): psmouse finds the touchpad at 1.4 s, "SMbus companion is not
# ready yet", so it stays PS/2; coldplug then loads i2c_i801 (~42 s), psmouse re-probes and hands the touchpad to rmi_smbus,
# whose probe Oopses (invalid opcode in rmi_read_register_desc from rmi_f12_probe) and, with panic=0, hangs the boot on a
# black screen. psmouse is built in, so modprobe.d cannot set its options: write the parameter (0644) in sysfs before
# coldplug, and the re-probe keeps the touchpad and TrackPoint on PS/2 (pointing, tap, two-finger scroll). The value comes
# from MODOPTS="psmouse.synaptics_intertouch=N" on any laptop (MODOPTS wins), else 0 on the X1 Extreme Gen 2 only.
gbos_synaptics_intertouch() {
  sys=${GBOS_SYSFS_ROOT:-/sys}
  _si_p=$sys/module/psmouse/parameters/synaptics_intertouch
  _si_v=; _si_why=
  for _si_o in $MODOPTS; do
    case "$_si_o" in psmouse.synaptics_intertouch=*) _si_v=${_si_o#*=}; _si_why="from MODOPTS" ;; esac
  done
  if [ -z "$_si_why" ]; then
    [ "$(cat "$sys/class/dmi/id/sys_vendor" 2>/dev/null)" = "LENOVO" ] || return 0
    [ "$(cat "$sys/class/dmi/id/product_version" 2>/dev/null)" = "ThinkPad X1 Extreme 2nd" ] || return 0
    _si_v=0; _si_why="ThinkPad X1 Extreme Gen 2: rmi_smbus Oopses on its touchpad"
  fi
  [ -f "$_si_p" ] || { log "hwdetect: psmouse synaptics_intertouch=$_si_v wanted ($_si_why) but psmouse has no such parameter"; return 0; }
  if echo "$_si_v" > "$_si_p" 2>/dev/null; then
    log "hwdetect: psmouse synaptics_intertouch=$_si_v ($_si_why)"
  else
    log "hwdetect: psmouse synaptics_intertouch=$_si_v ($_si_why) could not be written"
  fi
}

# Apple T2 Macs: Broadcom's firmware offers to do the WPA handshake (FWSUP) and SAE itself, which does not work with Android's
# wpa_supplicant (2.11+): the Mac does not get onto the network. feature_disable=0x82000 leaves both to wpa_supplicant. Only on T2 Macs,
# other PCs with this driver keep its defaults. MODOPTS="brcmfmac.feature_disable=0" restores them here too.
# Prints the modprobe.d line (if any).
gbos_t2_wifi_opts() {
  [ -n "$(gbos_t2_bce)" ] || return 0
  case " $MODOPTS " in *" brcmfmac.feature_disable="*) log "hwdetect: brcmfmac feature_disable from MODOPTS" >&2; return 0 ;; esac
  echo "options brcmfmac feature_disable=0x82000"
  log "hwdetect: brcmfmac feature_disable=0x82000 (Apple T2 Mac: WPA handshake and SAE left to wpa_supplicant)" >&2
}

# MODOPTS="module.param=value ..." (gbos.cfg): configure module parameters generically via /etc/modprobe.d/
# and /etc/modprobe.conf so that when modalias coldplug loads a driver for a detected device, the parameters
# are applied naturally without hardcoding drivers or loading modules for hardware not present.
gbos_modopts() {
  mkdir -p /etc/modprobe.d 2>/dev/null
  : > /etc/modprobe.d/gbos.conf
  # Before MODOPTS, so a MODOPTS option for the same module comes later and wins.
  gbos_tablet_switch_opts >> /etc/modprobe.d/gbos.conf
  gbos_button_array_opts >> /etc/modprobe.d/gbos.conf
  gbos_sdw_link_opts >> /etc/modprobe.d/gbos.conf
  gbos_t2_wifi_opts >> /etc/modprobe.d/gbos.conf

  # Backward compatibility: map legacy XE_PARAMS to options xe ...
  if [ -n "$XE_PARAMS" ]; then
    echo "options xe $XE_PARAMS" >> /etc/modprobe.d/gbos.conf
    log "hwdetect: MODOPTS: mapped legacy XE_PARAMS to xe options"
  fi

  # Backward compatibility: LOAD_I915=0 blacklists i915
  if [ "$LOAD_I915" = "0" ]; then
    echo "blacklist i915" >> /etc/modprobe.d/gbos.conf
    log "hwdetect: MODOPTS: LOAD_I915=0 -> blacklisted i915"
  fi

  [ -n "$MODOPTS" ] || { cp /etc/modprobe.d/gbos.conf /etc/modprobe.conf 2>/dev/null; return 0; }

  # Parse module.param=value entries into "options <module> <param>=<val>"
  echo "$MODOPTS" | tr ' ' '\n' | awk '
    index($0,".")>1 && index($0,"=")>index($0,".") {
      i=index($0,"."); m=substr($0,1,i-1); o[m]=o[m] " " substr($0,i+1)
    }
    /^blacklist=/ { split($0, a, "="); b[a[2]]=1 }
    END {
      for(m in o) print "options " m o[m]
      for(m in b) print "blacklist " m
    }' >> /etc/modprobe.d/gbos.conf

  cp /etc/modprobe.d/gbos.conf /etc/modprobe.conf 2>/dev/null
  log "hwdetect: configured modprobe options from MODOPTS"
}

# Module names whose "alias dmi*" pattern matches this machine's DMI modalias. Busybox modprobe cuts both the
# modalias and the alias pattern at the first ".", so "dmi:bvnDellInc.:..." never matched and DMI-only drivers
# (dell-laptop, dell-pc, samsung-laptop) never loaded (Latitude 7320, boot 47). Matched here as a glob instead.
gbos_dmi_modules() {
  _dmi=$(cat ${GBOS_SYSFS_ROOT:-/sys}/class/dmi/id/modalias 2>/dev/null)
  [ -n "$_dmi" ] || return 0
  awk -v s="$_dmi" '
    $1 == "alias" && substr($2, 1, 3) == "dmi" {
      p = ""
      for (i = 1; i <= length($2); i++) {
        c = substr($2, i, 1)
        if (c == "*") p = p ".*"; else if (c ~ /[A-Za-z0-9:_ -]/) p = p c; else p = p "[" c "]"
      }
      if (s ~ ("^" p "$")) print $3
    }' ${GBOS_MODALIAS:-/lib/modules/$(uname -r)/modules.alias} 2>/dev/null | sort -u
}

# --- long modaliases (tested by tools/test_power.sh) ---
# Busybox modprobe also cuts every other modalias and alias pattern to 55 characters (MODULE_NAME_LEN - 1) before matching. The
# CPU modalias is ~900 characters of feature numbers, so only aliases that stop at family/model matched (intel_rapl_common,
# intel_pmc_core) and x86_pkg_temp_thermal (feature 01C6, the CPU package temperature) never loaded (Latitude 7320 boot 51; ported
# from itakosu55/gbos-x86-dynabook cba560b). Match the whole string here, as udev/kmod do. DMI is left to gbos_dmi_modules above.
# stdin: modaliases, one per line; prints the matching module names. MODALIASES_FILE= is only for tests.
gbos_long_modaliases() {
  _lm_al=${MODALIASES_FILE:-${GBOS_MODALIAS:-/lib/modules/$(uname -r)/modules.alias}}
  grep -v '^dmi:' | awk 'length($0) > 55 || index($0, ".")' | while read -r _lm_ma; do
    grep "^alias ${_lm_ma%%:*}" "$_lm_al" 2>/dev/null | while read -r _lm_x _lm_pat _lm_mod; do
      case "$_lm_ma" in $_lm_pat) echo "$_lm_mod";; esac
    done
  done | sort -u
}
# --- end long modaliases ---

# One coldplug pass: all modaliases, de-duplicated, to a single modprobe (it reads modules.alias once), then the modules only a
# match on the whole of a long modalias finds, by name (-b: the MODOPTS blacklist still applies).
gbos_coldplug_pass() {
  gbos_load_tps68470_children || return 1
  # SoundWire peripherals have no `modalias` file until a driver is bound (drivers/soundwire/bus_type.c puts it in the *driver's*
  # dev_groups), so an unbound codec is invisible to the find; its uevent carries MODALIAS= (sdw_slave_uevent). Lenovo Yoga Slim 7
  # 14ILL10 (83JX): the cs42l43 (sdw:m01FAp4243) stayed unbound and there was no sound card.
  _cp_ma=$({ find /sys/devices -name modalias 2>/dev/null | xargs cat 2>/dev/null
    cat /sys/bus/soundwire/devices/*/uevent 2>/dev/null | sed -n 's/^MODALIAS=//p'; } | sort -u)
  { echo "$_cp_ma" | grep -v '^dmi:'; gbos_dmi_modules; } \
    | sort -u | xargs modprobe -a -q 2>/dev/null
  GBOS_LONG_MODS=$(echo "$_cp_ma" | gbos_long_modaliases)
  if [ -n "$GBOS_LONG_MODS" ]; then modprobe -a -q -b $GBOS_LONG_MODS 2>/dev/null; fi
  gbos_load_ipu6_isys
  gbos_load_ipu7_usbio
  gbos_load_t2bce
}

# After a pass that loaded drivers: wait until their new devices stop appearing (the modalias count is unchanged for two 0.2 s
# polls), at most 1 s. Was a fixed 1 s per pass (~3 s of the Latitude 7320's 4 passes); a device that shows up later is still
# caught by the next pass and by gbos_wait_devices.
gbos_settle_devices() {
  _sd_last=$(find ${GBOS_SYSFS_DEVICES:-/sys/devices} -name modalias 2>/dev/null | wc -l); _sd_same=0; _sd_t=0
  while [ $_sd_t -lt ${GBOS_SETTLE_POLLS:-5} ]; do
    sleep ${GBOS_SETTLE_STEP:-0.2}; _sd_t=$((_sd_t+1))
    _sd_n=$(find ${GBOS_SYSFS_DEVICES:-/sys/devices} -name modalias 2>/dev/null | wc -l)
    if [ "$_sd_n" = "$_sd_last" ]; then _sd_same=$((_sd_same+1)); [ $_sd_same -ge 2 ] && return 0; else _sd_same=0; _sd_last=$_sd_n; fi
  done
}

# r8169 needs its PHY driver (realtek.ko, always built with it) loaded before it probes. It asks for it with
# MODULE_SOFTDEP("pre: realtek"), which busybox modprobe ignores, and phylib's request_module() for the PHY id does nothing
# here (as for iwlmvm above). Without it: "no dedicated PHY driver found for PHY ID 0x001cc800, maybe realtek.ko needs to be
# added to initramfs?", probe error -49, no Ethernet (issue 61: Dell OptiPlex 3020, RTL8111/8168). Before the first coldplug pass.
gbos_preload_phy() {
  for d in /sys/bus/pci/devices/*; do
    [ "$(cat $d/vendor 2>/dev/null)" = 0x10ec ] || continue
    case "$(cat $d/class 2>/dev/null)" in
      0x0200*) grep -q '^realtek ' /proc/modules && return 0
               modprobe -q realtek && log "hwdetect: loaded realtek (PHY driver for r8169, Realtek Ethernet ${d##*/})" \
                 || log "hwdetect: modprobe realtek FAILED (r8169 will find no PHY driver)"
               return 0 ;;
    esac
  done
}

# Qualcomm ath11k_pci/ath12k (e.g. QCA6390 on Dell XPS 13 9310, WCN6855, WCN7850) need QRTR (AF_QIPCRTR, net-pf-42)
# and the MHI QRTR transport (qrtr_mhi, mhi:IPCR) before probing, plus michael_mic (crypto-michael_mic) for per-peer
# RX defrag setup when adding an AP STA. request_module() is disabled in this kernel
# (CONFIG_STATIC_USERMODEHELPER_PATH=""), and MHI devices expose MODALIAS only in uevent (no sysfs modalias file),
# so coldplug never loads these modules on its own (QMI init fails -517 / STA insert fails -2).
gbos_preload_qcom_wifi() {
  _sys=${GBOS_SYSFS_ROOT:-/sys}
  _pm=${GBOS_PROC_MODULES:-/proc/modules}
  for _d in "$_sys"/bus/pci/devices/*; do
    [ "$(cat "$_d/vendor" 2>/dev/null)" = 0x17cb ] || continue
    case "$(cat "$_d/class" 2>/dev/null)" in
      0x0280*)
        for _m in qrtr qrtr_mhi michael_mic; do
          grep -q "^$_m " "$_pm" 2>/dev/null && continue
          modprobe -q "$_m" && log "hwdetect: loaded $_m (Qualcomm Wi-Fi QMI/MHI/crypto support for ${_d##*/})" \
            || log "hwdetect: modprobe $_m FAILED (Qualcomm Wi-Fi ${_d##*/} init/connect may fail)"
        done
        return 0 ;;
    esac
  done
}

# Broadcom brcmfmac (Apple T2 Macs: PCI 14e4:*, e.g. BCM4355 on MacBookAir8,1) calls request_module("brcmfmac-wcc")
# for its firmware vendor module, which silently fails in this kernel (CONFIG_STATIC_USERMODEHELPER_PATH="").
# Preload brcmfmac-{wcc,bca,cyw} before coldplug loads brcmfmac.
gbos_preload_brcm_wifi() {
  _sys=${GBOS_SYSFS_ROOT:-/sys}
  _pm=${GBOS_PROC_MODULES:-/proc/modules}
  for _d in "$_sys"/bus/pci/devices/*; do
    [ "$(cat "$_d/vendor" 2>/dev/null)" = 0x14e4 ] || continue
    case "$(cat "$_d/class" 2>/dev/null)" in
      0x0280*)
        for _m in brcmfmac-wcc brcmfmac-bca brcmfmac-cyw; do
          _u=$(echo "$_m" | tr '-' '_')
          grep -q "^${_u} " "$_pm" 2>/dev/null && continue
          modprobe -q "$_m" && log "hwdetect: loaded $_m (Broadcom Wi-Fi fwvid module for ${_d##*/})" || true
        done
        return 0 ;;
    esac
  done
}

# Preload generic USB CDC Ethernet/NCM/RNDIS class drivers before switch_root so USB cellular dongles, USB Ethernet
# adapters, or phone tethering plugged in (or mode-switched) after Android starts can bind without /lib/modules.
gbos_preload_usb_net() {
  _pm=${GBOS_PROC_MODULES:-/proc/modules}
  for _m in cdc_ether cdc_ncm rndis_host; do
    grep -q "^$_m " "$_pm" 2>/dev/null && continue
    modprobe -q "$_m" && log "hwdetect: loaded $_m (USB network hotplug support)" || true
  done
}

# Driver list cache: the coldplug passes exist because drivers create devices that need further drivers (pass 2-4 on the
# Latitude 7320: 112 -> 122 -> 123 -> 132 modules, ~4 s of settles and sysfs scans). The modules this machine ended up with
# last boot are written to $G/logs/module-cache.txt (load order) and loaded in one modprobe before pass 1; the passes still
# run, so anything new (a dock, a changed MODOPTS) is found as before and the next boot's list includes it. The list is used
# only for the same kernel build, module tree and machine (its first line). MODULE_CACHE=0 in gbos.cfg turns it off.
gbos_modcache_key() {
  _mk_dmi=${GBOS_DMI_DIR:-/sys/class/dmi/id}
  echo "gbos-module-cache v1 $(uname -r) $(uname -v | tr ' ' _) $(md5sum < ${GBOS_MODDEP:-/lib/modules/$(uname -r)/modules.dep} | cut -c1-32) $(cat $_mk_dmi/sys_vendor $_mk_dmi/product_name $_mk_dmi/product_sku 2>/dev/null | tr ' \n' '_:')"
}
gbos_modcache_load() {
  GBOS_MODCACHE=${GBOS_MODCACHE:-$G/logs/module-cache.txt}
  [ "${MODULE_CACHE:-1}" = 0 ] && { log "hwdetect: driver list cache off (MODULE_CACHE=0)"; return 0; }
  [ -f "$GBOS_MODCACHE" ] || return 0
  [ "$(head -1 "$GBOS_MODCACHE")" = "$(gbos_modcache_key)" ] || { log "hwdetect: driver list cache is for another kernel/machine, not used"; return 0; }
  _mc_n=$(tail -n +2 "$GBOS_MODCACHE" | grep -c .)
  modprobe -a -q -b $(tail -n +2 "$GBOS_MODCACHE") 2>/dev/null
  log "hwdetect: loaded the last boot's driver list ($_mc_n modules, now $(wc -l < ${GBOS_PROC_MODULES:-/proc/modules}) loaded)"
}
gbos_modcache_save() {
  GBOS_MODCACHE=${GBOS_MODCACHE:-$G/logs/module-cache.txt}
  [ "${MODULE_CACHE:-1}" = 0 ] && return 0
  _ms_new="$GBOS_MODCACHE.new"
  # /proc/modules lists the newest first: reversed, it is the load order (dependencies before their users).
  { gbos_modcache_key; awk '{print $1}' ${GBOS_PROC_MODULES:-/proc/modules} | sed -n '1!G;h;$p'; } > "$_ms_new" 2>/dev/null || { rm -f "$_ms_new"; return 0; }
  if cmp -s "$_ms_new" "$GBOS_MODCACHE"; then rm -f "$_ms_new"; else mv -f "$_ms_new" "$GBOS_MODCACHE" && log "hwdetect: driver list cache saved ($(($(wc -l < "$GBOS_MODCACHE") - 1)) modules)"; fi
}

gbos_coldplug() {
  [ -f ${GBOS_MODALIAS:-/lib/modules/$(uname -r)/modules.alias} ] || { log "hwdetect: no modules.alias, skipping coldplug"; return 1; }
  gbos_preload_phy
  gbos_preload_qcom_wifi
  gbos_preload_brcm_wifi
  # The PMIC children first, as in every pass (INT3472 must find them when the list loads it).
  gbos_load_tps68470_children && gbos_modcache_load
  # Not loaded by alias: ACPI video (brightness keys), battery already built in.
  p=1; before=$(wc -l < ${GBOS_PROC_MODULES:-/proc/modules})
  while [ $p -le 4 ]; do
    gbos_coldplug_pass || return 1
    # The 1 s settle is only for devices created by drivers this pass loaded. A pass that loaded nothing new has
    # nothing to wait for: the hook's second coldplug spent its whole 1.1 s here ("122 (was 122)", Latitude 7320).
    if [ "$(wc -l < ${GBOS_PROC_MODULES:-/proc/modules})" -ne $before ]; then gbos_settle_devices; fi
    gbos_load_opmodes; mdev -s 2>/dev/null
    now=$(wc -l < ${GBOS_PROC_MODULES:-/proc/modules})
    log "hwdetect: coldplug pass $p: $now modules loaded (was $before)"
    [ $now -eq $before ] && break
    before=$now; p=$((p+1))
  done
  # gbos_hwdetect chains gbos_coldplug && gbos_wait_devices: this function must return 0.
  if [ -n "${GBOS_LONG_MODS:-}" ]; then
    log "hwdetect: long modaliases matched: $(for m in $GBOS_LONG_MODS; do
      grep -q "^$m " /proc/modules && printf '%s ' "$m" || printf '%s(not loaded) ' "$m"; done)"
  fi
  return 0
}

# Marvell's mwifiex (88W8897: Surface Pro 4/5/6, Surface Book) names its station interface mlan0. Android's Wi-Fi stack only
# looks for wlan0 (wifi.interface), so on a Surface Pro 5 (1807, 2026-11-25) Wi-Fi switched itself off again right after being
# switched on, although the firmware was running ("WLAN FW is active"). Renamed while it is still down, before Android starts.
gbos_rename_wifi() {
  _net=${GBOS_NET:-/sys/class/net}   # not N: hook.sh's boot number
  [ -e $_net/wlan0 ] && return 0
  for _if in $(ls $_net 2>/dev/null | grep '^mlan'); do
    ip link set dev $_if down 2>/dev/null
    if ip link set dev $_if name wlan0; then log "hwdetect: Wi-Fi interface $_if renamed to wlan0 (Android looks for wlan0)"
    else log "hwdetect: renaming Wi-Fi interface $_if to wlan0 FAILED"; fi
    return 0
  done
}

# Give drivers time to finish probing and pull their firmware (Wi-Fi, Bluetooth, audio DSP).
# --- device wait (tested by tools/test_wait_devices.sh) ---
# Which device classes this machine really has, so gbos_wait_devices waits only for those. Until 2026-12-01 it waited until
# Wi-Fi, Bluetooth AND sound had all appeared: a machine without one of them, or whose Wi-Fi card failed to start, lost the full
# wait twice per boot (5 s in stage0, 15 s in hook.sh: 21 s on the Latitude 7320's NVMe boot-1, where iwlwifi's probe failed with
# -110 after Windows' Fast Startup had left the card in a bad state). Prints the needed classes ("wifi bt sound", any subset).
#   wifi   a PCI network controller of class 0x0280 that is bound to a driver, or not yet probed. A card whose probe failed (in dmesg)
#          is not waited for (gbos_wifi_recover may get it back first). USB Wi-Fi is not waited for.
#   bt     a USB interface of class e0/01/01 (Bluetooth HCI).
#   sound  a PCI audio device (class 0x0401 or 0x0403).
# GBOS_SYSFS_ROOT= and GBOS_DMESG_FILE= are only for tests.
gbos_dmesg() { if [ -n "${GBOS_DMESG_FILE:-}" ]; then cat "$GBOS_DMESG_FILE"; else dmesg 2>/dev/null; fi; }
# Number of failed probes of PCI device $1 in the kernel log.
gbos_probe_failures() {
  gbos_dmesg | grep -c -e "$1: probe with driver [^ ]* failed" -e "probe of $1 failed"
}
gbos_wait_needed() {
  _wn_sys=${GBOS_SYSFS_ROOT:-/sys}; _wn=
  for _wn_d in "$_wn_sys"/bus/pci/devices/*; do
    case "$(cat "$_wn_d/class" 2>/dev/null)" in
      0x0280*)
        if [ -e "$_wn_d/driver" ] || [ "$(gbos_probe_failures "${_wn_d##*/}")" = 0 ]; then
          case " $_wn " in *" wifi "*) ;; *) _wn="$_wn wifi";; esac
        fi;;
      0x0401*|0x0403*) case " $_wn " in *" sound "*) ;; *) _wn="$_wn sound";; esac;;
    esac
    if [ "$(cat "$_wn_d/vendor" 2>/dev/null):$(cat "$_wn_d/device" 2>/dev/null)" = "0x106b:0x1803" ]; then
      case " $_wn " in *" sound "*) ;; *) _wn="$_wn sound";; esac
    fi
  done
  for _wn_i in "$_wn_sys"/bus/usb/devices/*:*; do
    [ "$(cat "$_wn_i/bInterfaceClass" 2>/dev/null)$(cat "$_wn_i/bInterfaceSubClass" 2>/dev/null)$(cat "$_wn_i/bInterfaceProtocol" 2>/dev/null)" = e00101 ] \
      && { _wn="$_wn bt"; break; }
  done
  echo $_wn
}
# One recovery try per Wi-Fi card whose probe failed: a PCI function reset (when the device has one), then a new probe by any
# matching driver. Reported to work for some cards left in a bad state by another OS; not confirmed for every one, hence one try
# only, logged either way. The marker file keeps stage0's and hook.sh's waits from trying twice. GBOS_WIFI_RETRY_DIR= is for tests.
gbos_wifi_recover() {
  _wr_sys=${GBOS_SYSFS_ROOT:-/sys}; _wr_dir=${GBOS_WIFI_RETRY_DIR:-/tmp}
  for _wr_d in "$_wr_sys"/bus/pci/devices/*; do
    case "$(cat "$_wr_d/class" 2>/dev/null)" in 0x0280*) ;; *) continue;; esac
    _wr_a=${_wr_d##*/}
    [ -e "$_wr_d/driver" ] && continue
    [ "$(gbos_probe_failures "$_wr_a")" -gt 0 ] || continue
    [ -e "$_wr_dir/gbos-wifi-retried-$_wr_a" ] && continue
    : > "$_wr_dir/gbos-wifi-retried-$_wr_a"
    _wr_r=no
    [ -e "$_wr_d/reset" ] && echo 1 > "$_wr_d/reset" 2>/dev/null && _wr_r=yes
    sleep ${GBOS_WIFI_RESET_SETTLE:-1}
    echo "$_wr_a" > "$_wr_sys/bus/pci/drivers_probe" 2>/dev/null
    if [ -e "$_wr_d/driver" ]; then
      log "hwdetect: Wi-Fi $_wr_a: probe had failed; reset=$_wr_r and a new probe: driver bound now"
    else
      log "hwdetect: Wi-Fi $_wr_a: probe had failed; reset=$_wr_r and a new probe failed too: no Wi-Fi this boot, not waited for (after Windows, turn off its Fast Startup)"
    fi
  done
  return 0
}
# --- end device wait ---

gbos_wait_devices() {
  i=0
  gbos_wifi_recover
  _wd_need=$(gbos_wait_needed)
  log "hwdetect: waiting for: ${_wd_need:-nothing} (at most ${1:-15}s)"
  while [ $i -lt ${1:-15} ]; do
    gbos_rename_wifi
    w=$(ls /sys/class/net 2>/dev/null | grep -c '^wl')
    b=$(ls /sys/class/bluetooth 2>/dev/null | wc -l)
    s=$(grep -c '\[' /proc/asound/cards 2>/dev/null)
    # Done when every class this machine has (gbos_wait_needed) has shown up.
    [ "$w" -eq 0 ] && gbos_wifi_recover
    _wd_need=$(gbos_wait_needed)
    _wd_left=
    for _wd_c in $_wd_need; do
      case $_wd_c in
        wifi) [ "$w" -gt 0 ] || _wd_left="$_wd_left wifi";;
        bt) [ "$b" -gt 0 ] || _wd_left="$_wd_left bt";;
        sound) [ "$s" -gt 0 ] || _wd_left="$_wd_left sound";;
      esac
    done
    [ -z "$_wd_left" ] && break
    [ "$w" -eq 0 ] && grep -q '^iwlwifi ' /proc/modules && gbos_load_opmodes
    # Peripherals created by the drivers loaded above (SoundWire codecs, Surface Aggregator children) appear after the first
    # coldplug: another pass every 2 s while waiting.
    [ $((i % 2)) -eq 1 ] && gbos_coldplug_pass
    sleep 1; i=$((i+1))
  done
  gbos_rename_wifi
  log "hwdetect: devices after ${i}s: wifi=$(ls /sys/class/net 2>/dev/null | grep '^wl' | tr '\n' ' ') bt=$(ls /sys/class/bluetooth 2>/dev/null | tr '\n' ' ') sound=$(cat /proc/asound/cards 2>/dev/null | grep '\[' | tr -s ' ' | tr '\n' ';') backlight=$(ls /sys/class/backlight 2>/dev/null | tr '\n' ' ')"
}

# Thermal zones and cooling devices, so a device thermal config can be written from real data.
# Android's Pixel thermal HAL looks sensors up by zone type; Google's Lapis profile expects TSR0-TSR4,
# while e.g. the Latitude 7320's ACPI participants are TCPU, TSKN, TMEM, CHRG, AMBF, NGFF (Windows DTT).
gbos_report_thermal() {
  sys=${GBOS_SYSFS_ROOT:-/sys}
  echo "== thermal zones (zone type temp_mC policy; trips: type temp_mC)"
  for z in "$sys"/class/thermal/thermal_zone*; do
    [ -d "$z" ] || continue
    echo "${z##*/} $(cat "$z/type" 2>/dev/null) $(cat "$z/temp" 2>/dev/null || echo ?) $(cat "$z/policy" 2>/dev/null)"
    for t in "$z"/trip_point_*_type; do
      [ -f "$t" ] || continue
      n=${t%_type}
      echo "  ${n##*/}: $(cat "$t" 2>/dev/null) $(cat "${n}_temp" 2>/dev/null)"
    done
  done
  echo "== RAPL power limits before Android (zone constraint name power_uW window_us)"
  for z in "$sys"/class/powercap/intel-rapl*; do
    [ -d "$z" ] || continue
    for n in "$z"/constraint_*_name; do
      [ -f "$n" ] || continue
      c=${n%_name}
      echo "${z##*/} $(cat "$z/name" 2>/dev/null) ${c##*/}: $(cat "$n" 2>/dev/null) $(cat "${c}_power_limit_uw" 2>/dev/null) $(cat "${c}_time_window_us" 2>/dev/null)"
    done
  done
  echo "== cooling devices (device type cur/max)"
  for c in "$sys"/class/thermal/cooling_device*; do
    [ -d "$c" ] || continue
    echo "${c##*/} $(cat "$c/type" 2>/dev/null) $(cat "$c/cur_state" 2>/dev/null)/$(cat "$c/max_state" 2>/dev/null)"
  done
}

gbos_report_camera_bus_devices() {
  sys=${GBOS_SYSFS_ROOT:-/sys}
  echo "== camera platform devices"
  for d in "$sys"/bus/platform/devices/INT3472* "$sys"/bus/platform/devices/INT3482* "$sys"/bus/platform/devices/tps68470-*; do
    [ -e "$d" ] && echo "${d##*/} modalias=$(cat "$d/modalias" 2>/dev/null) driver=$(readlink "$d/driver" 2>/dev/null | sed 's#.*/##')"
  done
  echo "== i2c devices"
  for d in "$sys"/bus/i2c/devices/[0-9]* "$sys"/bus/i2c/devices/i2c-*; do
    [ -e "$d" ] && echo "${d##*/} name=$(cat "$d/name" 2>/dev/null) modalias=$(cat "$d/modalias" 2>/dev/null) driver=$(readlink "$d/driver" 2>/dev/null | sed 's#.*/##')"
  done
  echo "== media devices"
  for m in "$sys"/bus/media/devices/media*; do
    [ -e "$m" ] && echo "${m##*/} model=$(cat "$m/model" 2>/dev/null) path=$(readlink -f "$m" 2>/dev/null)"
  done
  return 0
}

gbos_report_camera_media_graph() {
  sys=${GBOS_SYSFS_ROOT:-/sys}
  vendor=$(cat "$sys/class/dmi/id/sys_vendor" 2>/dev/null)
  product=$(cat "$sys/class/dmi/id/product_name" 2>/dev/null)
  if [ "$vendor" != "Dell Inc." ] || [ "$product" != "Latitude 7320 Detachable" ]; then
    echo "== media topology capture (not Latitude 7320 Detachable; skipped)"
    return 0
  fi
  helper=${GBOS_CAMERA_MEDIA_GRAPH_BIN:-/postinstall/gbos/installer/bin/camera-media-graph}
  node=${GBOS_CAMERA_MEDIA_NODE:-/dev/media0}
  echo "== read-only media topology $node"
  if [ ! -x "$helper" ]; then
    echo "ERROR: media topology helper is missing or not executable: $helper"
    return 1
  fi
  if [ ! -e "$node" ]; then
    echo "ERROR: media device is missing: $node"
    return 1
  fi
  if "$helper" "$node"; then
    return 0
  else
    rc=$?
    echo "ERROR: media topology helper failed with status $rc"
    return "$rc"
  fi
}

gbos_report_camera_acpi_state() {
  sys=$1
  id=$2
  d="$sys/bus/acpi/devices/$id"
  echo "== ACPI device power state $id"
  if [ ! -e "$d" ]; then
    echo "(ACPI device unavailable)"
    return 0
  fi
  for f in path status modalias power_state power/runtime_status power/control power/wakeup; do
    [ -r "$d/$f" ] || continue
    case "$f" in
      power/runtime_status) key=runtime_status ;;
      power/control) key=power_control ;;
      power/wakeup) key=power_wakeup ;;
      *) key=$f ;;
    esac
    echo "acpi_$key=$(cat "$d/$f" 2>/dev/null)"
  done
  if [ -L "$d/physical_node" ]; then
    echo "acpi_physical_node=$(readlink "$d/physical_node")"
  fi
  acpi_supplier_found=0
  for link in "$d"/supplier:*; do
    [ -L "$link" ] || continue
    acpi_supplier_found=1
    echo "acpi_${link##*/}=$(readlink "$link")"
  done
  [ "$acpi_supplier_found" = 1 ] || echo "acpi_supplier_links=(none)"
  return 0
}

gbos_report_camera_probe_state() {
  sys=${GBOS_SYSFS_ROOT:-/sys}
  echo "== camera probe state"
  found=0
  for d in "$sys"/bus/i2c/devices/i2c-OVTI5678:* "$sys"/bus/i2c/devices/i2c-OVTI8856:*; do
    [ -e "$d" ] || continue
    found=1
    echo "${d##*/} driver=$(readlink "$d/driver" 2>/dev/null | sed 's#.*/##')"
    for f in modalias uevent power/runtime_status power/control; do
      if [ -r "$d/$f" ]; then
        echo "-- $f"
        cat "$d/$f"
      fi
    done
    if [ -r "$d/driver_override" ]; then
      echo "driver_override=$(cat "$d/driver_override")"
    fi
    for f in status modalias; do
      if [ -r "$d/firmware_node/$f" ]; then
        echo "firmware_node_$f=$(cat "$d/firmware_node/$f")"
      fi
    done
    if [ -L "$d/firmware_node/driver" ]; then
      echo "firmware_node_driver=$(readlink "$d/firmware_node/driver" | sed 's#.*/##')"
    fi
    for f in firmware_node physical_node; do
      for link in "$d"/$f; do
        [ -L "$link" ] && echo "${link##*/}=$(readlink "$link")"
      done
    done
    supplier_found=0
    for link in "$d"/supplier:*; do
      [ -L "$link" ] || continue
      supplier_found=1
      echo "${link##*/}=$(readlink "$link")"
    done
    [ "$supplier_found" = 1 ] || echo "supplier_links=(none)"
    case "${d##*/}" in
      i2c-OVTI8856:*)
        device_path=$(readlink -f "$d" 2>/dev/null)
        if [ -n "$device_path" ]; then
          echo "i2c_sysfs_path=$device_path"
          echo "i2c_parent_path=${device_path%/*}"
        fi
        gbos_report_camera_acpi_state "$sys" "${d##*/i2c-}"
        ;;
    esac
  done
  [ "$found" = 1 ] || echo "(no matching sensor I2C devices)"
  if [ -r "$sys/bus/i2c/drivers_autoprobe" ]; then
    echo "i2c drivers_autoprobe=$(cat "$sys/bus/i2c/drivers_autoprobe")"
  fi
  for d in "$sys"/bus/i2c/drivers/ov5675 "$sys"/bus/i2c/drivers/ov8856; do
    [ -d "$d" ] && echo "registered i2c driver=${d##*/}"
  done
  deferred="${GBOS_CAMERA_DEBUGFS:-$sys/kernel/debug}/devices_deferred"
  if [ -r "$deferred" ]; then
    echo "== camera-related deferred probes"
    if grep -iE 'OVTI5678|OVTI8856|INT3472|tps68470|ipu6' "$deferred"; then
      :
    else
      case $? in
        1) echo "(none reported)" ;;
        *) echo "ERROR: could not read deferred probes" ;;
      esac
    fi
  else
    echo "== deferred probes unavailable ($deferred)"
  fi
  return 0
}

gbos_report_camera_debug() (
  sys=${GBOS_SYSFS_ROOT:-/sys}
  if [ -r "$sys/kernel/debug/devices_deferred" ]; then
    gbos_report_camera_probe_state
    return
  fi
  tmp=$(mktemp -d "${GBOS_CAMERA_TMPDIR:-/dev}/gbos-camera-debug.XXXXXX") || {
    echo "ERROR: could not create temporary debugfs mount point"
    gbos_report_camera_probe_state
    return 1
  }
  mounted=0
  cleanup_camera_debug() {
    if [ "$mounted" = 1 ]; then
      umount "$tmp" || { echo "ERROR: could not unmount temporary camera debugfs at $tmp"; return 1; }
      mounted=0
    fi
    rmdir "$tmp" || { echo "ERROR: could not remove temporary camera debugfs directory $tmp"; return 1; }
  }
  trap 'cleanup_camera_debug' EXIT
  trap 'exit 1' HUP INT TERM
  if mount -t debugfs -o ro,nosuid,nodev,noexec debugfs "$tmp"; then
    mounted=1
    GBOS_CAMERA_DEBUGFS=$tmp gbos_report_camera_probe_state
  else
    echo "ERROR: could not mount temporary read-only debugfs"
    gbos_report_camera_probe_state
    exit 1
  fi
  cleanup_camera_debug || exit 1
  trap - EXIT
)

# Input devices and switches (tablet mode: which device reports SW_LID / SW_TABLET_MODE, the serio port atkbd is on,
# and what intel_hid resolved its tablet-switch mode to).
gbos_report_input() {
  sys=${GBOS_SYSFS_ROOT:-/sys}
  echo "== tablet switch: chassis_type=$(cat "$sys/class/dmi/id/chassis_type" 2>/dev/null)" \
       "intel_hid enable_sw_tablet_mode=$(cat "$sys/module/intel_hid/parameters/enable_sw_tablet_mode" 2>/dev/null || echo '(intel_hid not loaded)')" \
       "intel_vbtn=$(grep -q '^intel_vbtn ' "${GBOS_PROC_MODULES:-/proc/modules}" 2>/dev/null && echo loaded || echo 'not loaded')" \
       "intel_hid enable_5_button_array=$(cat "$sys/module/intel_hid/parameters/enable_5_button_array" 2>/dev/null || echo '-')"
  echo "modprobe.d: $(grep -h intel_hid /etc/modprobe.d/*.conf 2>/dev/null | tr '\n' ';')"
  echo "ACPI: $(ls "$sys/bus/acpi/devices" 2>/dev/null | grep -E '^(INTC1051|INTC1070|INTC1078|INT33D6|INT33D5|PNP0C0D|PNP0C60)' | tr '\n' ' ')"
  echo "== input capabilities (input name: ev sw)"
  for i in "$sys"/class/input/input*; do
    [ -e "$i/name" ] || continue
    echo "${i##*/} $(cat "$i/name" 2>/dev/null): ev=$(cat "$i/capabilities/ev" 2>/dev/null) sw=$(cat "$i/capabilities/sw" 2>/dev/null)"
  done
  echo "== serio ports (port description driver bind_mode)"
  for p in "$sys"/bus/serio/devices/serio*; do
    [ -e "$p" ] || continue
    echo "${p##*/} $(cat "$p/description" 2>/dev/null) driver=$(readlink "$p/driver" 2>/dev/null | sed 's#.*/##') bind_mode=$(cat "$p/bind_mode" 2>/dev/null)"
  done
  echo "== intel_hid / intel_vbtn dmesg"
  dmesg 2>/dev/null | grep -iE 'intel[-_]hid|intel[-_]vbtn|INTC10[57][018]|INT33D6|switch event|5 button|platform supports|Intel HID' | tail -n 20
  echo "== Surface Laptop keyboard support"
  _kmod=$(find "/lib/modules/$(uname -r)" -name 'surface_kbd.ko*' 2>/dev/null | head -n 1)
  echo "surface_kbd module=${_kmod:-missing} loaded=$(grep -q '^surface_kbd ' "${GBOS_PROC_MODULES:-/proc/modules}" 2>/dev/null && echo yes || echo no)"
  echo "surface_aggregator loaded=$(grep -q '^surface_aggregator ' "${GBOS_PROC_MODULES:-/proc/modules}" 2>/dev/null && echo yes || echo no)"
  for d in "$sys"/bus/acpi/devices/MSHW0096:00 "$sys"/bus/platform/devices/MSHW0096:00; do
    [ -e "$d" ] && echo "keyboard_transport ${d##*/}: modalias=$(cat "$d/modalias" 2>/dev/null) driver=$(readlink "$d/driver" 2>/dev/null | sed 's#.*/##')"
  done
  echo "== Marvell 88W8897 firmware"
  _fw="${G:-/gbos}/firmware/mrvl/pcie8897_uapsta.bin"
  [ -s "$_fw" ] && echo "present $_fw ($(wc -c < "$_fw") bytes)" || echo "missing $_fw"
  echo "== /proc/bus/input/devices"
  cat "${GBOS_INPUT_DEVICES:-/proc/bus/input/devices}" 2>&1
}

gbos_hw_report() {
  [ -n "$L" ] || return 0
  {
    echo "== kernel"; uname -a
    echo "== cpu"; grep -m1 'model name' /proc/cpuinfo; for f in avx avx2 fma bmi2 sha_ni gfni avx_vnni avx512f; do grep -m1 -qw $f /proc/cpuinfo && echo "$f yes" || echo "$f NO"; done
    echo "== dmi"; for f in sys_vendor product_name product_version bios_version board_name; do echo "$f=$(cat /sys/class/dmi/id/$f 2>/dev/null)"; done
    echo "== pci devices without a driver (slot class vendor:device modalias)"
    for d in /sys/bus/pci/devices/*; do
      [ -e "$d/driver" ] || echo "${d##*/} $(cat "$d/class") $(cat "$d/vendor"):$(cat "$d/device") modalias=$(cat "$d/modalias" 2>/dev/null)"
    done
    echo "== usb devices (vid:pid product)"
    for d in /sys/bus/usb/devices/[0-9]*-[0-9.]*; do
      [ -f $d/idVendor ] && echo "$(cat $d/idVendor):$(cat $d/idProduct) $(cat $d/product 2>/dev/null) drv=$(for i in $d:*; do readlink $i/driver 2>/dev/null; done | sed 's#.*/##' | sort -u | tr '\n' ',')"
    done
    echo "== input"; grep -E '^(N: Name|H: Handlers)' /proc/bus/input/devices
    echo "== iio devices"
    for d in /sys/bus/iio/devices/iio:device*; do
      [ -e "$d" ] || continue
      echo "${d##*/} name=$(cat "$d/name" 2>/dev/null) device=$(readlink -f "$d/device" 2>/dev/null) driver=$(readlink "$d/device/driver" 2>/dev/null | sed 's#.*/##')"
      for a in "$d"/in_accel_*_raw "$d"/in_accel_*_scale; do [ -e "$a" ] && echo "  ${a##*/}"; done
    done
    echo "== HID sensor platform devices"
    for d in /sys/bus/platform/devices/HID-SENSOR-*; do
      [ -e "$d" ] && echo "${d##*/} modalias=$(cat "$d/modalias" 2>/dev/null) driver=$(readlink "$d/driver" 2>/dev/null | sed 's#.*/##')"
    done
    gbos_report_camera_bus_devices
    gbos_report_camera_probe_state
    echo "== video devices (cameras)"
    for v in /sys/class/video4linux/*; do
      [ -e "$v" ] && echo "${v##*/} $(cat "$v/name" 2>/dev/null) driver=$(readlink "$v/device/driver" 2>/dev/null | sed 's#.*/##')"
    done
    echo "== net";   ls /sys/class/net
    echo "== bluetooth"; ls /sys/class/bluetooth 2>&1
    echo "== backlight"; for b in /sys/class/backlight/*; do [ -e $b ] && echo "$b max=$(cat $b/max_brightness) cur=$(cat $b/brightness)"; done
    gbos_report_thermal
    # DRM cards and the driver bound to each, then the driver's own dmesg (amdgpu: ip blocks, firmware, ring tests, "[drm] Display Core").
    echo "== gpu (drm card: driver)"; for c in /sys/class/drm/card[0-9]*; do case ${c##*/} in card*-*) continue;; esac; [ -e $c ] && echo "${c##*/}: $(readlink $c/device/driver 2>/dev/null | sed 's#.*/##') $(cat $c/device/vendor $c/device/device 2>/dev/null | tr '\n' ' ')"; done
    echo "== gpu dmesg"; dmesg | grep -iE 'amdgpu|\[drm|drm:|i915|simpledrm|xe 0000|\*ERROR\*' | head -n 100
    echo "== sound"; cat /proc/asound/cards 2>&1
    # Codec id + PCI subsystem id are what an HDA speaker/mic quirk is keyed on; the dmesg lines say why a card is missing
    # (no machine driver, DSP firmware or topology not found, codec probe errors).
    echo "== sound codecs"
    for c in /proc/asound/card*/codec#*; do [ -f "$c" ] && { echo "--- $c"; grep -E '^(Codec|Address|Vendor Id|Subsystem Id|Revision Id|Default PCM|Node 0x[0-9a-f]+ \[Pin Complex\]|  Pin Default)' "$c" | head -n 40; }; done
    # "Pin Default" above is the BIOS value read from the codec; overrides from HDA_PINS and kernel quirks are only here.
    echo "== HDA pin overrides (HDA_PINS=${HDA_PINS:-unset})"
    for c in /sys/class/sound/hwC*D*; do [ -e $c/user_pin_configs ] && echo "${c##*/} user: $(tr '\n' ' ' < $c/user_pin_configs) driver: $(tr '\n' ' ' < $c/driver_pin_configs)"; done
    # PCM numbers + jack input devices are what usb/audio/gen_config.sh maps the audio HAL config from; the speaker/DAC nodes show
    # whether a codec fixup connected the second speaker pin (0x14) to the same DAC as 0x17.
    echo "== sound pcm"; cat /proc/asound/pcm 2>&1
    echo "== sound inputs"; grep '^N: Name' /proc/bus/input/devices 2>&1 | grep -iE 'sof|hda|pch|headphone|mic|hdmi'
    echo "== sound speaker nodes"
    for c in /proc/asound/card*/codec#*; do [ -f "$c" ] && { echo "--- $c"; awk '/^Node 0x(02|03|14|17|21) /{print; p=1; next} /^Node /{p=0} p' "$c" | head -n 80; }; done
    echo "== sound dmesg"; dmesg | grep -iE 'sof|snd_|hdaudio|hda_|hdac|dmic|tplg|topology|skl_hda|dspcfg|audio|tas2[0-9]+|TAS2XXX' | head -n 80
    # modalias from uevent: the sysfs modalias file only exists once a driver is bound. A BIOS-declared peripheral that is not on the
    # board stays UNATTACHED (the rt711 next to the cs42l43 on the Yoga Slim 7 14ILL10).
    echo "== soundwire"; for d in /sys/bus/soundwire/devices/*; do [ -e $d ] && echo "${d##*/} modalias=$(sed -n 's/^MODALIAS=//p' $d/uevent 2>/dev/null) driver=$(readlink $d/driver 2>/dev/null | sed 's#.*/##') status=$(cat $d/status 2>/dev/null)"; done
    echo "== spi devices (cs42l43 sidecar amps)"; for d in /sys/bus/spi/devices/*; do [ -e $d ] && echo "${d##*/} modalias=$(cat $d/modalias 2>/dev/null) driver=$(readlink $d/driver 2>/dev/null | sed 's#.*/##')"; done
    echo "soundwire_intel sdw_link_skip_mask=$(cat /sys/module/soundwire_intel/parameters/sdw_link_skip_mask 2>/dev/null || echo '(no parameter)')"
    echo "== soundwire dmesg"; dmesg | grep -iE 'sdw|soundwire|rt1320|rt721|sdca|asoc|tplg|cs42l43|cs35l56|cs_dsp|wm_adsp' | grep -v find_sdca_function | tail -n 80
    echo "== rfkill"; for r in /sys/class/rfkill/*; do [ -e $r ] && echo "$(cat $r/name) $(cat $r/type) soft=$(cat $r/soft) hard=$(cat $r/hard)"; done
    echo "== missing firmware"; dmesg | grep -iE 'firmware.*(failed|not found|-2\))|Direct firmware load.*failed|failed to load.*(ucode|\.bin|\.sfi)' | sort -u
    echo "== MODOPTS"; echo "${MODOPTS:-(none)}"
    echo "== display (drm connectors: status, enabled, first modes)"
    for c in /sys/class/drm/card*-*; do
      [ -e $c/status ] && { echo "${c##*/} status=$(cat $c/status) enabled=$(cat $c/enabled 2>/dev/null)"; head -6 $c/modes 2>/dev/null | sed 's/^/    /'; }
    done
    for m in xe i915; do
      [ -d /sys/module/$m/parameters ] && { echo "== $m parameters"; for p in /sys/module/$m/parameters/*; do echo "${p##*/}=$(cat $p 2>/dev/null)"; done; }
    done
    echo "== driver messages (wifi, graphics, camera, sensors, audio, bluetooth; first 250)"
    dmesg | grep -iE 'iwlwifi|iwlmvm|iwlmld|ath11k|ath12k|brcmfmac|t2bce|applesmc|magicmouse|hid-apple|qrtr|mhi|usbnet|cdc_ether|cdc_ncm|rndis|qmi_wwan|\bxe [0-9a-f:.]+|\[drm|ipu[0-9]|intel-ipu|ivsc|camera|hid[_-]sensor|intel_ish|ishtp|iio|sof-audio|snd_sof|sof-firmware|soundwire|cs42l43|Bluetooth: hci|btintel|No config found|unsupported' | head -250
    gbos_report_input
    echo "== lsmod"; lsmod
  } > $L/hwdetect.txt 2>&1
  log "hwdetect: report written (hwdetect.txt)"
}

# HDA_PINS in gbos.cfg: override HD-audio pin defaults, as hdajackretask or a kernel HDA_FIXUP_PINS quirk does on Linux (issue 56).
# Entries are "[hwCxDy:]NID=CONFIG", space separated, e.g. HDA_PINS="0x14=0x411111f0 0x1b=0x90170110" (0x14 unused, 0x1b internal
# speaker). Without a hwCxDy: prefix an entry applies to every codec that is not an HDMI/DP one (Intel, AMD, NVIDIA vendor ids).
# The pins go to the codec's user_pin_configs and the codec is re-probed ("reconfig"), which only works while nothing has the card
# open: stage0, before Android's audio HAL starts. Needs CONFIG_SND_HDA_RECONFIG + CONFIG_SND_HDA_HWDEP (kernel/configure_whl.py).
# Tests: GBOS_HDA_SYS replaces /sys/class/sound, GBOS_HDA_STATE the marker directory; gbos_hda_write is the only sysfs write.
gbos_hda_write() { echo "$2" > "$1"; }
gbos_hda_entry_ok() { # NID=CONFIG, both numbers (CONFIG as 0x + 1-8 hex digits)
  _hn=${1%%=*}; _hc=${1#*=}
  [ "$_hn" != "$1" ] && [ -n "$_hn" ] || return 1
  case "$_hn" in *[!0-9a-fA-Fx]*) return 1 ;; esac
  case "$_hc" in 0x?*) ;; *) return 1 ;; esac
  case "${_hc#0x}" in *[!0-9a-fA-F]*|?????????*) return 1 ;; esac
}
gbos_hda_pins() {
  [ -n "$HDA_PINS" ] || return 0
  _hs=${GBOS_HDA_SYS:-/sys/class/sound}; _hm=${GBOS_HDA_STATE:-/dev}
  # The card probes asynchronously (SOF loads its DSP firmware first): wait up to 10 s for a codec node.
  _i=0; while [ $_i -lt 10 ] && ! ls -d $_hs/hwC*D* >/dev/null 2>&1; do sleep 1; _i=$((_i+1)); done
  ls -d $_hs/hwC*D* >/dev/null 2>&1 || { log "hwdetect: HDA_PINS set, but no HD-audio codec (hwC*D*) appeared"; return 0; }
  for _c in $_hs/hwC*D*; do
    _cn=${_c##*/}; _v=$(cat $_c/vendor_id 2>/dev/null); _n=0
    [ -e $_c/user_pin_configs ] || { log "hwdetect: HDA_PINS: $_cn has no user_pin_configs (kernel without SND_HDA_RECONFIG)"; continue; }
    # hwdetect runs twice per boot (stage0, then hook.sh): once is enough.
    [ "$(cat $_hm/.gbos_hda_pins.$_cn 2>/dev/null)" = "$HDA_PINS" ] && continue
    for _e in $HDA_PINS; do
      case "$_e" in
        hw*:*) [ "${_e%%:*}" = "$_cn" ] || continue; _e=${_e#*:} ;;
        *) case "$_v" in 0x8086*|0x1002*|0x10de*) continue ;; esac ;;
      esac
      gbos_hda_entry_ok "$_e" || { log "hwdetect: HDA_PINS: ignored '$_e' (want NID=CONFIG, e.g. 0x1b=0x90170110)"; continue; }
      if gbos_hda_write $_c/user_pin_configs "${_e%%=*} ${_e#*=}"; then _n=$((_n+1))
      else log "hwdetect: HDA_PINS: $_cn rejected pin ${_e%%=*} ${_e#*=}"; fi
    done
    [ $_n -gt 0 ] || continue
    if gbos_hda_write $_c/reconfig 1; then
      log "hwdetect: HDA_PINS: $_cn ($_v) reconfigured with $_n pin(s): $(tr '\n' ' ' < $_c/user_pin_configs 2>/dev/null)"
      echo "$HDA_PINS" > $_hm/.gbos_hda_pins.$_cn 2>/dev/null
    else log "hwdetect: HDA_PINS: $_cn reconfig FAILED (codec in use?)"; fi
  done
}

# Whole thing; $1 = seconds to wait for devices (default 15).
gbos_hwdetect() {
  [ -f $G/gbos.cfg ] && [ "$HWDETECT" = 0 ] && { log "hwdetect: disabled (HWDETECT=0)"; return 0; }
  [ -d $G/firmware ] && echo -n $G/firmware > $GBOS_FWPATH
  if gbos_modules_mount && gbos_modopts; then
    gbos_synaptics_intertouch
    gbos_load_soundwire_codecs "before coldplug"
    if gbos_coldplug; then gbos_preload_usb_net; gbos_wait_devices ${1:-15}; gbos_modcache_save; fi
  fi
  # The brightness keys/backlight need acpi_video when the panel has no native backlight.
  [ -d /sys/class/backlight ] && [ -z "$(ls /sys/class/backlight 2>/dev/null)" ] && modprobe -q video 2>/dev/null
  gbos_hda_pins
  # stage0 runs this, then hook.sh again in the same shell. The report takes ~1 s (NVMe boot 30: 10.04 -> 10.98 s and again 11.80 ->
  # 12.80 s), so the second call rewrites it only when the set of loaded modules changed since the first.
  _hwm=$(cut -d' ' -f1 ${GBOS_PROC_MODULES:-/proc/modules} 2>/dev/null | sort | md5sum | cut -c1-32)
  if [ -n "${GBOS_HW_REPORTED:-}" ] && [ "$_hwm" = "$GBOS_HW_REPORTED" ]; then
    log "hwdetect: report kept (no driver loaded since it was written)"
  else
    gbos_hw_report; GBOS_HW_REPORTED=$_hwm
  fi
}
