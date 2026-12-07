Third-party APKs bundled with gbOS86, installed with pm at boot_completed by usb/apps_install.sh
(hook.sh queues the gbos_apps_install service when this folder holds any *.apk). Each APK is
re-installed only when its sha256 changes; stamps live at /data/local/tmp/.gbos-app-<name>.sha256.
Log: gbos/logs/boot-N/apps-install.txt.

Only freely-licensed APKs belong here (the repo is public). Nothing here is a Google OS binary.

scrcpy.apk - invalid.lena.scrcpy 0.5 (versionCode 5), Apache-2.0, built and signed by F-Droid,
  from https://f-droid.org/repo/invalid.lena.scrcpy_5.apk (sha256 6cb61c956b475a410460f67ffb94fb651f1edb785551a119053d6fb0279ceb89).
  Mirrors/controls a second Android device (e.g. a phone) over Wireless ADB; needs Android 12+.
  Added because Google's built-in phone mirroring cannot pass the Pixel's hardware key attestation
  on this laptop (see HANDOFF 2026-11-29/30). This is the attestation-free alternative.

foldlink.apk - com.foldlink.app 5.0.1 (versionCode 26), GPL-3.0, by ivanrg1981, release APK as published at
  https://github.com/ivanrg1981/FoldLink/releases/tag/v5.0.1 (FoldLink-v5.0.1-release.apk, sha256
  20b0839438ba49b987ed32319abfb3ee3a8e0e2f3aefea98d61c8bb9351c838f, matching the checksum in the release notes).
  Source: https://github.com/ivanrg1981/FoldLink (GPL-3.0). Uses a phone from the laptop over Wireless ADB or USB-C
  (scrcpy-based): phone apps in resizable windows, mirroring, DeX/Desktop mode, phone audio, shared clipboard.
  The optional FoldLink Companion APK goes on the phone, not here. Added on the owner's request (2026-12-07).
