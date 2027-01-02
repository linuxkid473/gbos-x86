#!/system/bin/sh
# Surface Pro 9 defaults:
# - Every boot: allow 120 Hz / 60 Hz ARR group switching (allowGroupSwitching=true)
#   and re-apply SSAM IIO sensor throttling after the sensor HAL starts.
# - First boot only: Circle to Search, peak refresh rate, rotation QS tile, and
#   optional com.surface.app WRITE_SETTINGS grant when the APK is installed.
STAMP=/data/local/tmp/.gbos-sp9-defaults-v2

# Wait up to 120 s for user 10 (HSUM desktop user) to start
_i=0
while [ $_i -lt 60 ]; do
  _cu=$(am get-current-user 2>/dev/null | tr -d ' \r\n')
  if [ "$_cu" = 10 ]; then
    break
  fi
  sleep 2
  _i=$((_i + 1))
done
[ "$_cu" = 10 ] || exit 0
sleep 3

# allowGroupSwitching resets to 1 on reboot, so re-apply on every boot
cmd display set-match-content-frame-rate-pref 2 2>/dev/null
# Optional integration with als-fix.sh (from the power/s2idle PR): throttle IIO sensors reset to 200 Hz by the sensor HAL
[ -x /postinstall/gbos/surface/als-fix.sh ] && /system/bin/sh /postinstall/gbos/surface/als-fix.sh 2>/dev/null

[ -f "$STAMP" ] && exit 0

settings --user 10 put secure assist_structure_enabled 1 2>/dev/null
settings --user 10 put secure assist_screenshot_enabled 1 2>/dev/null
settings --user 10 put secure assist_touch_gesture_enabled 1 2>/dev/null
settings --user 10 put secure search_press_hold_nav_handle_enabled 1 2>/dev/null
settings --user 10 put secure search_long_press_home_enabled 1 2>/dev/null
settings --user 10 put system peak_refresh_rate 120.0 2>/dev/null
if pm path --user 10 com.surface.app >/dev/null 2>&1; then
  appops set --user 10 com.surface.app WRITE_SETTINGS allow 2>/dev/null
fi
if pm path --user 0 com.surface.app >/dev/null 2>&1; then
  appops set --user 0 com.surface.app WRITE_SETTINGS allow 2>/dev/null
fi
_tiles=$(settings --user 10 get secure sysui_qs_tiles 2>/dev/null | tr -d '\r')
case "$_tiles" in
  *rotation*) ;;
  ""|null) settings --user 10 put secure sysui_qs_tiles rotation 2>/dev/null ;;
  *) settings --user 10 put secure sysui_qs_tiles "${_tiles},rotation" 2>/dev/null ;;
esac
touch "$STAMP" 2>/dev/null
exit 0
