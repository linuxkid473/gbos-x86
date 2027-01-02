#!/system/bin/sh
# Surface Pro 9 デフォルト設定
# - 毎起動: ARR で 120Hz/60Hz グループ切替を許可（allowGroupSwitching=true）
# - 初回のみ: かこって検索（Circle to Search）等の初期設定
STAMP=/data/local/tmp/.gbos-sp9-defaults-v2

# ユーザー 10 が起動するまで最大 120 秒待つ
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

# allowGroupSwitching は再起動で 1 に戻るため毎起動適用する
cmd display set-match-content-frame-rate-pref 2 2>/dev/null
# センサー HAL 初期化後に 200 Hz へ戻される IIO センサー（gyro_3d/dev_rotation 等）を再抑制する
[ -x /postinstall/gbos/surface/als-fix.sh ] && /system/bin/sh /postinstall/gbos/surface/als-fix.sh 2>/dev/null

[ -f "$STAMP" ] && exit 0

settings --user 10 put secure assist_structure_enabled 1 2>/dev/null
settings --user 10 put secure assist_screenshot_enabled 1 2>/dev/null
settings --user 10 put secure assist_touch_gesture_enabled 1 2>/dev/null
settings --user 10 put secure search_press_hold_nav_handle_enabled 1 2>/dev/null
settings --user 10 put secure search_long_press_home_enabled 1 2>/dev/null
settings --user 10 put system peak_refresh_rate 120.0 2>/dev/null
appops set --user 10 com.surface.app WRITE_SETTINGS allow 2>/dev/null
appops set --user 0 com.surface.app WRITE_SETTINGS allow 2>/dev/null
_tiles=$(settings --user 10 get secure sysui_qs_tiles 2>/dev/null)
case "$_tiles" in
  *rotation*) ;;
  *) settings --user 10 put secure sysui_qs_tiles "${_tiles},rotation" 2>/dev/null ;;
esac
touch "$STAMP" 2>/dev/null
exit 0
