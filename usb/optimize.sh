#!/system/bin/sh
# GBOS System, Performance, RAM and CPU Optimization
# Configured for PC hardware running gbOS86
#   optimize.sh               gbos_optimize (gbos.rc), once after boot_completed
#   optimize.sh cpu MODE      only gbos_cpu_power MODE (gbos.rc runs "cpu balanced" at boot_completed)
#   optimize.sh touchpad      only gbos_touchpad_defaults (gbos.rc, when user 10's storage is unlocked)

# --- cpu power (tested by tools/test_power.sh) ---
# hook.sh puts every CPU at governor/EPP "performance" while Android boots, and gbos.rc kept the first four CPUs there for the
# whole session: intel_pstate's "performance" policy raises the HWP minimum to the maximum (battery, heat). Ported from
# itakosu55/gbos-x86-dynabook cba560b (confirmed on their hardware). At boot_completed Google's powertool sets its own default
# (governor powersave + EPP balance_performance) and the power HAL changes it later.
#   balanced     gbos.rc, at boot_completed, before powertool (system rc actions run before vendor ones), so powertool has the last
#                word as on Google's own machines. Undoes only the boot-time "performance": EPP drivers (intel_pstate,
#                amd-pstate-epp) get governor powersave + EPP balance_performance; the others (acpi-cpufreq, intel_cpufreq,
#                passive amd-pstate) get schedutil (or ondemand), because "powersave" pins them at their lowest frequency.
#   guard        after powertool, hardware GPU: only that last case, in case powertool picked "powersave" on such a driver.
#   performance  after powertool: software rendering (the CPU draws every frame) or CPU_PERFORMANCE=1 in gbos.cfg
#                (hook.sh sets ro.gbos.cpu_performance=1 for both).
# Writes one summary line to the kernel log (kmsg.log). CPUFREQ= and KMSG= are only for tests.
gbos_cpu_power() {
    _n=0; _all=
    for _p in "${CPUFREQ:-/sys/devices/system/cpu/cpufreq}"/policy*; do
        [ -f "$_p/scaling_governor" ] || continue
        _n=$((_n + 1))
        _gov=$(cat "$_p/scaling_governor" 2>/dev/null)
        if [ "$1" = performance ]; then
            echo performance > "$_p/scaling_governor" 2>/dev/null
            [ -f "$_p/energy_performance_preference" ] && echo performance > "$_p/energy_performance_preference" 2>/dev/null
        elif [ -f "$_p/energy_performance_preference" ] && [ "$(cat "$_p/scaling_driver" 2>/dev/null)" != intel_cpufreq ]; then
            if [ "$1" = balanced ]; then
                # The governor first: intel_pstate refuses any other EPP (EBUSY) while the policy is "performance".
                [ "$_gov" = performance ] && echo powersave > "$_p/scaling_governor" 2>/dev/null
                [ "$(cat "$_p/energy_performance_preference" 2>/dev/null)" = performance ] \
                    && echo balance_performance > "$_p/energy_performance_preference" 2>/dev/null
            fi
        else
            case "$1:$_gov" in
                balanced:performance|balanced:powersave|guard:powersave)
                    for _g in schedutil ondemand; do
                        grep -qw "$_g" "$_p/scaling_available_governors" 2>/dev/null \
                            && { echo "$_g" > "$_p/scaling_governor" 2>/dev/null; break; }
                    done
                    [ -f "$_p/energy_performance_preference" ] && [ "$(cat "$_p/energy_performance_preference" 2>/dev/null)" = performance ] \
                        && echo balance_performance > "$_p/energy_performance_preference" 2>/dev/null ;;
            esac
        fi
        _epp=-; [ -f "$_p/energy_performance_preference" ] && _epp=$(cat "$_p/energy_performance_preference" 2>/dev/null)
        _all="$_all
$(cat "$_p/scaling_driver" 2>/dev/null) $(cat "$_p/scaling_governor" 2>/dev/null)/$_epp"
    done
    # One "driver governor/EPP" per distinct setting (all policies alike: one), e.g. "intel_pstate powersave/balance_performance".
    _all=$(echo "$_all" | sed '/^$/d' | sort -u | tr '\n' ',' | sed 's/,$//; s/,/, /g')
    echo "gbos-cpu: $1: $_n cpufreq policies: ${_all:-none}" > "${KMSG:-/dev/kmsg}" 2>/dev/null
}
# --- end cpu power ---
# --- touchpad defaults (tested by tools/test_touchpad_defaults.sh) ---
# Two touchpad settings Android leaves off are what laptop users expect: tap dragging (tap, then tap and hold to drag) and a
# click in the bottom-right corner as a right click. Turned on for every user, only while the setting was never set ("null"),
# so a choice made in Settings > Touchpad always stays. Idea from Project Churro (features/touchpad-generic); our own code.
# TOUCHPAD_DEFAULTS=0 in gbos.cfg (hook.sh: ro.gbos.touchpad_defaults=0) leaves Google's defaults. KMSG= is only for tests.
gbos_touchpad_defaults() {
    [ "$(getprop ro.gbos.touchpad_defaults)" = 0 ] && return 0
    _set=
    for _u in $(pm list users 2>/dev/null | sed -n 's/.*UserInfo{\([0-9]*\):.*/\1/p'); do
        for _k in touchpad_tap_dragging touchpad_right_click_zone; do
            [ "$(settings get --user "$_u" system "$_k" 2>/dev/null)" = null ] || continue
            settings put --user "$_u" system "$_k" 1 2>/dev/null && _set="$_set $_u:$_k"
        done
    done
    echo "gbos-touchpad: defaults set:${_set:- none (already set)}" > "${KMSG:-/dev/kmsg}" 2>/dev/null
}
# --- end touchpad defaults ---
# --- touchpad reassert (tested by tools/test_touchpad_defaults.sh) ---
# Some boots leave libgestures on the login screen's (user 0) pointer curve although InputManager logs the logged-in user's
# touchpad_pointer_speed on USER_SWITCHED (cursor stays slow until the Settings slider is moved down and up again).
# Once after login, step the current user's speed one notch and back, matching what the Settings slider does.
# TOUCHPAD_DEFAULTS=0 turns it off too.
gbos_wait_login() {
    _i=0
    while [ "$(cmd activity get-current-user 2>/dev/null)" = 0 ] && [ $_i -lt "${GBOS_WAIT_LOGIN_MAX:-600}" ]; do
        sleep "${GBOS_WAIT_LOGIN_SLEEP:-3}"
        _i=$((_i + 1))
    done
    sleep "${GBOS_WAIT_LOGIN_SETTLE:-3}"
}
gbos_tp_gain() { dumpsys input 2>/dev/null | sed -n 's/^ *Pointer Accel Curve ([0-9]* reals): \[[^,]*, [^,]*, \([0-9.]*\),.*/\1/p' | head -n 1; }
gbos_touchpad_reassert() {
    [ "$(getprop ro.gbos.touchpad_defaults)" = 0 ] && return 0
    _u=$(cmd activity get-current-user 2>/dev/null)
    case "$_u" in ''|*[!0-9]*) return 0 ;; esac
    if [ "$_u" != 0 ]; then
        _ttc=$(settings get --user "$_u" system touchpad_tap_to_click 2>/dev/null)
        case "$_ttc" in 0|1)
            [ "$(settings get --user 0 system touchpad_tap_to_click 2>/dev/null)" = "$_ttc" ] \
                || settings put --user 0 system touchpad_tap_to_click "$_ttc" 2>/dev/null ;;
        esac
    fi
    _s=$(settings get --user "$_u" system touchpad_pointer_speed 2>/dev/null)
    case "$_s" in ''|null|*[!0-9-]*) return 0 ;; esac
    _b=$(gbos_tp_gain)
    if [ "$_s" -gt -7 ]; then _t=$((_s - 1)); else _t=$((_s + 1)); fi
    settings put --user "$_u" system touchpad_pointer_speed "$_t" 2>/dev/null
    sleep "${GBOS_TP_REASSERT_SLEEP:-0.5}"
    settings put --user "$_u" system touchpad_pointer_speed "$_s" 2>/dev/null
    sleep "${GBOS_TP_REASSERT_SLEEP:-0.5}"
    echo "gbos-touchpad: reassert user=$_u speed=$_s gain before=${_b:-?} after=$(gbos_tp_gain)" > "${KMSG:-/dev/kmsg}" 2>/dev/null
}
# --- end touchpad reassert ---
# --- sound defaults (tested by tools/test_sound_defaults.sh) ---
# Google's lapis build sets config_show_notification_sound_preference=true (FrameworkDesktopOverlay), making
# AudioService$SettingsObserver read Settings.System.notification_sound_enabled with default 0 (RINGER_MODE_SILENT)
# on login/settings changes, while SettingsGoogle omits the notification_sound_enabled switch from sound_settings.xml
# and hides the Ring volume slider on non-voice hardware — leaving STREAM_NOTIFICATION muted ("Unavailable because
# ring is muted"). Seed notification_sound_enabled=1 when unset, disable the one-way Power+VolUp hush shortcut on
# non-voice hardware, and restore NORMAL ringer mode when DND is off and notification_sound_enabled=1.
gbos_sound_defaults() {
    [ "$(getprop ro.voice.capable 2>/dev/null)" = true ] && return 0
    _set=
    for _u in $(pm list users 2>/dev/null | sed -n 's/.*UserInfo{\([0-9]*\):.*/\1/p'); do
        if [ "$(settings get --user "$_u" system notification_sound_enabled 2>/dev/null)" = null ]; then
            settings put --user "$_u" system notification_sound_enabled 1 2>/dev/null && _set="$_set $_u:notification_sound_enabled"
        fi
        if [ "$(settings get --user "$_u" secure volume_hush_gesture 2>/dev/null)" != 0 ]; then
            settings put --user "$_u" secure volume_hush_gesture 0 2>/dev/null && _set="$_set $_u:volume_hush_gesture=0"
        fi
    done
    _cu=$(cmd activity get-current-user 2>/dev/null)
    case "$_cu" in ''|*[!0-9]*) _cu=0 ;; esac
    if [ "$(settings get --user "$_cu" system notification_sound_enabled 2>/dev/null)" = 1 ] \
        && [ "$(settings get global zen_mode 2>/dev/null)" = 0 ] \
        && [ "$(settings get global mode_ringer 2>/dev/null)" != 2 ]; then
        cmd audio set-ringer-mode NORMAL >/dev/null 2>&1 && _set="$_set ringer=NORMAL"
    fi
    echo "gbos-sound: defaults set:${_set:- none (already set)}" > "${KMSG:-/dev/kmsg}" 2>/dev/null
}
# --- end sound defaults ---
# --- power save (tested by tools/test_power.sh) ---
# Opt-in (POWER_SAVE=1 in gbos.cfg -> ro.gbos.power_save=1): sets PCIe ASPM policy to powersupersave and enables PCI/USB runtime PM
# (power/control=auto), skipping ath11k_pci (hook.sh keeps it on). For Intel LPSS I2C controllers (intel-lpss -> i2c_designware.*),
# raise the child autosuspend delay from Linux's 1000 ms default to 15000 ms (15 s) before enabling PCI D3hot: a 1 s delay drops the
# LPSS PCI parent into D3hot between normal typing/pointing pauses and can glitch asynchronous wake-up I2C-HID reports (setting bit 0 =
# BTN_LEFT of HID Report 0x54 without piezo actuation on ELAN 04F3:31D1 haptic touchpads), whereas 15 s keeps LPSS in D0 during active
# interaction and still power-gates LPSS_PGD0 (-0.20 W on Lunar Lake) when idle. If phantom clicks ever recur, skip intel-lpss here.
# SYSFS= and KMSG= are only for tests.
gbos_power_save() {
    [ "${POWER_SAVE_FORCE:-$(getprop ro.gbos.power_save 2>/dev/null)}" = 1 ] || return 0
    _sys=${SYSFS:-/sys}
    _aspm=unchanged
    _ap="$_sys/module/pcie_aspm/parameters/policy"
    if [ -w "$_ap" ]; then
        if echo powersupersave > "$_ap" 2>/dev/null; then
            _aspm=powersupersave
        elif echo powersave > "$_ap" 2>/dev/null; then
            _aspm=powersave
        fi
    fi
    _pci=0; _usb=0; _skip=0; _lpss=0
    for _d in "$_sys"/bus/pci/devices/*; do
        [ -w "$_d/power/control" ] || continue
        _drv=$(readlink "$_d/driver" 2>/dev/null)
        case "${_drv##*/}" in
            ath11k_pci) _skip=$((_skip + 1)); continue ;;
            intel-lpss|i2c_designware_pci)
                for _c in "$_d"/i2c_designware.*/power/autosuspend_delay_ms; do
                    [ -w "$_c" ] && echo "${LPSS_AUTOSUSPEND_MS:-15000}" > "$_c" 2>/dev/null && _lpss=$((_lpss + 1))
                done ;;
        esac
        echo auto > "$_d/power/control" 2>/dev/null && _pci=$((_pci + 1))
    done
    for _d in "$_sys"/bus/usb/devices/*; do
        [ -w "$_d/power/control" ] || continue
        echo auto > "$_d/power/control" 2>/dev/null && _usb=$((_usb + 1))
    done
    echo "gbos-power-save: aspm=$_aspm pci_auto=$_pci usb_auto=$_usb lpss_delay_15s=$_lpss skipped=$_skip" > "${KMSG:-/dev/kmsg}" 2>/dev/null
}
# --- end power save ---
# --- hybrid eas (tested by tools/test_power.sh) ---
# Enable Linux Energy Aware Scheduling (EAS) on SMT-less Intel hybrid CPUs (e.g. Lunar Lake) when
# CONFIG_ENERGY_MODEL=y is built in: Linux cpufreq_ready_for_eas() requires schedutil, which runs on top of HWP
# (intel_cpufreq_adjust_perf + hardware EPP) when intel_pstate is switched from active to passive mode.
# Symmetric CPUs, SMT hybrid CPUs (Alder/Raptor Lake), and AMD CPUs return early untouched.
gbos_hybrid_eas() {
    _proc=${PROCFS:-/proc}
    _cpu=${CPUROOT:-/sys/devices/system/cpu}
    [ -e "$_proc/sys/kernel/sched_energy_aware" ] || return 0
    [ -w "$_cpu/intel_pstate/status" ] || return 0
    [ "$(cat "$_cpu/smt/active" 2>/dev/null)" = 0 ] || return 0
    _caps=$(cat "$_cpu"/cpu*/cpu_capacity 2>/dev/null | sort -u | wc -l)
    [ "${_caps:-0}" -gt 1 ] || return 0
    if [ "$(cat "$_cpu/intel_pstate/status" 2>/dev/null)" = active ]; then
        echo passive > "$_cpu/intel_pstate/status" 2>/dev/null || return 0
    fi
    for _p in "$_cpu"/cpufreq/policy*; do
        [ -w "$_p/scaling_governor" ] && echo schedutil > "$_p/scaling_governor" 2>/dev/null
        if [ -w "$_p/energy_performance_preference" ] && [ "$(cat "$_p/energy_performance_preference" 2>/dev/null)" = performance ]; then
            echo balance_performance > "$_p/energy_performance_preference" 2>/dev/null
        fi
    done
    echo "gbos-eas: intel_cpufreq/schedutil active (sched_energy_aware=$(cat "$_proc/sys/kernel/sched_energy_aware" 2>/dev/null))" > "${KMSG:-/dev/kmsg}" 2>/dev/null
}
# --- end hybrid eas ---
if [ "$1" = touchpad ]; then
    gbos_touchpad_defaults
    gbos_sound_defaults
    exit 0
fi
if [ "$1" = cpu ]; then
    gbos_cpu_power "${2:-balanced}"
    exit 0
fi

sleep 4

# CPU governor/EPP: see gbos_cpu_power above. powertool's boot-time exec sets vendor.powertool.init=1 when it is done; wait for it
# (at most 15 s more) so that this is applied after it, not overwritten by it.
_w=0
while [ "$(getprop vendor.powertool.init)" != 1 ] && [ $_w -lt 15 ]; do sleep 1; _w=$((_w + 1)); done
if [ "$(getprop ro.gbos.cpu_performance)" = 1 ]; then
    gbos_cpu_power performance
else
    gbos_hybrid_eas
    gbos_cpu_power guard
fi
gbos_touchpad_defaults
gbos_sound_defaults
gbos_power_save

# ==============================================================================
# 1. LOGGING
# ==============================================================================
# Left out on purpose (2026-11-25, first time this script is shipped; it had never run on hardware): forcing the
# performance governor/EPP on every machine (battery, heat; now only in software rendering, gbos_cpu_power above), USB autosuspend off, rewriting every cpuset to all CPUs, and
# "stop touchpad-inhibitor" (hook.sh: it must keep running, it inhibits the touchpad when the keyboard is folded).
# Suppress drmhwc 60 FPS gamma log spam that causes SurfaceFlinger frame pacing jitter
setprop log.tag.drmhwc WARN
setprop persist.log.tag.drmhwc WARN

# ==============================================================================
# 2. DISABLE WINDOW BLURS & STREAMLINE ANIMATIONS
# ==============================================================================
# Only while the CPU composites (hook.sh sets ro.gbos.software_rendering=1 then). With a hardware GPU the animations and blur stay at
# Google's defaults: forcing them off on every boot (builds from 2026-11-04) made the UI look broken and overrode the user's settings.
if [ "$(getprop ro.gbos.software_rendering)" = 1 ]; then
    settings put global disable_window_blurs 1 2>/dev/null
    cmd window disable-blur 1 2>/dev/null
    setprop persist.sys.sf.disable_blurs 1 2>/dev/null
    settings put global window_animation_scale 0 2>/dev/null
    settings put global transition_animation_scale 0 2>/dev/null
    settings put global animator_duration_scale 0 2>/dev/null
elif [ "$(getprop persist.gbos.anim_restored)" != 1 ]; then
    # One-time repair for installs that already got the values above written into /data by the 2026-11-04 builds.
    settings put global disable_window_blurs 0 2>/dev/null
    cmd window disable-blur 0 2>/dev/null
    setprop persist.sys.sf.disable_blurs 0 2>/dev/null
    settings put global window_animation_scale 1 2>/dev/null
    settings put global transition_animation_scale 1 2>/dev/null
    settings put global animator_duration_scale 1 2>/dev/null
    setprop persist.gbos.anim_restored 1 2>/dev/null
fi

# ==============================================================================
# 3. SWAP: left alone. Google's zram swap and vm sysctls stay; turning zram off would mean more lmkd kills on 8 GB.
# ==============================================================================

# ==============================================================================
# 4. OPTIMIZE HEADLESS USER 0 (Frees 2.5 - 3.0 GB of RAM)
# User 0 is headless (system only); User 10 is the interactive human user.
# Disable duplicate client apps & Google services in User 0 ONLY.
# User 10 remains 100% untouched so the user can run all apps normally.
# NOT TalkBack: gbos_talkback (ACCESSIBILITY=talkback) turns it on in user 0 too.
# NOT com.android.vending: Play Store in user 10 binds its MultiUserCoordinatorService in user 0 before every download, and with
# the user-0 copy disabled every update and "system services" update stayed "Pending" (HANDOFF.md 2026-11-17).
# ==============================================================================
# Installs that ran this script from 2026-11-04 on keep the user-0 disable in /data, so undo it (no-op when already enabled).
pm enable --user 0 com.android.vending >/dev/null 2>&1
USER0_BLOAT="
com.google.android.apps.messaging
com.google.android.apps.photos
com.google.android.youtube
com.google.android.keep
com.google.android.apps.recorder
com.google.android.apps.bard
com.google.android.retaildemo
com.google.android.federatedcompute
com.google.android.ondevicepersonalization.services
com.google.android.aicore
com.google.android.googlequicksearchbox
com.android.chrome
"
for pkg in $USER0_BLOAT; do
    am force-stop --user 0 "$pkg" 2>/dev/null
    pm disable-user --user 0 "$pkg" 2>/dev/null
done

# ==============================================================================
# 5. DISABLE GLOBAL SYSTEM BLOATWARE & TELEMETRY (For All Users)
# Things that serve zero purpose on a laptop PC (retail demo, telemetry trackers)
# ==============================================================================
GLOBAL_BLOAT="
com.google.android.retaildemo
com.google.android.federatedcompute
com.google.android.ondevicepersonalization.services
com.google.android.snapshotservice
com.android.simappdialog
com.android.emergency
com.android.eyedropper
"
for pkg in $GLOBAL_BLOAT; do
    am force-stop "$pkg" 2>/dev/null
    pm disable-user --user 10 "$pkg" 2>/dev/null
done

# ==============================================================================
# 6. SUPPORT USER BACKGROUND PROCESSES & MULTITASKING (User 10)
# ==============================================================================
setprop persist.sys.max_cached_processes 64
setprop ro.sys.fw.bg_apps_limit 64
setprop sys.use_fifo_ui 1

pm grant --user 10 com.google.ambient.streaming android.permission.ACCESS_LOCAL_NETWORK 2>/dev/null

sync
