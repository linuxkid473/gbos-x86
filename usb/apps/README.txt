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

gbos86-keytest.apk - org.gbos86.keytest (lab channel only): checks that Keystore keys bound to the screen-lock PIN/password
  work with soft_gk and the software KeyMint. Built from tests/keytest-app on main (tests/keytest-app/build.sh), signed with a
  throwaway test key. Open "gbOS86 Key test", tap Run, enter the PIN twice; logcat tag gbos-keytest, RESULT KEYTEST_PASS.
