# Microsoft Surface runtime files

Copied to the stick as `gbos/surface/` (and by the installer to the internal disk).

| File | What |
|---|---|
| `iptsd-run.sh` | started by the `gbos_iptsd` service in `hook.sh`; finds known Surface IPTS hidraw nodes (SL7 touchpad `045E:0C9F`, SP5/SP6 touchscreen `045E:001F` / `1B96:001F` / `045E:0020`, SL3 touchscreen `045E:0984`) and keeps `iptsd` running on them. Exits by itself on other laptops. |
| `iptsd.conf` | Surface Laptop 7 touchpad calibration for the alex-lentz iptsd fork + LiftGraceMs patch |
| `iptsd-surface-pro-5.conf`, `iptsd-surface-laptop-3.conf` | `iptsd` touchscreen presets for Surface Pro 5 / 6 and Surface Laptop 3 |
| `Vendor_045e_Product_0c9f.idc` | Android Input Device Configuration for the virtual multitouch uinput touchpad device |
| `surface-camera.sh` | started by the `gbos_camera` service in `hook.sh`; dispatches to `ipu3-camera.sh` on Intel IPU3 CIO2 tablets (`8086:9d32` / `8086:1919`), `ipu6-camera-bridge.sh` on the Latitude 7320, or starts `surface-webcam` on the Surface Laptop 7 |
| `ipu3-camera.sh` | Intel IPU3 CIO2 camera launcher (Surface Pro 4/5/6/7): loads `v4l2loopback` (`video_nr=42,43` at `1920x1080`), supervises `ipu3-webcam` for front (`0408:4052`, `FACING_FRONT`) and rear (`1209:0001`, `FACING_BACK`), and registers the rear camera in `internal_usb_camera_info.txtpb` |
| `fake_uvc_desc.bin`, `latitude_fake_uvc_desc*.bin`, `latitude_rear_fake_uvc_desc*.bin` | UVC binary descriptors presented to Android USB camera HAL |
| `sleep-guard.sh` | started by the `gbos_sleep_guard` service in `hook.sh`; monitors lid state, prevents s2idle freezes, and manages power profiles |
| `iptsd`, `iptsd-check-device` | static binaries, **not committed**: built by `tools/build_surface_tools.sh` (alex-lentz/iptsd, a fork of linux-surface/iptsd with Surface Laptop 7 support, plus `tools/iptsd/0004-...patch`) |
| `surface-webcam` | static binary, **not committed**: built from `kernel/surface-webcam.c` by `tools/build_surface_tools.sh`. Bridges raw IPU7 CSI-2 sensor to v4l2loopback with dynamic scaling, center crop (4:3 / 16:9), and on-demand sensor power gating |
| `ipu3-webcam` | static binary, **not committed**: built from `kernel/ipu3-webcam.c` by `tools/build_surface_tools.sh`. Bridges raw 10-bit packed IPU3 CIO2 sensors (`OV5693` front, `OV8865` rear + `DW9719` AF) to `v4l2loopback` `YUYV` 1080p with on-demand per-session streaming |

Credit: the iptsd fork is alex-lentz's; the calibration, the `LiftGraceMs` patch and touchpad research come from nierdal's write-up in linux-surface/linux-surface issue #1710.
