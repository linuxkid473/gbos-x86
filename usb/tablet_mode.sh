#!/system/bin/sh
# Tablet mode helper for convertibles, detachables and tablets (Latitude 7320 Detachable, ThinkPad X380 Yoga, ...).
# hook.sh starts it (service gbos_tablet_mode) after boot_completed when gbos_tablet_capable finds one.
#   tablet_mode.sh LOG ROTATION KEYBOARD [POINTER [EXT_KEYBOARD]]
#     POINTER=unbind (default): detach psmouse (PS/2 touchpad/TrackPoint) in tablet mode, rebind on attach; 0: leave it.
#     ROTATION=1: keep "cmd window fixed-to-user-rotation disabled" applied. Google's
#       DisplayRotation$LaptopController.refreshConfig (services.jar) resets it to "default" (= fixed on a PC) on every
#       device-state callback outside tablet state: at boot (a race with a one-shot command, lost on boot-9 2026-11-18)
#       and after every lid or tablet-switch change. Each re-apply is logged.
#     KEYBOARD=ime: in tablet mode set Settings.Secure show_ime_with_hard_keyboard=1 for every user, and restore the
#       previous values when the keyboard cover is attached again (or the convertible is folded back). The EC's i8042 "AT
#       Translated Set 2 keyboard" exists in tablet mode too, so Android always sees a hardware keyboard and hides the
#       on-screen one.
#     KEYBOARD=unbind: detach atkbd from its serio port in tablet mode instead, rebind on attach (that device then
#       disappears; whatever else the EC reports through it, e.g. hardware buttons, goes with it).
#     KEYBOARD=0: leave the keyboard alone.
#     EXT_KEYBOARD=desktop (default): cover off and a USB or Bluetooth keyboard typed on = desktop mode: Android's laptop
#       device state is requested and the on-screen keyboard setting restored; unplugging it goes back to tablet mode.
#       EXT_KEYBOARD=0: an external keyboard changes nothing.
# Tablet state comes from SW_TABLET_MODE on any input device (intel_hid "Intel HID switches" with enable_sw_tablet_mode=2 from
# hwdetect.sh on the Latitude, thinkpad_acpi "ThinkPad Extra Buttons" on ThinkPad Yogas, intel_vbtn).
# Change detection: one "getevent -c 1" per switch device as a wake-up (getevent's stdout is block-buffered in a pipe,
# so its event lines cannot be streamed), then the authoritative state from "getevent -qS"; a slow loop reconciles
# anything missed between wake-ups. Without a switch device only the rotation part runs.
# GBOS_TABLET_MODE_LIB=1 only defines the functions (tools/test_tablet_mode.sh).

TM_OUT=${1:-/postinstall/gbos/logs/tablet-mode.txt}
TM_ROTATION=${2:-0}
TM_KEYBOARD=${3:-ime}
TM_POINTER=${4:-unbind}
TM_EXT_KEYBOARD=${5:-desktop}
TM_STATE=${GBOS_TABLET_STATE_DIR:-/data/local/tmp/gbos-tablet}
TM_RUN=${GBOS_TABLET_RUN_DIR:-/dev/gbos-tablet}
TM_INPUT_DEVICES=${GBOS_INPUT_DEVICES:-/proc/bus/input/devices}
TM_SYS=${GBOS_SYSFS_ROOT:-/sys}
TM_POLL=${GBOS_TABLET_POLL:-30}
TM_FAST_POLLS=${GBOS_TABLET_FAST_POLLS:-30}
TM_MODE_POLL=${GBOS_TABLET_MODE_POLL:-3}

tm_log() { echo "$(date '+%H:%M:%S') $*" >> "$TM_OUT"; }

# Switch-capable input devices: "/dev/input/eventN kinds name", kinds = lid,tablet / lid / tablet / other.
# B: SW= is a hex bitmap; SW_LID = bit 0, SW_TABLET_MODE = bit 1, so the last hex digit is enough.
tm_switch_devices() {
  awk '
    function flush() {
      if (h != "" && sw != "") {
        c = substr(sw, length(sw), 1); k = ""
        if (index("13579bdfBDF", c)) k = "lid"
        if (index("2367abefABEF", c)) k = (k == "" ? "tablet" : k ",tablet")
        if (k == "") k = "other"
        print "/dev/input/" h, k, name
      }
      h = ""; sw = ""; name = ""
    }
    /^I:/ { flush() }
    /^N: Name=/ { name = substr($0, 9) }
    /^H: Handlers=/ { s = $0; sub(/^H: Handlers=/, "", s); n = split(s, f, " "); for (i = 1; i <= n; i++) if (f[i] ~ /^event[0-9]+$/) h = f[i] }
    /^B: SW=/ { sw = substr($0, 7); sub(/[ \t]+$/, "", sw); m = split(sw, w, " "); sw = w[m] }
    END { flush() }
  ' "$TM_INPUT_DEVICES" 2>/dev/null
}

tm_tablet_device() { tm_switch_devices | awk '$2 ~ /tablet/ { print $1; exit }'; }

# A tablet or detachable by DMI (chassis type 30 Tablet, 32 Detachable). Convertibles (31) fold their keyboard away and report a switch.
tm_is_slate() { case "$(cat "$TM_SYS/class/dmi/id/chassis_type" 2>/dev/null)" in 30|32) return 0 ;; esac; case "$(cat "$TM_SYS/class/dmi/id/product_name" 2>/dev/null)" in "Surface Pro 8"|"Surface Pro 9") return 0 ;; esac; return 1; }

# Tablet state of a slate without SW_TABLET_MODE (Panasonic FZ-G2): 1 when no keyboard is attached, 0 when one is. A keyboard is an
# input device with autorepeat (EV_REP, bit 20 of "B: EV=") that is not on the i8042 port (Phys isa0060/...): the EC's "AT Translated
# Set 2 keyboard" exists with nothing attached, and Android counts it as a hardware keyboard, so it hides the on-screen keyboard.
# Buttons, consumer/system controls, pens and touch have no EV_REP.
tm_keyboard_state() {
  awk '
    function flush() { if (ev != "" && phys !~ /^isa0060/ && length(ev) >= 6 && index("13579bdfBDF", substr(ev, length(ev) - 5, 1))) k = 1
                       ev = ""; phys = "" }
    /^I:/ { flush() }
    /^P: Phys=/ { phys = substr($0, 9) }
    /^B: EV=/ { ev = substr($0, 7); sub(/[ \t]+$/, "", ev) }
    END { flush(); print (k ? 0 : 1) }
  ' "$TM_INPUT_DEVICES" 2>/dev/null || echo unknown
}

# 1 (tablet), 0 (cover attached) or "unknown" from the hex switch bits getevent -qS prints.
tm_tablet_state() {
  _dev=${1:-$(tm_tablet_device)}
  [ -n "$_dev" ] || { echo unknown; return 0; }
  [ "$_dev" = keyboards ] && { tm_keyboard_state; return 0; }
  # With one device argument getevent prints the bits alone ("0008"); with several, "<device>: <bits>". Accept both.
  _bits=$(getevent -qS "$_dev" 2>/dev/null | sed -n 's/^.*:[[:space:]]*//; s/^[[:space:]]*//; s/[[:space:]]*$//; /^[0-9a-fA-F]\{1,8\}$/p' | tail -n 1)
  [ -n "$_bits" ] || { echo unknown; return 0; }
  case $(printf '%s' "$_bits" | tail -c 1) in
    2|3|6|7|a|b|e|f|A|B|E|F) echo 1 ;;
    *) echo 0 ;;
  esac
}

tm_device_state() {
  timeout 10 dumpsys device_state 2>&1 | grep -E 'mCommittedState|mBaseState|mPendingState' | sed 's/^[[:space:]]*//' | tr '\n' ' '
}

# Re-trigger DisplayRotation's orientation listener once per active user after login (or after
# fixed-to-user-rotation is re-applied) when accelerometer_rotation is already 1.
tm_rotation_nudge() {
  command -v am >/dev/null 2>&1 || return 0
  command -v settings >/dev/null 2>&1 || return 0
  _cu=$(am get-current-user 2>/dev/null || true)
  [ -n "$_cu" ] || return 0
  [ -f "$TM_RUN/rot_nudged.$_cu" ] && return 0
  _pend="$TM_RUN/rot_nudge_pending.$_cu"
  if [ -f "$_pend" ]; then
    if settings --user "$_cu" put system accelerometer_rotation 1 >/dev/null 2>&1; then
      rm -f "$_pend"
      touch "$TM_RUN/rot_nudged.$_cu"
      tm_log "rotation: restored accelerometer_rotation=1 for current user $_cu"
    fi
    return 0
  fi
  _ar=$(settings --user "$_cu" get system accelerometer_rotation 2>/dev/null || true)
  case "$_ar" in
    1)
      touch "$_pend"
      if settings --user "$_cu" put system accelerometer_rotation 0 >/dev/null 2>&1; then
        if settings --user "$_cu" put system accelerometer_rotation 1 >/dev/null 2>&1; then
          rm -f "$_pend"
          touch "$TM_RUN/rot_nudged.$_cu"
          tm_log "rotation: nudged accelerometer_rotation 0->1 for current user $_cu"
        else
          tm_log "rotation: WARNING: failed to restore accelerometer_rotation=1 for user $_cu; will retry"
        fi
      else
        rm -f "$_pend"
      fi
      ;;
    0)
      touch "$TM_RUN/rot_nudged.$_cu"
      ;;
  esac
}

# ROTATION=1: re-apply the display-0 policy whenever it is not "disabled". $1 = why we looked.
tm_rotation_check() {
  [ "$TM_ROTATION" = 1 ] || return 0
  _mode=$(echo $(cmd window fixed-to-user-rotation 2>&1))
  if [ "$_mode" = disabled ]; then
    tm_rotation_nudge
    return 0
  fi
  if cmd window fixed-to-user-rotation disabled >/dev/null 2>&1; then
    tm_log "rotation: fixed-to-user-rotation was '$_mode' ($1); re-applied disabled, now '$(echo $(cmd window fixed-to-user-rotation 2>&1))'; user-rotation: $(echo $(cmd window user-rotation 2>&1))"
    rm -f "$TM_RUN"/rot_nudged.* "$TM_RUN"/rot_nudge_pending.*
    tm_rotation_nudge
  else
    tm_log "rotation: ERROR: fixed-to-user-rotation was '$_mode' ($1) and cmd window fixed-to-user-rotation disabled failed"
    return 1
  fi
}

# Android users. On this build user 0 is the headless system user and the desktop user (10) starts at login, after this
# helper's first run (boot 26, 2026-11-26: the setting went to user 0 only, so user 10 never got the on-screen keyboard).
tm_users() {
  _u=$(pm list users 2>/dev/null | sed -n 's/.*UserInfo{\([0-9][0-9]*\):.*/\1/p')
  echo "${_u:-0}"
}
tm_ime_get() { settings --user "${1:-current}" get secure show_ime_with_hard_keyboard 2>/dev/null; }

# show_ime_with_hard_keyboard=1 for every user, the previous value saved once per user. Re-run by the slow poll while in
# tablet mode, so a user that starts later (or a reset by Android) gets it too; logs only what it changed.
tm_ime_on_all() {
  for _u in $(tm_users); do
    _cur=$(tm_ime_get "$_u")
    [ -f "$TM_STATE/ime_saved.$_u" ] || echo "${_cur:-null}" > "$TM_STATE/ime_saved.$_u" ||
      tm_log "keyboard: ERROR: cannot save show_ime_with_hard_keyboard of user $_u"
    [ "$_cur" = 1 ] && continue
    if settings --user "$_u" put secure show_ime_with_hard_keyboard 1; then
      tm_log "keyboard: tablet: user $_u show_ime_with_hard_keyboard=1 (saved '$(cat "$TM_STATE/ime_saved.$_u" 2>/dev/null)')"
    else
      tm_log "keyboard: ERROR: settings put --user $_u show_ime_with_hard_keyboard 1 failed"
    fi
  done
}

# Puts back every saved value. $1 = the mode named in the log (laptop or desktop).
tm_ime_restore_all() {
  # Before 2026-11-27 the value was saved for the current user (user 0 at that point) in ime_saved.
  [ -f "$TM_STATE/ime_saved" ] && mv -f "$TM_STATE/ime_saved" "$TM_STATE/ime_saved.0"
  for _f in "$TM_STATE"/ime_saved.*; do
    [ -f "$_f" ] || continue
    _u=${_f##*.}; _v=$(cat "$_f" 2>/dev/null)
    case "$_v" in
      0|1) settings --user "$_u" put secure show_ime_with_hard_keyboard "$_v" ;;
      *) settings --user "$_u" delete secure show_ime_with_hard_keyboard >/dev/null ;;
    esac && rm -f "$_f" &&
      tm_log "keyboard: $1: user $_u show_ime_with_hard_keyboard restored to '${_v:-null}'"
  done
}

# Detach a serio driver (atkbd, psmouse) from every port it is bound to, and record the ports in $TM_STATE/$2 so the laptop
# state (or the next start, after a reboot in tablet mode) can rebind them. $1 = driver, $2 = state file, $3 = log label.
tm_serio_detach() {
  for _p in "$TM_SYS"/bus/serio/devices/serio*; do
    [ -e "$_p/drvctl" ] || continue
    case $(readlink "$_p/driver" 2>/dev/null) in */"$1") ;; *) continue ;; esac
    # serio compares with strncmp(buf, "none", count): a trailing newline makes the write fail (EINVAL).
    printf manual > "$_p/bind_mode" 2>/dev/null
    if printf none > "$_p/drvctl" 2>/dev/null; then
      grep -qx "${_p##*/}" "$TM_STATE/$2" 2>/dev/null || echo "${_p##*/}" >> "$TM_STATE/$2"
      tm_log "$3: tablet: $1 detached from ${_p##*/} ($(cat "$_p/description" 2>/dev/null))"
    else
      tm_log "$3: ERROR: cannot detach $1 from ${_p##*/}"
    fi
  done
}

tm_serio_rebind() { # $1 = driver, $2 = state file, $3 = log label, $4 = the mode named in the log (default laptop)
  [ -f "$TM_STATE/$2" ] || return 0
  _left=
  for _n in $(cat "$TM_STATE/$2"); do
    _p=$TM_SYS/bus/serio/devices/$_n
    if [ -e "$_p/driver" ] || printf '%s' "$1" > "$_p/drvctl" 2>/dev/null; then
      printf auto > "$_p/bind_mode" 2>/dev/null
      tm_log "$3: ${4:-laptop}: $1 bound to $_n"
    else
      _left="$_left $_n"
      tm_log "$3: ERROR: cannot bind $1 to $_n"
    fi
  done
  if [ -n "$_left" ]; then echo $_left | tr ' ' '\n' > "$TM_STATE/$2"; else rm -f "$TM_STATE/$2"; fi
}

# POINTER=unbind: the PS/2 touchpad/TrackPoint (psmouse) keeps working with the keyboard folded back (ThinkPad X380 Yoga:
# "PS/2 Logitech Wheel Mouse" on serio1) and Android keeps its mouse pointer on screen. Detach psmouse in tablet mode, rebind
# in laptop mode. I2C/USB touchpads are not touched.
# Never without a touchscreen: firmware that reports tablet mode by mistake would otherwise leave the machine without a pointer.
# A touchscreen or pen sets INPUT_PROP_DIRECT, bit 1 of "B: PROP=" in /proc/bus/input/devices.
tm_has_touchscreen() {
  awk '/^B: PROP=/ { p = substr($0, 8); sub(/[ \t]+$/, "", p); n = split(p, w, " "); c = substr(w[n], length(w[n]), 1)
                     if (index("2367abefABEF", c)) f = 1 }
       END { exit !f }' "$TM_INPUT_DEVICES" 2>/dev/null
}
tm_pointer_tablet() {
  [ "$TM_POINTER" = unbind ] || return 0
  if ! tm_has_touchscreen; then
    tm_log "pointer: tablet: no touchscreen (INPUT_PROP_DIRECT) found; psmouse left on"
    return 0
  fi
  tm_serio_detach psmouse psmouse_ports pointer
}
tm_pointer_laptop() { tm_serio_rebind psmouse psmouse_ports pointer "${1:-laptop}"; }

tm_keyboard_tablet() {
  case "$TM_KEYBOARD" in
    ime) tm_ime_on_all ;;
    unbind) tm_serio_detach atkbd atkbd_ports keyboard ;;
  esac
}

# Also runs at start-up in laptop state, so a reboot while in tablet mode cannot leave the setting changed.
# $1 = the mode named in the log (default laptop).
tm_keyboard_laptop() {
  tm_ime_restore_all "${1:-laptop}"
  tm_serio_rebind atkbd atkbd_ports keyboard "${1:-laptop}"
  return 0
}

# External keyboards: USB (bus 0003) or Bluetooth (0005) input devices with a kbd handler and the letter keys
# (KEY_Q..KEY_P = bits 16-25, KEY_A..KEY_L = 30-38, all in the last word of "B: KEY="). That leaves out mice, consumer
# control, power buttons, the pen and the EC's own i8042 keyboard. Prints "eventN|phys|name" per line: candidates only, a
# wireless mouse's receiver has such a keyboard interface too (boot 27, 2026-11-27: "2.4G Receiver" 3554:fc06 kept the
# laptop in desktop mode from the start), so see tm_typed_keyboards.
tm_ext_keyboards() {
  awk '
    function bit(w, b,   c, v) {
      if (int(b / 4) >= length(w)) return 0
      c = substr(w, length(w) - int(b / 4), 1)
      v = index("0123456789abcdef", tolower(c)) - 1
      return int(v / (2 ^ (b % 4))) % 2
    }
    function letters(w,   b) {
      for (b = 16; b <= 25; b++) if (!bit(w, b)) return 0
      for (b = 30; b <= 38; b++) if (!bit(w, b)) return 0
      return 1
    }
    function flush() {
      if ((bus == "0003" || bus == "0005") && kbd && ev != "" && key != "" && letters(key)) print ev "|" phys "|" name
      bus = ""; kbd = 0; key = ""; name = ""; ev = ""; phys = ""
    }
    /^I:/ { flush(); s = $0; sub(/.*Bus=/, "", s); bus = substr(s, 1, 4) }
    /^N: Name=/ { name = substr($0, 9) }
    /^P: Phys=/ { phys = substr($0, 9) }
    /^H: Handlers=/ { if ($0 ~ /[= ]kbd( |$)/) kbd = 1; n = split($0, f, /[= ]/); for (i = 1; i <= n; i++) if (f[i] ~ /^event[0-9]+$/) ev = f[i] }
    /^B: KEY=/ { s = $0; sub(/^B: KEY=/, "", s); sub(/[ \t]+$/, "", s); m = split(s, w, " "); key = w[m] }
    END { flush() }
  ' "$TM_INPUT_DEVICES" 2>/dev/null
}

# A candidate counts as a keyboard once a letter key is pressed on it: one background "getevent -qc 1" loop per candidate
# node; on success it leaves $TM_RUN/typed.eventN holding the candidate line, so a reused node number (another device)
# does not match. A device that goes away ends its getevent with an error and leaves nothing.
# The fields are split with cut/sed, never with a %%-pattern on the pipe sign: Android's mksh reads "|" in a pattern as "or", so that gave an
# empty node and no watcher ever matched (boot 28, 2026-11-27: /dev/gbos-tablet/watch. in the avc lines).
tm_kbd_ev() { printf '%s\n' "$1" | cut -d'|' -f1; }
tm_kbd_name() { printf '%s\n' "$1" | sed 's/^[^|]*|[^|]*|//'; }
# Only a letter key press counts (EV_KEY, value 1, KEY_Q..KEY_P / KEY_A..KEY_L / KEY_Z..KEY_M): the keyboard interface of a
# wireless mouse's receiver sent some other event at 15:07 on boot 31 and kept the laptop in desktop mode. getevent -q
# prints "TYPE CODE VALUE" in hex (a "device:" prefix, if any, is skipped by reading the last three fields). Three events
# per getevent run: a USB key press comes as EV_MSC scan code + EV_KEY + SYN within microseconds, so a one-event run would
# always see the scan code and miss the key behind it. Events between two runs are missed, the next key press is not.
tm_is_letter_press() {
  printf '%s\n' "$1" | awk '{
    if (NF < 3) exit 1
    t = $(NF - 2); c = $(NF - 1); v = $NF
    if (t != "0001" || v != "00000001") exit 1
    n = 0
    for (i = 1; i <= length(c); i++) n = n * 16 + index("0123456789abcdef", tolower(substr(c, i, 1))) - 1
    exit !((n >= 16 && n <= 25) || (n >= 30 && n <= 38) || (n >= 44 && n <= 50))
  }'
}
tm_kbd_watch_one() {
  _wl=$1; _wev=$(tm_kbd_ev "$_wl")
  while _evs=$(getevent -qc 3 "/dev/input/$_wev" 2> /dev/null) && [ -n "$_evs" ]; do
    tm_ext_keyboards | grep -qxF "$_wl" || break
    _hit=
    while IFS= read -r _ln; do tm_is_letter_press "$_ln" && _hit=1; done <<EOF
$_evs
EOF
    [ -n "$_hit" ] || continue
    echo "$_wl" > "$TM_RUN/typed.$_wev"
    tm_log "keyboard: letter key on $_wev $(tm_kbd_name "$_wl"): counts as an external keyboard"
    break
  done
  rm -f "$TM_RUN/watch.$_wev"
}
tm_kbd_watch() {
  [ "$TM_EXT_KEYBOARD" = desktop ] || return 0
  _cands=$(tm_ext_keyboards)
  [ -n "$_cands" ] || return 0
  # A here-document, not a pipe: the watchers stay children of this shell (a pipe's subshell would orphan them).
  while IFS= read -r _l; do
    _e=$(tm_kbd_ev "$_l"); [ -n "$_e" ] || continue
    [ "$(cat "$TM_RUN/typed.$_e" 2>/dev/null)" = "$_l" ] && continue
    [ "$(cat "$TM_RUN/watch.$_e" 2>/dev/null)" = "$_l" ] && continue
    echo "$_l" > "$TM_RUN/watch.$_e"
    tm_kbd_watch_one "$_l" &
  done <<EOF
$_cands
EOF
}
# Names of the candidates that were typed on and are still plugged in.
tm_typed_keyboards() {
  tm_ext_keyboards | while IFS= read -r _l; do
    [ "$(cat "$TM_RUN/typed.$(tm_kbd_ev "$_l")" 2>/dev/null)" = "$_l" ] && tm_kbd_name "$_l"
  done
}
tm_names() { tr '\n' ',' | sed 's/,$//'; }

# laptop (cover attached), tablet (cover off; on a slate without a switch: no keyboard attached), desktop (cover off and an external keyboard typed on, with
# EXT_KEYBOARD=desktop), or unknown (switch not readable).
tm_mode() {
  _sw=$(tm_tablet_state "$TM_DEV")
  case "$_sw" in
    0) echo laptop ;;
    1) if [ "$TM_EXT_KEYBOARD" = desktop ] && [ -n "$(tm_typed_keyboards)" ]; then echo desktop; else echo tablet; fi ;;
    *) echo unknown ;;
  esac
}

# Desktop mode = Android's laptop device state (2: lid open, no tablet; DesktopDeviceStateProvider), requested with
# "cmd device_state state 2" (the shell command's request token lives in system_server, so it stays after cmd exits).
# The request is ours only while $TM_RUN/override exists; "state reset" gives the switch back to Android.
TM_DESKTOP_STATE=${GBOS_TABLET_DESKTOP_STATE:-2}
tm_override_on() {
  if _o=$(cmd device_state state "$TM_DESKTOP_STATE" 2>&1); then
    : > "$TM_RUN/override"
    tm_log "desktop: requested device state $TM_DESKTOP_STATE: $(echo $_o); device_state: $(tm_device_state)"
  else
    tm_log "desktop: ERROR: cmd device_state state $TM_DESKTOP_STATE failed: $(echo $_o)"
  fi
}
tm_override_off() {
  [ -f "$TM_RUN/override" ] || return 0
  if _o=$(cmd device_state state reset 2>&1); then
    rm -f "$TM_RUN/override"
    tm_log "desktop: device state request reset: $(echo $_o); device_state: $(tm_device_state)"
  else
    tm_log "desktop: ERROR: cmd device_state state reset failed: $(echo $_o)"
  fi
}

# Act only on a change of mode (the last applied one lives in $TM_RUN, a per-boot tmpfs). $1 = why.
tm_suspend_count() {
  cat "$TM_SYS/power/suspend_stats/success" 2>/dev/null || echo 0
}

tm_accel_kick() {
  [ "$TM_ROTATION" = 1 ] || return 0
  _s2=$(tm_suspend_count)
  for _d in "$TM_SYS"/bus/iio/devices/iio:device*; do
    [ -f "$_d/name" ] || continue
    [ "$(cat "$_d/name" 2>/dev/null)" = "accel_3d" ] || continue
    _real=$(readlink -f "$_d" 2>/dev/null || true)
    _pdev=${_real%/*}
    _en=$(cat "$_d/buffer/enable" 2>/dev/null || echo "?")
    _freq=$(cat "$_d/in_accel_sampling_frequency" 2>/dev/null || true)
    _pm0=$(cat "$_pdev/power/runtime_status" 2>/dev/null || echo "?")
    _use0=$(cat "$_pdev/power/runtime_usage" 2>/dev/null || echo "?")
    _ctrl=$(cat "$_pdev/power/control" 2>/dev/null || true)
    _delay=$(cat "$_pdev/power/autosuspend_delay_ms" 2>/dev/null || true)
    [ -w "$_pdev/power/control" ] && echo auto > "$_pdev/power/control" 2>/dev/null || true
    [ -w "$_pdev/power/autosuspend_delay_ms" ] && echo 0 > "$_pdev/power/autosuspend_delay_ms" 2>/dev/null || true
    [ "$_en" = "1" ] && echo 0 > "$_d/buffer/enable" 2>/dev/null || true
    _i=0
    while [ "$_i" -lt 20 ]; do
      [ "$(cat "$_pdev/power/runtime_status" 2>/dev/null)" = "suspended" ] && break
      sleep 0.2 2>/dev/null || sleep 1
      _i=$((_i + 1))
    done
    _pm1=$(cat "$_pdev/power/runtime_status" 2>/dev/null || echo "?")
    _use1=$(cat "$_pdev/power/runtime_usage" 2>/dev/null || echo "?")
    [ -n "$_delay" ] && [ -w "$_pdev/power/autosuspend_delay_ms" ] && echo "$_delay" > "$_pdev/power/autosuspend_delay_ms" 2>/dev/null || true
    [ -n "$_ctrl" ] && [ -w "$_pdev/power/control" ] && echo "$_ctrl" > "$_pdev/power/control" 2>/dev/null || true
    if [ "$_en" = "1" ]; then
      echo 1 > "$_d/buffer/enable" 2>/dev/null || true
      [ -n "$_freq" ] && echo "$_freq" > "$_d/in_accel_sampling_frequency" 2>/dev/null || true
    fi
    _pm2=$(cat "$_pdev/power/runtime_status" 2>/dev/null || echo "?")
    tm_log "rotation: kicked ${_d##*/} ($1; s2idle=$_s2 pdev=${_pdev##*/} en=$_en pm=${_pm0}->${_pm1}->${_pm2} use=${_use0}->${_use1} now=$(cat "$_d/buffer/enable" 2>/dev/null))"
  done
  echo "$_s2" > "$TM_RUN/suspend_count"
}

tm_check_resume_kick() {
  [ "$TM_ROTATION" = 1 ] || return 0
  _s2=$(tm_suspend_count)
  _prev=$(cat "$TM_RUN/suspend_count" 2>/dev/null || echo "$_s2")
  if [ "$_s2" != "$_prev" ]; then
    tm_accel_kick "$1"
  fi
}

tm_qs_ensure_rotation() {
  [ "$TM_ROTATION" = 1 ] || return 0
  for _u in $(tm_users); do
    [ -f "$TM_STATE/qs_rot_added.$_u" ] && continue
    _tiles=$(settings --user "$_u" get secure sysui_qs_tiles 2>/dev/null || true)
    [ -n "$_tiles" ] && [ "$_tiles" != "null" ] || continue
    case ",$_tiles," in
      *,rotation,*) ;;
      *)
        settings --user "$_u" put secure sysui_qs_tiles "$_tiles,rotation" >/dev/null 2>&1 || true
        tm_log "rotation: added 'rotation' tile to user $_u sysui_qs_tiles"
        ;;
    esac
    touch "$TM_STATE/qs_rot_added.$_u"
  done
}

tm_rotation_lock() {
  [ "$TM_ROTATION" = 1 ] || return 0
  _from=$2
  _ar=
  rm -f "$TM_RUN"/rot_nudged.* "$TM_RUN"/rot_nudge_pending.*
  if [ "$_from" = "tablet" ]; then
    _cu=$(am get-current-user 2>/dev/null || echo 0)
    _ar=$(settings --user "$_cu" get system accelerometer_rotation 2>/dev/null || true)
    case "$_ar" in
      0|1) echo "$_ar" > "$TM_STATE/tablet_rot.$_cu" ;;
    esac
  fi
  cmd window user-rotation lock 0 >/dev/null 2>&1 || true
  for _u in $(tm_users); do
    settings --user "$_u" put system accelerometer_rotation 0 >/dev/null 2>&1 || true
  done
  tm_log "rotation: locked upright ($1; saved tablet_rot=${_ar:-unchanged})"
}

tm_rotation_unlock() {
  [ "$TM_ROTATION" = 1 ] || return 0
  rm -f "$TM_RUN"/rot_nudged.* "$TM_RUN"/rot_nudge_pending.*
  tm_check_resume_kick "tablet-after-s2idle"
  _cu=$(am get-current-user 2>/dev/null || echo 0)
  _want=$(cat "$TM_STATE/tablet_rot.$_cu" 2>/dev/null || echo 1)
  if [ "$_want" = "0" ]; then
    tm_log "rotation: kept locked in tablet mode (saved tablet_rot=0 for user $_cu)"
    return 0
  fi
  cmd window user-rotation free >/dev/null 2>&1 || true
  for _u in $(tm_users); do
    settings --user "$_u" put system accelerometer_rotation 1 >/dev/null 2>&1 || true
  done
  tm_log "rotation: unlocked free (tablet; restored tablet_rot=1 for user $_cu)"
}

tm_apply_mode() {
  _st=$(tm_mode)
  [ "$_st" = unknown ] && return 1
  _last=$(cat "$TM_RUN/mode" 2>/dev/null) || _last=
  [ "$_st" = "$_last" ] && return 1
  echo "$_st" > "$TM_RUN/mode"
  _kb=$(tm_typed_keyboards | tm_names)
  tm_log "switch: mode $_st (was ${_last:-unset}, $1); ${TM_SRC:-SW_TABLET_MODE}=$(tm_tablet_state "$TM_DEV"); external keyboards: ${_kb:-none}; device_state: $(tm_device_state)"
  case "$_st" in
    laptop) tm_override_off; tm_keyboard_laptop laptop; tm_pointer_laptop laptop; tm_rotation_lock laptop "$_last" ;;
    tablet) tm_override_off; tm_keyboard_tablet; tm_pointer_tablet; tm_rotation_unlock ;;
    desktop) tm_keyboard_laptop desktop; tm_pointer_laptop desktop; tm_override_on; tm_rotation_lock desktop "$_last" ;;
  esac
  return 0
}

# Slow-poll upkeep of the applied mode: in tablet mode give a user that started later the on-screen keyboard; in desktop
# mode request the state again if Android dropped the request (the device is back in TABLET).
tm_keep_mode() {
  case $(cat "$TM_RUN/mode" 2>/dev/null) in
    tablet) [ "$TM_KEYBOARD" = ime ] && tm_ime_on_all ;;
    desktop)
      case $(tm_device_state) in
        *"mCommittedState=Optional[DeviceState{identifier=$TM_DESKTOP_STATE,"*) ;;
        *) rm -f "$TM_RUN/override"; tm_log "desktop: device state request lost; again"; tm_override_on ;;
      esac
      ;;
  esac
}

# After a switch change Android commits the new device state and LaptopController runs about a second later.
tm_after_event() {
  tm_apply_mode "$1"
  for _d in 1 2 3; do
    sleep "$_d"
    tm_rotation_check "$1 +${_d}s"
  done
}

tm_report() {
  echo "tablet mode helper: $(date '+%Y-%m-%d %H:%M:%S %z') rotation=$TM_ROTATION keyboard=$TM_KEYBOARD pointer=$TM_POINTER external-keyboard=$TM_EXT_KEYBOARD"
  echo "== serio ports (port description driver)"
  for _p in "$TM_SYS"/bus/serio/devices/serio*; do
    [ -e "$_p" ] && echo "${_p##*/} $(cat "$_p/description" 2>/dev/null) driver=$(basename "$(readlink "$_p/driver" 2>/dev/null)" 2>/dev/null)"
  done
  echo "== chassis_type=$(cat "$TM_SYS/class/dmi/id/chassis_type" 2>/dev/null) intel_hid enable_sw_tablet_mode=$(cat "$TM_SYS/module/intel_hid/parameters/enable_sw_tablet_mode" 2>/dev/null || echo '(intel_hid not loaded)')"
  echo "== switch devices (device kinds name)"; tm_switch_devices
  echo "== getevent -S (device: switch bits; SW_LID=1, SW_TABLET_MODE=2)"; getevent -qS 2>&1
  echo "== dumpsys device_state"; timeout 10 dumpsys device_state 2>&1 | head -n 60
  echo "== settings"
  for _u in $(tm_users); do echo "user $_u show_ime_with_hard_keyboard=$(tm_ime_get "$_u")"; done
  echo "keyboard candidates (count once typed on): $(tm_ext_keyboards | tm_names)"
  echo "fixed-to-user-rotation=$(echo $(cmd window fixed-to-user-rotation 2>&1)) user-rotation=$(echo $(cmd window user-rotation 2>&1))"
  echo "config.override_forced_orient=$(getprop config.override_forced_orient)"
  echo "== events"
}

tm_watch() {
  while true; do
    getevent -qc 1 "$1" > /dev/null 2>&1 || { tm_log "watch: getevent on $1 failed; stopped watching it"; return 1; }
    tm_after_event "event on $1"
  done
}

tm_main() {
  mkdir -p "${TM_OUT%/*}" "$TM_STATE" "$TM_RUN" || exit 1
  tm_report >> "$TM_OUT" 2>&1
  tm_suspend_count > "$TM_RUN/suspend_count"
  tm_qs_ensure_rotation
  TM_DEV=$(tm_tablet_device)
  TM_SRC=SW_TABLET_MODE
  if [ -z "$TM_DEV" ] && [ "$TM_KEYBOARD" != 0 ] && tm_is_slate; then
    # No switch on a tablet/detachable: tablet mode = no keyboard attached. Nothing signals a plug-in; the mode poll below
    # (every TM_MODE_POLL s, a /proc read) finds it.
    TM_DEV=keyboards; TM_SRC=no-keyboard
    tm_log "switch: no SW_TABLET_MODE device on chassis type $(cat "$TM_SYS/class/dmi/id/chassis_type" 2>/dev/null): tablet mode = no keyboard attached besides the EC's i8042 one (checked every ${TM_MODE_POLL} s)"
  fi
  if [ -n "$TM_DEV" ]; then
    tm_apply_mode "start" || tm_log "switch: start state $(tm_tablet_state "$TM_DEV") on $TM_DEV"
  else
    tm_log "switch: no SW_TABLET_MODE device (see the input capabilities in hwdetect.txt); keyboard handling off"
    tm_keyboard_laptop
    tm_pointer_laptop
    # Nothing left to do without the rotation part: don't keep a loop running for nothing.
    [ "$TM_ROTATION" = 1 ] || { tm_log "rotation: off; helper stops"; exit 0; }
  fi
  tm_rotation_check "start"
  for _w in $(tm_switch_devices | awk '{ print $1 }'); do
    tm_watch "$_w" &
  done
  # Fast at first (LaptopController's boot-time reset arrived 1.4 s after boot_completed on boot-9), then slow. A keyboard
  # plugged in or out sends no switch event: the mode (switch + /proc/bus/input/devices) is read every TM_MODE_POLL s.
  _i=0; _t=0
  while true; do
    if [ "$_i" -lt "$TM_FAST_POLLS" ]; then
      sleep 2; _i=$((_i + 1))
      [ -n "$TM_DEV" ] && { tm_kbd_watch; tm_apply_mode "poll"; }
      tm_rotation_check "poll"
    else
      sleep "$TM_MODE_POLL"; _t=$((_t + TM_MODE_POLL))
      tm_check_resume_kick "poll-after-s2idle"
      [ -n "$TM_DEV" ] && { tm_kbd_watch; tm_apply_mode "poll"; }
      if [ "$_t" -ge "$TM_POLL" ]; then
        _t=0
        [ -n "$TM_DEV" ] && tm_keep_mode
        tm_rotation_check "poll"
      fi
    fi
  done
}

[ "${GBOS_TABLET_MODE_LIB:-0}" = 1 ] || tm_main
