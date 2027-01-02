# Enabling the Intel IPU7 / IPU7.5 Webcam

Guide for building and installing the userspace camera pack (`gbos/ipu7hal/root.tgz`) required for MIPI CSI-2 webcams on Intel Core Ultra Series 2 (**Lunar Lake** `8086:645d`, **Panther Lake** `8086:b05d`) laptops such as the Dell XPS 13 9350 (`OV02C10` + Lattice USBIO/CVS).

---

## Why a Separate Local Build Is Needed

The kernel drivers (`intel-ipu7`, `intel-ipu7-isys`, `intel-ipu7-psys`, `intel_cvs`, `usbio`, `ov02c10`, `v4l2loopback`) and boot bridge (`usb/ipu7hal/ipu7-camera-bridge.sh`) are open-source and included in `gbOS86` images/updates.

However, Intel's ISP userspace libraries (`intel/ipu7-camera-bins`) are proprietary binaries and are **not committed to git** or shipped in public OTA releases. Building `usb/ipu7hal/root.tgz` locally takes ~2 minutes with Docker and only needs to be done once.

---

## 1. Build `usb/ipu7hal/root.tgz`

On a Linux or macOS host with Docker installed, from the root of your `gbos-x86` checkout:

```sh
sh tools/build_ipu7hal.sh
```

What this produces:
- Fetches Intel's `ipu7-camera-bins` and compiles `intel/ipu7-camera-hal` (`ipu7x`) + `tools/ipu7_v4l2_feeder.cpp` for baseline `x86-64` (no AVX-512) with an in-process `CameraShm` stub (Android kernels disable `CONFIG_SYSVIPC`).
- Packs the minimal glibc chroot and `ipu7_v4l2_feeder` binary into **`usb/ipu7hal/root.tgz`** (~15–20 MB).

---

## 2. Install onto a Running `gbOS86` Laptop (or USB Stick)

### Option A — Push over ADB to an installed `gbOS86` laptop

```sh
adb push usb/ipu7hal/root.tgz /sdcard/Download/ipu7hal-root.tgz
adb shell su -c '
  mkdir -p /dev/gbos-rw/stick/gbos/ipu7hal
  cp -f /sdcard/Download/ipu7hal-root.tgz /dev/gbos-rw/stick/gbos/ipu7hal/root.tgz
  rm -f /sdcard/Download/ipu7hal-root.tgz
  sync
'
```

### Option B — Copy directly onto a USB stick or dual-boot `GBOSSYS` partition

Copy `usb/ipu7hal/root.tgz` to **`gbos/ipu7hal/root.tgz`** on the `GBOS` / `GBOSSYS` FAT32 partition (next to `gbos/ipu7hal/ipu7-camera-bridge.sh`).

### Option C — Include it automatically when building a USB image

Once `usb/ipu7hal/root.tgz` exists in your checkout, running `./build.sh` or `tools/make_gbos86_image.sh` automatically packages it into the image, and the installer copies `gbos/ipu7hal/` to `GBOSSYS` during installation or Menu 1 updates.

---

## 3. Reboot and Verify

Reboot the laptop. At boot, `usb/hook.sh` automatically detects the Intel IPU7 PCI device (`8086:645d` or `8086:b05d`) and starts `service gbos_ipu7_camera` (`ipu7-camera-bridge.sh`) whenever `gbos/ipu7hal/root.tgz` is present.

Verify over `adb shell` (or a local root shell):

```sh
su -c '
  ls -l /dev/video42 /dev/ipu7-psys0
  dmesg | grep -iE "ipu7|ov02c10|intel_cvs|v4l2loopback" | tail -n 20
'
```

Expected behavior:
- `/dev/video42` (`v4l2loopback`) and `/dev/ipu7-psys0` exist.
- Opening the Camera app (or Chrome / Meet) starts `ipu7_v4l2_feeder` on demand (`1280x720@30` YUYV) in a forked child process.
- Closing the camera stops the feeder, releases `intel_cvs`, and turns the hardware privacy LED off within ~1 second (`0%` idle CPU).

---

## 4. Persistence Across OTA System Updates

Public OTA system updates from `gbOS86` Updater do not ship `ipu7hal/root.tgz`. They leave the one on your laptop in place, so the webcam keeps working ([Files of your own](./system-update.md#files-of-your-own)).

An older updater still deletes it. To see which one your laptop has:

```sh
su -c 'grep -c ^SU_OWN= /postinstall/gbos/sysupdate.sh'
```

`1`: nothing to do. `0`: the next update deletes the pack once more, so:

1. Back up `root.tgz` on `/data` (untouched by system updates):
   ```sh
   su -c 'mkdir -p /data/gbos-persist && cp -f /dev/gbos-rw/stick/gbos/ipu7hal/root.tgz /data/gbos-persist/ipu7hal-root.tgz'
   ```
2. After installing the update, restore it:
   ```sh
   su -c 'mkdir -p /dev/gbos-rw/stick/gbos/ipu7hal && cp -f /data/gbos-persist/ipu7hal-root.tgz /dev/gbos-rw/stick/gbos/ipu7hal/root.tgz && sync'
   ```

To disable the IPU7 camera bridge without deleting `root.tgz`, add `CAMERA_IPU7=0` to `gbos/gbos.cfg`.
