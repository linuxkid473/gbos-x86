#!/system/bin/sh
# iptsd-run.sh N: IPTS touch input on Surfaces. Started by the gbos_iptsd service of hook.sh.
#   Surface Laptop 7 (Intel): the touchpad is an IPTS HID device (045E:0C9F, behind the quickspi bus). The kernel's hid-multitouch
#     gets a plain pointer from it, but no multitouch, palm rejection or physical click.
#   Surface Laptop 1 (2017): the built-in touchscreen is exposed by IPTS as HID_ID=00001B96:00000979 (EDS v1).
#     EDS v1 does not report screen dimensions, so iptsd needs the per-device width/height in iptsd-surface-laptop-1.conf.
#     The profile follows IPTSD's upstream Surface Laptop 1+2 preset for 1B96:0979 (no X/Y inversion); verify edge calibration.
#   Surface Pro 5 (2017): the touchscreen and pen are an IPTS device of the ipts driver (kernel/surface/apply.sh). Without iptsd the
#     screen does not react to touch at all. This driver registers it as 045E:001F (hidraw HID_ID=0000:0000045E:0000001F, seen on an
#     SP5 on 2026-11-24); iptsd's own preset still names the older N-trig id 1B96:001F, which is kept as a second entry.
#   Surface Pro 6 (1796): as the Surface Pro 5 (045E:001F, seen 2026-12-02); 045E:0020 / 1B96:0020 are its variants in iptsd's presets.
#   Surface Laptop 3 (Intel, Ice Lake): touchscreen and pen, the same ipts driver (needs the mei_me id 0x34E4 from apply.sh), as
#     045E:0984 (seen 2026-11-27). Its IPTS (EDS v2) reports the screen size itself, so its config file has no settings.
#   Surface Pro 9 (Intel, Alder Lake): touchscreen and pen on the Intel Touch Host Controller, through the ithc driver
#     (kernel/surface/apply.sh), as 045E:0C52 (HID_ID=0001:0000045E:00000C52, seen 2026-12-03, issue 103). It runs with the shared
#     iptsd.conf, the config it was tested with.
#   Surface Pro 8 (Intel, Tiger Lake): the same THC/ithc path (8086:a0d0 at 00:10.6, confirmed from Windows in issue 103). Its touch
#     id 045E:0C37 is confirmed on hardware (i7-1185G7, 2026-12-14). It uses iptsd-surface-pro-8.conf (palm/stylus rejection,
#     tuned [Contacts]).
# iptsd (static build of a fork, surface/iptsd) reads the raw frames from the hidraw node and creates multitouch (and pen) uinput
# devices. Each known device has its own iptsd config in surface/ (DEVICES below). Log: logs/boot-N/iptsd.txt.
# Exits at once without surface/iptsd on the stick, and after WAIT seconds (default 120) when no such hidraw node ever appears (every
# other laptop), so the service costs nothing there. Once the device was seen, iptsd is restarted when it dies.
# GBOS_G, GBOS_SYS, GBOS_DEV, GBOS_WAIT, GBOS_SLEEP, GBOS_ONCE exist for tools/test_iptsd_run.sh.
N=$1
G=${GBOS_G:-/postinstall/gbos}
S=$G/surface
SYS=${GBOS_SYS:-/sys}
DEVDIR=${GBOS_DEV:-/dev}
WAIT=${GBOS_WAIT:-120}
STEP=${GBOS_SLEEP:-3}
L=$G/logs/boot-$N
LOG=$L/iptsd.txt
# vendor:product as in the uevent's HID_ID, iptsd-check-device --type, iptsd config file in surface/
DEVICES="0000045E:00000C9F,touchpad,iptsd.conf 0000045E:0000001F,touchscreen,iptsd-surface-pro-5.conf
         00001B96:0000001F,touchscreen,iptsd-surface-pro-5.conf
         0000045E:00000020,touchscreen,iptsd-surface-pro-5.conf 00001B96:00000020,touchscreen,iptsd-surface-pro-5.conf
         00001B96:00000979,touchscreen,iptsd-surface-laptop-1.conf
         0000045E:00000984,touchscreen,iptsd-surface-laptop-3.conf
         0000045E:00000C52,touchscreen,iptsd.conf
         0000045E:00000C37,touchscreen,iptsd-surface-pro-8.conf"
[ -x $S/iptsd ] && [ -x $S/iptsd-check-device ] || exit 0
if [ -f $S/Vendor_045e_Product_0c9f.idc ] && [ ! -f /data/system/devices/idc/Vendor_045e_Product_0c9f.idc ]; then
  mkdir -p /data/system/devices/idc 2>/dev/null
  cp $S/Vendor_045e_Product_0c9f.idc /data/system/devices/idc/ 2>/dev/null
  chmod 0644 /data/system/devices/idc/Vendor_045e_Product_0c9f.idc 2>/dev/null
fi
# match UEVENT: prints "type,config" of the first DEVICES entry whose vendor:product the uevent's HID_ID has
match() {
  for e in $DEVICES; do
    grep -qiE "HID_ID=[0-9A-Fa-f]+:${e%%,*}\$" $1 && { echo "${e#*,}"; return 0; }
  done
  # Other Intel THC (ithc) touchscreens not listed above: match by HID_PHYS=.../ithc or HID_NAME, with the shared config.
  if grep -qiE '^HID_PHYS=.*/ithc$|^HID_NAME=Intel Touch Host Controller$' "$1"; then
    echo "touchscreen,iptsd.conf"
    return 0
  fi
  return 1
}
echo "$(date +%T) iptsd-run started" >> $LOG
( sleep 25; echo "== input devices (25 s after start)"; cat /proc/bus/input/devices ) >> $LOG 2>&1 &
seen=0; waited=0; refused=; validated_id=
while true; do
  dev=
  for d in $SYS/class/hidraw/hidraw*; do
    [ -e $d/device/uevent ] || continue
    m=$(match $d/device/uevent) || continue
    type=${m%%,*}; conf=$S/${m#*,}
    cand=$DEVDIR/${d##*/}
    echo "$(date +%T) candidate $cand ($(grep HID_NAME $d/device/uevent), $type)" >> $LOG
    # The check needs the config too: iptsd-check-device builds the same application as iptsd, and that throws InvalidScreenSize
    # when neither the device's metadata report nor a config gives the screen size. The SP5's IPTS (EDS v1) has no metadata, so
    # without IPTSD_CONFIG_FILE every check failed and iptsd never started (SP5 1807, 2026-11-25: 100 s of "candidate", then
    # "giving up"). Its output (why it refused) is logged once per node.
    _cand_id=$(grep -E '^HID_ID=|^HID_PHYS=' "$d/device/uevent" 2>/dev/null | tr '\n' '|')
    if [ -n "$validated_id" ] && [ "$_cand_id" = "$validated_id" ]; then
      dev=$cand; break
    fi
    if out=$(IPTSD_CONFIG_FILE=$conf $S/iptsd-check-device --type $type $cand 2>&1); then validated_id=$_cand_id; dev=$cand; break; fi
    case " $refused " in *" $cand "*) ;; *) echo "$out" >> $LOG; refused="$refused $cand";; esac
  done
  if [ -z "$dev" ]; then
    [ $waited = 0 ] && echo "$(date +%T) waiting for an IPTS hidraw" >> $LOG
    if [ $seen = 0 ] && [ $waited -ge $WAIT ]; then
      if [ -n "$refused" ]; then echo "$(date +%T) giving up: iptsd-check-device refused$refused" >> $LOG
      else echo "$(date +%T) no IPTS device on this machine, giving up" >> $LOG; fi
      exit 0
    fi
    [ -n "$GBOS_ONCE" ] && exit 1
    if [ "$seen" = 1 ]; then
      sleep 0.2 2>/dev/null || sleep 1
    else
      sleep $STEP; waited=$((waited + STEP))
    fi
    continue
  fi
  seen=1
  # Ensure Android treats an ithc touchscreen as an internal orientation-aware direct touchscreen
  if [ "$type" = touchscreen ] && [ -e "$SYS/class/hidraw/${dev##*/}/device/uevent" ]; then
    _hid_id=$(sed -n 's/^HID_ID=//p' "$SYS/class/hidraw/${dev##*/}/device/uevent" | head -1)
    _vid=$(echo "$_hid_id" | awk -F: '{print tolower(substr($2, length($2)-3))}')
    _pid=$(echo "$_hid_id" | awk -F: '{print tolower(substr($3, length($3)-3))}')
    if [ -n "$_vid" ] && [ -n "$_pid" ]; then
      _idc="/data/system/devices/idc/Vendor_${_vid}_Product_${_pid}.idc"
      if [ ! -f "$_idc" ] && [ -d /data/system ]; then
        mkdir -p /data/system/devices/idc 2>/dev/null || true
        if [ -d /data/system/devices/idc ]; then
          printf 'device.internal = 1\ntouch.deviceType = touchScreen\ntouch.orientationAware = 1\n' > "$_idc" 2>/dev/null
          chmod 0644 "$_idc" 2>/dev/null
          echo "$(date +%T) created touchscreen IDC $_idc" >> $LOG
        fi
      fi
    fi
  fi
  export IPTSD_CONFIG_FILE=$conf
  echo "$(date +%T) running iptsd on $dev ($type, config $IPTSD_CONFIG_FILE)" >> $LOG
  $S/iptsd $dev >> $LOG 2>&1
  rc=$?
  echo "$(date +%T) iptsd exited rc=$rc" >> $LOG
  [ -n "$GBOS_ONCE" ] && exit 0
  sleep 0.2 2>/dev/null || sleep 1
done
