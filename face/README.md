# gbos_face — Experimental IR Face Unlock HAL (AIDL V5)

Experimental `android.hardware.biometrics.face.IFace/default` HAL (AIDL V5, hash `e6029311951274040efcf19821646c9166f30810`) for the Microsoft Surface Pro 9 ST **VD55G0** (`SMO55F0`) monochrome IR camera on Intel IPU6 ISYS.

Requires the kernel IR camera driver support from PR #187 (`vd55g`, `ipu-bridge`, `intel-ipu6-isys` mono formats, `intel_skl_int3472_discrete`).

## Security Model

- Declared **`SensorStrength::WEAK` (Class 2)**, `SENSOR_ID=1`, `SENSOR_TYPE_IR=2`.
- Unlocks the lock screen and `BIOMETRIC_WEAK` prompts; **never** releases hardware auth-bound Keystore keys (`authenticate` returns an empty `HardwareAuthToken` and `getAuthenticatorId` returns `0`).
- Only `system_server` (`uid == 1000`) may call into the HAL.
- `enrollWithOptions` and `resetLockout` verify a fresh `soft_gk` password `HardwareAuthToken` (HMAC-SHA256, nested `Timestamp` parcelable, 10-minute TTL; enroll also requires a live HAL-issued challenge).
- Lockout is persisted: 30 s timed lockout every 5 consecutive failed attempts, permanent lockout after 20.
- **IR strobe liveness gate**: captures paired strobe-ON / strobe-OFF `644x604 Y10` frames using manual exposure + central-ROI auto-exposure (`p95` target `120–225/255`) and requires `mean_on - mean_off >= 12.0` (`mean_on >= 20.0`).
- **Privacy LED**: toggles `/sys/class/leds/SMO55F0_00::privacy_led/brightness` during active capture (chowned to `system:system` on `post-fs-data`).

## Inference Pipeline (ONNX Runtime C API)

Models are **not** committed to git; `face/fetch_models.sh` downloads them into `build/face_models/` (gitignored):

| Component | Source / License | Size | Role |
|---|---|---|---|
| ONNX Runtime `1.20.0` (Android `x86_64`) | Maven Central / MIT | ~19 MB | Dynamic runtime (`dlopen`) with zero `libc++` dependency |
| `face_detection_yunet_2023mar.onnx` | OpenCV Zoo / MIT | ~227 KB | Face detection + 5 landmarks (`[1,3,640,640]`, multi-orientation/scale fallback) |
| `face_recognition_sface_2021dec_int8.onnx` | OpenCV Zoo / Apache-2.0 | ~9.4 MB | 128-D face embedding on Umeyama-aligned `[1,3,112,112]` |
| `ocec_s.onnx` | PINTO0309/OCEC / MIT | ~483 KB | Per-eye openness check (`[2,3,24,40]`, local min/max normalized) |

- **Multi-subtemplate enrollment**: single stock Android 17 enrollment captures 4 consecutive valid frames (`remaining: 3 -> 2 -> 1 -> 0`, 450 ms apart) under one `faceId`; authentication takes the highest cosine similarity (threshold `0.40`).
- **Require eyes open (`REQUIRE_ATTENTION`)**: when enabled in Settings, accepts OCEC-S when `(single >= 0.15 && mean >= 0.20) || (max >= 0.25)` (tolerates single-eye IR shadowing at an angle while still rejecting closed eyes), with one 150 ms blink retry before returning `AcquiredInfo.POOR_GAZE`.

## Build & Test

1. Place image-matched Android libraries (`libc.so`, `libm.so`, `libdl.so`, `libbinder_ndk.so`, `liblog.so`, `libcrypto.so`) in `build/libs/`.
2. Download runtime + models:
   ```sh
   sh face/fetch_models.sh
   ```
3. Build `usb/gbos_face` and run host policy unit tests (inside `gbos-kbuild` with `clang-r584948b`):
   ```sh
   CLANG_DIR=/build/inputs/clang-r584948b LIB_DIR=../build/libs OUTPUT=../usb/gbos_face sh face/build.sh
   ```
4. At runtime, deploy `usb/gbos_face` to `/postinstall/gbos/gbos_face` and the runtime + `.onnx` files to `/postinstall/gbos/face_models/`. Controlled by `FACE_UNLOCK=1` in `usb/gbos.cfg` and auto-gated on `SMO55F0`.
