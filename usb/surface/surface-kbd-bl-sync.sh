#!/system/bin/sh
# Sync Settings > Physical keyboard inline SeekBarPreference (surface_kbd_backlight)
# with /sys/class/leds/surface::kbd_backlight/brightness (HSUM user 10 + user 0 aware),
# and automatically turn off the keyboard backlight while the screen is off.
case "$(cat /sys/class/dmi/id/product_name 2>/dev/null)" in
    "Surface Pro 8"|"Surface Pro 9") ;;
    *) exit 0 ;;
esac
LED=/sys/class/leds/surface::kbd_backlight/brightness
BL=/sys/class/backlight/intel_backlight/actual_brightness
PREFS="
/data/user_de/10/com.android.settings/shared_prefs/com.android.settings_preferences.xml
/data/user/10/com.android.settings/shared_prefs/com.android.settings_preferences.xml
/data/user_de/0/com.android.settings/shared_prefs/com.android.settings_preferences.xml
/data/user/0/com.android.settings/shared_prefs/com.android.settings_preferences.xml
"

last_pref_val=""
last_sig=""
saved_level=""
was_off=0
led_chm=0

while true; do
    if [ -e "$LED" ]; then
        if [ "$led_chm" = "0" ]; then
            # system_server (KbdBacklightController) overwrites the LED on every user touch.
            # Allow only root + SurfaceApp to write it.
            app_uid=$(stat -c %u /data/user/10/com.surface.app 2>/dev/null || stat -c %u /data/user/0/com.surface.app 2>/dev/null)
            if [ -n "$app_uid" ]; then
                # system_server (KbdBacklightController) overwrites the LED on every user touch.
                # Allow only root + SurfaceApp to write it, and silence EventHub's EACCES log noise.
                chown 0:"$app_uid" "$LED" 2>/dev/null && chmod 660 "$LED" 2>/dev/null && led_chm=1
                setprop log.tag.EventHub S 2>/dev/null || true
            fi
        fi
    else
        led_chm=0
    fi
    screen_bl=$(cat "$BL" 2>/dev/null)
    if [ "${screen_bl:-1}" = "0" ]; then
        if [ "$was_off" = "0" ]; then
            cur=$(cat "$LED" 2>/dev/null)
            [ -n "$cur" ] && saved_level="$cur"
            if [ "${cur:-0}" != "0" ] && [ -w "$LED" ]; then
                echo 0 > "$LED" 2>/dev/null
            fi
            was_off=1
        fi
    else
        if [ "$was_off" = "1" ]; then
            was_off=0
            if [ -n "$saved_level" ] && [ "$saved_level" != "0" ] && [ -w "$LED" ]; then
                echo "$saved_level" > "$LED" 2>/dev/null
            fi
        else
            cur=$(cat "$LED" 2>/dev/null)
            [ -n "$cur" ] && saved_level="$cur"
        fi

        _sig=""
        for P in $PREFS; do
            [ -f "$P" ] || continue
            _sig="$_sig $(stat -c %Y "$P" 2>/dev/null)"
        done
        if [ "$_sig" != "$last_sig" ]; then
            last_sig="$_sig"
            for P in $PREFS; do
                [ -f "$P" ] || continue
                val=$(sed -n 's/.*name="surface_kbd_backlight" value="\([0-9]*\)".*/\1/p' "$P" 2>/dev/null | head -n1)
                if [ -n "$val" ] && [ "$val" != "$last_pref_val" ]; then
                    last_pref_val="$val"
                    if [ -w "$LED" ]; then
                        echo "$val" > "$LED" 2>/dev/null
                        saved_level="$val"
                    fi
                fi
            done
        fi
    fi
    sleep 1
done
