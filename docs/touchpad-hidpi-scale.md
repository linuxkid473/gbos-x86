# HiDPI Touchpad Pointer & Scroll Scaling

Guide for `TOUCHPAD_POINT_SCALE` and `TOUCHPAD_SCROLL_SCALE` in `gbos.cfg`, plus the post-login pointer speed re-assertion added alongside them.

---

## What These Settings Are For

Android's `libgestures` touchpad stack scales cursor movement and two-finger scrolling in raw pixels. On high-DPI laptop panels (such as `2880x1800` or `3200x2000`), the default `1.0` scale can feel sluggish even with the Android Touchpad pointer speed slider turned up.

Two opt-in `gbos.cfg` settings (both default to `1.0`, meaning unmodified stock behavior) address this:

- **`TOUCHPAD_POINT_SCALE`**: Sets `gestureProp.Point_X_Out_Scale` and `gestureProp.Point_Y_Out_Scale` in each internal touchpad's generated `.idc` file (`/data/system/devices/idc/Vendor_<vid>_Product_<pid>.idc`), multiplying pointer travel distance.
- **`TOUCHPAD_SCROLL_SCALE`**: Sets `gestureProp.Scroll_X_Out_Scale` and `gestureProp.Scroll_Y_Out_Scale` in the same `.idc` file, multiplying two-finger scroll distance. Setting this equal to `TOUCHPAD_POINT_SCALE` gives 1:1 parity between cursor speed and scroll speed.

### Why `TOUCHPAD_SCROLL_SCALE` Patches `libinputflinger.so` at Boot

In Android 17, `TouchpadInputMapper::reconfigure()` inside `/system/lib64/libinputflinger.so` unconditionally resets `Scroll X Out Scale` and `Scroll Y Out Scale` back to `1.0` after loading the `.idc` file.

When `TOUCHPAD_SCROLL_SCALE` is set to a value other than `1.0`, stage0 (`usb/hook.sh`) runs `usb/installer/bin/patch_inputflinger_scroll` on a temporary copy of `/new/system/lib64/libinputflinger.so` and bind-mounts the patched copy into place. The patch replaces only those two `1.0` reset calls with `NOP`s and leaves the file untouched if the expected instruction sequences do not match uniquely.

### Post-Login Pointer Speed Re-Assertion

On some boots, `libgestures` remains on the lock-screen user's (user `0`) pointer acceleration curve after sign-in even though `InputManager` logs the logged-in user's `touchpad_pointer_speed`. Once after login, `gbos_touchpad_reassert` in `usb/optimize.sh` steps the active user's `touchpad_pointer_speed` by one notch and back (matching what moving the Settings slider does) so the user's curve takes effect immediately. Set `TOUCHPAD_DEFAULTS=0` in `gbos.cfg` to disable this behavior.

---

## How to Enable It

### Option 1: Using the gbOS86 Updater App (Installed System)

1. Open **gbOS86 Updater** -> **Settings** -> **Experimental** -> **Boot options**.
2. Under **Input**, set:
   - **Touchpad pointer scale** (`TOUCHPAD_POINT_SCALE`)
   - **Touchpad scroll scale** (`TOUCHPAD_SCROLL_SCALE`)
   Available UI choices: `1.0x (default)`, `1.5x`, `2.0x`, `2.5x`, `3.5x`, `4.0x`, `4.5x`, `6.0x`.
3. **Reboot** for the new `.idc` file and `libinputflinger.so` bind-mount to take effect.

### Option 2: Editing `gbos.cfg` Directly

Edit `gbos/gbos.cfg` on the `GBOS` USB stick or `GBOSSYS` partition (from a running `gbOS86` root shell, this is `/dev/gbos-rw/stick/gbos/gbos.cfg`):

```ini
TOUCHPAD_POINT_SCALE=4.0
TOUCHPAD_SCROLL_SCALE=4.0
```

Save the file (`sync` if editing from a shell) and **reboot**.

> **Choosing a value:** On a `2880x1800` panel, `3.5` or `4.0` is a good starting point; on `1920x1080` or `2256x1504`, `1.5`–`2.5` is usually enough. Fine-tune cursor speed afterward in Android **Settings -> System -> Touchpad -> Pointer speed**.

### Disabling

Set both options back to `1.0` (or comment them out in `gbos.cfg`) and reboot.

---

## Verification & Logs

- **Boot log (`gbos/logs/boot-N/`)**:
  - `hook: touchpad <vid>:<pid>: IDC queued via /dev/gbos-idc (point=... scroll=...)`
  - `hook: libinputflinger.so scroll-scale clobber patched (TOUCHPAD_SCROLL_SCALE=...)`
- **Live check (`adb shell` / root shell)**:
  ```sh
  su -c 'cat /data/system/devices/idc/Vendor_*_Product_*.idc'
  su -c 'dumpsys input | grep -E "Out Scale|Pointer Accel Curve"'
  su -c 'dmesg | grep gbos-touchpad'
  ```
