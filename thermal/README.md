# Open thermal HAL

`android.hardware.thermal.IThermal/default` (AIDL version 3, what the Lapis image declares), written from AOSP's public
`hardware/interfaces/thermal/aidl` and the kernel's sysfs thermal documentation. It replaces Google's
`android.hardware.thermal-service.pixel` when `THERMAL_HAL=1` is set in `usb/gbos.cfg`. On by default (since 2026-12-06; a stick without the binary keeps Google's HAL). `./build.sh` (the "Open-Source Reimplementation (Alpha)" question in the build menu, default yes; `--no-open-source-alpha` or `GBOS_OPEN_SOURCE_ALPHA=0` opts out) downloads the prebuilt binary from release `thermal-r1` (pinned sha256 in `build.sh`; `GBOS_THERMAL_BUILD=1` builds it with `thermal/build.sh` instead, fetching the NDK after asking) and sets `THERMAL_HAL=1` (or `0` when opted out) in that image.
**Not tested on hardware.** Clean room: nothing here comes from Google's binaries, only the image's file names and VINTF manifest.

What it does: reads `/sys/class/thermal/thermal_zone*` (temperature, trip points) and `cooling_device*` (fans, `Processor`).
The kernel's passive/hot/critical trip points become the LIGHT/EMERGENCY/SHUTDOWN levels; a zone with no usable trip points
gets fixed defaults (see `zones.cpp`). With no zones it answers with empty lists, logs one line, and polls nothing.
It never throttles anything; Android's own ThermalManager only reads from it. Callbacks (`registerThermalChangedCallback`) are
served by a 10 s poll that runs only while a client is registered.

| File | What |
|---|---|
| `zones.h`, `zones.cpp` | sysfs reading and level logic, no Android code |
| `thermal_hal.cpp` | the Binder service (NDK backend) |
| `binder_platform.h` | prototypes of the 3 platform-only libbinder_ndk calls the NDK has no headers for (declared weak, checked at start) |
| `aidl/` | AOSP's frozen thermal AIDL, version 3 (Apache-2.0, unmodified) and its `.hash` |
| `fetch_ndk.sh` | downloads the NDK r27d (about 660 MB), checks the SHA-1, unpacks into `~/Android/ndk` |
| `build.sh` | builds `usb/gbos_thermal_hal` in the `gbos-android-build` Docker image (NDK + the SDK's `aidl` compiler) |
| `qemu_test.sh`, `qemu_init.sh`, `test_client.cpp`, `test_props.c` | QEMU smoke test of the real Binder service with Google's system/vendor images (local only, `lapis/parts`): boots the repo kernel, runs Android's servicemanager + this HAL in a chroot, calls IThermal over Binder. Several minutes the first time (emulated x86), under a minute after |
| `test.sh`, `test_zones.cpp` | host test of `zones.cpp` against fake `/sys/class/thermal` trees (any C++17 compiler) |

How the hook wires it (`usb/hook.sh`, `gbos_thermal_hal_select` / `gbos_thermal_hal_hide_google`): a `gbos_thermal_hal` service
in `gbos.rc` with `seclabel u:r:hal_thermal_default:s0` (like `soft_gk`), and Google's `android.hardware.thermal-service.pixel.rc`
emptied by a bind mount so only one HAL registers. `tools/test_thermal_hal_hook.sh` tests that wiring.

Check on a boot (stick, `logs/boot-N/`): `stage0-dmesg.txt` has `hook: thermal HAL: open gbos_thermal_hal selected`; logcat has
tag `gbos-thermal-hal` ("N thermal zone(s) ..." or "no readable thermal zones"), and `dumpsys thermalservice` lists the sensors.
Compare with Google's HAL by booting once with `THERMAL_HAL=0`.
