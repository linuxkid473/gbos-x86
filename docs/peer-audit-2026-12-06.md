# Peer project audit (2026-12-06)

Similar projects on GitHub, and what we could import into gbOS86. Read from each project's README
(not their code, not tested here). "We have" was checked by grepping this repo.

## Projects looked at

| Project | What it is | Stars |
|---|---|---|
| [alesimula/project-churro](https://github.com/alesimula/project-churro) | Googlebook OS → generic x86 UEFI image. Intel, AMD, NVIDIA (nouveau), Haswell+ via its own `vex-emulate` kernel patch | 52 |
| [danbyumagic/gbrunch](https://github.com/danbyumagic/gbrunch) | Googlebook OS on Intel laptops via a Debian "toolbox" USB; one HP (Meteor Lake) tested | 103 |
| [akari-sora/googlebook-anywhere](https://github.com/akari-sora/googlebook-anywhere) (main repo on GitLab) | Googlebook OS on Acer Spin 714 (KANO) Chromebooks, A/B slots, keep-data updater | 7 |
| [merckhung/googlebook_image_rebuilder](https://github.com/merckhung/googlebook_image_rebuilder) | Googlebook OS rebuilt for ASUS CX34/CX54 and LG 15U50U | 20 |
| [skylartaylor/gbos-vm](https://github.com/skylartaylor/gbos-vm) | Googlebook OS (ARM) in a GPU-accelerated VM on Apple Silicon | 274 |
| [Giovix64/googlebook-nabu](https://github.com/Giovix64/googlebook-nabu) | Googlebook OS on Xiaomi Pad 5 (ARM) | 21 |
| [mateusseiboth/android_device_pc_x86_64](https://github.com/mateusseiboth/android_device_pc_x86_64) ("CapivaOS") | **LineageOS 24 (Android 17) for x86_64 PCs**, Googlebook-style desktop, Mesa, own installer + updater | 481 |
| [BlissRoms-x86](https://github.com/BlissRoms-x86) / [Android-Generic](https://github.com/Android-Generic) | BlissOS and Android-Generic (LineageOS/AOSP based x86 builds): Mesa, VA-API, iptsd, ALSA UCM, firmware | — |
| [supremegamers](https://github.com/supremegamers) | Prebuilt libhoudini, libndk_translation, Widevine L3 for x86 Android | — |
| [waydroid](https://github.com/waydroid/waydroid), [casualsnek/waydroid_script](https://github.com/casualsnek/waydroid_script) | Android in a container on Linux; script adds houdini/ndk_translation | 12.6k |

## Worth importing (most useful first)

| # | Idea | From | What it would fix here | Effort |
|---|---|---|---|---|
| 1 | **BoringSSL built from source** for Haswell+ (system + vendor copies replaced, APEX copies bind-mounted; exports checked against the image) | Churro `crypto/`, `features/crypto-generic` | Our `libcrypto` patches are hash-pinned binary edits, so every new Google build disables them until `port_build.sh` regenerates them. A source build has no SHA-NI/VAES/GFNI paths at all, so less emulation too | Medium |
| 2 | **Google's own update catalog** `dl.google.com/dl/edgedl/device/recovery/production_recovery.json` | rebuilder `base/recoveries.json`, anywhere `check-updates.py` | `tools/check_new_build.sh` scrapes aluminium-os.com and cros.tech (third parties that lag). The JSON is Google's and lists every build with URL, size and hash | Small |
| 3 | **Apply Google's delta OTA to the clean recovery image** (`ota-check.sh` / `ota-update.sh`, uses Google's own update code) | Churro `tools/updater/` | A new Google build currently means a 7.7 GB download; a delta is much smaller. Feeds `porting.md` | Medium |
| 4 | **Mesa `hasvk` (Vulkan) / `crocus` for Haswell and Broadwell iGPUs** | Churro `features/gfx-mesa`; LineageOS PC (incl. Mesa BLORP fix for old Intel, mesa#15435) | `hook.sh` sends Gen 7.5/8 GPUs to SwiftShader (CPU drawing). We already cross-build RADV (`tools/radv-android`); hasvk is the same Mesa build with another driver | Medium |
| 5 | **minigbm rebuilt from source** with amdgpu/nouveau/any-Xe backends (Lineage PC: `gbm_mesa` + AIDL allocator, aligned NV12/YV12 strides) | Churro `gfx-minigbm`, Lineage PC `external_minigbm` | We patch Google's binary (komeda backend answers to `amdgpu`). A real backend may fix the AMD red-square pointer and video/camera stride problems | Medium |
| 6 | **nouveau + NVK** for NVIDIA machines with no iGPU | Churro `gpu-nouveau` | NVIDIA is listed as not covered | Medium, no test hardware |
| 7 | **VA-API hardware video decode** (Mesa radeonsi video; Intel media-driver + ffmpeg Codec2 plugins) | Churro, Android-Generic (`hardware_intel_common_media-driver`, `external_stagefright-plugins`) | HEVC clips fail in Photos on AMD (software HEVC decoder). Check first what Google's own Intel codec HAL does on Gen9 | Large |
| 8 | **Dark-wake filter** (`gbos_wakefilter.ko`: drops the power-button `KEY_WAKEUP` sent on every dark wake from s2idle) | googlebook-anywhere | Screen lighting up by itself after lid close. Check `sleepdiag` logs on the 7320 for this pattern before importing | Small |
| 9 | **Full boot test in QEMU at build/release time** (boot to Android, framework boot completed, no system_server restarts) | anywhere `builder/build.sh`, rebuilder `--boot-check`, Churro `tools/qemu-test.sh` | Ours test the ISA emulator and SwiftShader, not a whole boot. Would catch a broken `hook.sh` before a stick test | Medium |
| 10 | **Secure Boot via shim + MOK** (signed GRUB/kernel, user enrolls key in MokManager) | LineageOS PC `iso/build_iso.py` | Users must turn Secure Boot off today; dual-boot users with BitLocker would prefer not to | Medium |
| 11 | **Touchpad defaults**: learn the real pad size when the driver reports a smaller one, tap-drag on, bottom-right corner = right click | Churro (`--stock-touchpad` to keep Google's) | Common complaints on non-Google touchpads | Small |
| 12 | **Live boot log on screen** instead of the boot animation (`pc-bootlog`), plus a "debug" boot entry that halts on errors | LineageOS PC, Churro | Helps users with a black screen send something useful | Small |
| 13 | **Power HAL**: PL1/PL2 limits, fan curves, turbo, idle states, "touchpad/NIC don't wake the PC" | LineageOS PC `power/` | We have charge limit and thermal config; the rest is new. Mostly settings UI work | Large |
| 14 | **Linux apps as Android windows** (Wayland compositor app, `pc-containerd`) | LineageOS PC `PcWayland`, `PcTerminal` | Alternative while the AVF Linux Terminal VM does not boot | Large |
| 15 | **Grow userdata to the end of the stick / reflash keeping data from Windows** (`grow-data.bat`, `flash-keep-data.bat` via usbipd) | Churro | Looper image users with bigger sticks | Small |

Smaller items: Silead touchscreen firmware for cheap tablets (Android-Generic `vendor_silead_proprietary_firmware`),
ALSA UCM configs (Android-Generic `external_alsa-ucm-conf`) for more SOF machines, Churro's `check-sepolicy.sh`
(only matters if we ever run SELinux enforcing).

## Status (2026-12-06)

Small items done (host-tested, not yet on the laptop): #2 Google's catalog in `tools/check_new_build.sh`, #11 touchpad
defaults (`TOUCHPAD_DEFAULTS`; the pad-size learning half is not done: it needs a static helper with its own SELinux domain,
and no machine on our list has the problem), #15 growing a persistent stick's data partition at start (`DATA_GROW`;
reflashing with data kept is already covered by system updates), and the ARM `NATIVE_BRIDGE` option. #8 (dark-wake filter)
was checked against the 7320's logs and is not needed there. #12 (live boot log) was left out on request.

#1 BoringSSL from source: done, host-tested. `tools/boringssl-android/build.sh` builds upstream commit e2da59b2d (the one
Google's build 16833189 was made from; exports match exactly) for x86-64-v3 with the AOSP flags and FIPS module.
`qemu_test.py` (Haswell CPU model, Google's own system image): `boringssl_self_test64` passes, 1943/1943 `crypto_test` tests
pass. `port_build.py` ships it as `usb/patched/libcrypto.so` for system, vendor and all 10 x86_64 APEX copies. Not yet booted
on hardware.

#3 Google delta OTA: done. `tools/ota_check.py` asks Google's update server (check-in with fingerprint, build time and
device only; no IMEI/MAC/serial, owner's decision), `tools/ota_apply.py` applies the package with AOSP's `ota_extractor`.
Follow-up: the Updater app uses Google's delta too (`GoogleDelta.java`, a signed `gbos86-google-delta.feed` from
`tools/google_delta_feed.py`, runtime `usb/installer/ota`), ~120 MB instead of the 7.7 GB recovery image, full image as fallback.
PC-tested end to end (`tools/test_google_delta.sh`), not on the laptop.
First real use: a 120 MB delta turned 16833189 into 17068098 (CL3B.260622.301.R2, patch 2026-12-01; not yet in the recovery
catalog), all six partitions matching the payload's hashes, in 2 minutes. `tools/check_new_build.sh` asks the update server too.

#4 Mesa for Haswell/Broadwell: hasvk (Vulkan) done, host- and QEMU-tested only; no Gen 7.5/8 machine has run it. `VK=intel_hasvk
tools/radv-android/build.sh` builds it; `hook.sh` picks it over SwiftShader when i915 drives a pre-Gen 9 GPU (`GPU_VULKAN`).
crocus (GL) is not needed: Google's image draws GL through ANGLE on Vulkan.

#5 minigbm from source: skipped (owner's decision, 2026-12-06). Google's `libminigbm_gralloc.so` exports a C++ API (175 symbols,
`std::__1` types) that their allocator service, mapper and gralloc module call directly, so it cannot be swapped alone; it
would mean rebuilding the whole gralloc stack (AIDL allocator service, mapper, gralloc module), and minigbm's AMD backend needs
Mesa's radeonsi DRI driver. Nothing of it is testable without AMD hardware, the AMD desktop already works with RADV and the
patched gralloc, and none of the open AMD bugs is known to be a gralloc problem.

#9 Full QEMU boot test: done. `tools/qemu_boot_test.py` builds a looper image from `usb/` (with `virtio-gpu.ko` built for the
shipped kernel by `kernel/qemu-gpu/build.sh`, only in the test's copy), boots it in QEMU/KVM as an NVMe disk and reads the guest's
own logs on GBOSSYS until `sys.boot_completed=1`. First run (kernel #70, Google build 16833189): Google's desktop in 90 s, hook chose
SwiftShader on virtio-gpu by itself, all 5 patches bound. Needs ~5 GB RAM for the guest (8 GB OOM-killed on a 7 GB WSL).

## Already done here (no import needed)

Firmware-updater lockdown (flashrom/fwupd/gscutil; `tools/test_firmware_lockdown.sh`), software KeyMint/Gatekeeper,
in-kernel instruction emulation, panel density, RADV for AMD, iptsd for Surface, zram, charge limit, sleep diagnostics,
our own signed update channel (Updater app). Own-AVB-key re-signing (anywhere, rebuilder) isn't needed: stage0 mounts
the partitions itself.

## ARM apps on x86

Nothing to import: Google's image already has both ARM translators.

- **libhoudini** (Intel, closed): the image's default (`ro.dalvik.vm.native.bridge=libhoudini.so`).
- **libndk_translation / Berberis** (Google): also in the image. `hook.sh` switches to it on AMD CPUs, where Houdini
  fails to start (around line 1815). LineageOS PC ships this one, arm64 only.

Possible small addition: a `NATIVE_BRIDGE=houdini|ndk` option in `gbos.cfg` so an Intel user can try Berberis when one
ARM app fails under Houdini. (Box64 and FEX go the other way, x86 on ARM, so they don't help.)
