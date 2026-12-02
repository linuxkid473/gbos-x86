#!/bin/sh
# Unit & integration tests for the Intel IPU3 CIO2 camera bridge:
#   - kernel/ipu3-webcam.c (10-bit 25-pixel/32-byte row unpacker, V4L2 step quantization, 180-deg rotation)
#   - usb/surface/surface-camera.sh (PCI 8086:9d32/1919 dispatch to ipu3-camera.sh vs Surface Laptop 7 IPU7 guard)
#   - usb/surface/ipu3-camera.sh (async ueventd node wait, fake UVC sysfs + physical_location, FACING_BACK 1209:0001 table)
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
W=$(mktemp -d "${TMPDIR:-/tmp}/ipu3test.XXXXXX")
trap 'rm -rf "$W"' EXIT HUP INT TERM

n=0; fail=0
ok()  { n=$((n + 1)); echo "ok  $1"; }
bad() { n=$((n + 1)); fail=$((fail + 1)); echo "FAIL $1"; }

sh -n "$ROOT/usb/surface/ipu3-camera.sh" "$ROOT/usb/surface/surface-camera.sh" \
      "$ROOT/tools/build_surface_tools.sh" "$ROOT/usb/hook.sh" \
    && ok "shell syntax valid across IPU3 & Surface scripts" || bad "shell syntax error"

# 1. C unit tests inside gbos-kbuild when docker image is present
if command -v docker >/dev/null 2>&1 && docker image inspect gbos-kbuild >/dev/null 2>&1; then
    if docker run --rm --network none -v "$ROOT:/repo:ro" -w /repo gbos-kbuild \
        sh -c 'gcc -O2 -Wall -Wextra -Werror -o /tmp/test-ipu3 tools/test_ipu3_camera.c -lm && /tmp/test-ipu3 &&
               gcc -O3 -Wall -Wextra -Werror -static -o /tmp/ipu3-webcam kernel/ipu3-webcam.c -lm' >/dev/null; then
        ok "ipu3-webcam.c compiles (-Wall -Wextra -Werror, static) and passes C unit tests"
    else
        bad "ipu3-webcam.c C unit test or static build failed"
    fi
else
    echo "skip C compile check (docker image gbos-kbuild not present)"
fi

# 2. surface-camera.sh dispatch: PCI 8086:9d32 dispatches to ipu3-camera.sh; non-SL7 Surface without IPU3 exits cleanly
mkdir -p "$W/pci_ipu3/0000:00:14.3" "$W/pci_none/0000:00:02.0"
printf '0x8086\n' > "$W/pci_ipu3/0000:00:14.3/vendor"
printf '0x9d32\n' > "$W/pci_ipu3/0000:00:14.3/device"
printf '0x8086\n' > "$W/pci_none/0000:00:02.0/vendor"
printf '0x5917\n' > "$W/pci_none/0000:00:02.0/device"
printf 'Surface Pro 6\n' > "$W/dmi_sp6"
printf '#!/bin/sh\necho "dispatched boot=$1" > "%s/dispatched"\n' "$W" > "$W/fake_ipu3.sh"
chmod +x "$W/fake_ipu3.sh"

GBOS_DMI_PRODUCT_FILE="$W/dmi_sp6" GBOS_PCI_SYS="$W/pci_ipu3" GBOS_IPU3_SCRIPT="$W/fake_ipu3.sh" \
    sh "$ROOT/usb/surface/surface-camera.sh" 7
grep -qx 'dispatched boot=7' "$W/dispatched" 2>/dev/null \
    && ok "surface-camera.sh dispatches PCI 8086:9d32 to ipu3-camera.sh" \
    || bad "surface-camera.sh did not dispatch IPU3 device"

rm -f "$W/dispatched"
GBOS_DMI_PRODUCT_FILE="$W/dmi_sp6" GBOS_PCI_SYS="$W/pci_none" GBOS_IPU3_SCRIPT="$W/fake_ipu3.sh" \
    sh "$ROOT/usb/surface/surface-camera.sh" 7 > "$W/non_sl7.out" 2>&1
[ ! -s "$W/non_sl7.out" ] && [ ! -e "$W/dispatched" ] \
    && ok "surface-camera.sh does not run SL7 IPU7 path on Surface Pro 6 without IPU3" \
    || bad "surface-camera.sh ran SL7 path on SP6: $(cat "$W/non_sl7.out")"

# 3. Source ipu3-camera.sh helper functions and verify async video node wait, fake UVC sysfs, and FACING_BACK table
mkdir -p "$W/dev" "$W/vsys/video42" "$W/vsys/video43"
printf 'Surface_Front_Camera\n' > "$W/vsys/video42/name"
printf 'Surface_Rear_Camera\n' > "$W/vsys/video43/name"
cat > "$W/camera_info.txtpb" <<'EOF'
use_hardware_jpeg_decoder: false
camera_modules {
  key: "0408:4052"
  value {
    facing: FACING_FRONT
  }
}
EOF

(
    GBOS_IPU3_LIB_ONLY=1 GBOS_SKIP_BIND_MOUNT=1 GBOS_VIDEO_SYS_ROOT="$W/vsys" \
        CAMERA_INFO="$W/camera_info.txtpb" GBOS_IPU3_POLL_SLEEP=0.05 \
        . "$ROOT/usb/surface/ipu3-camera.sh"

    # Simulate ueventd creating video42 asynchronously after 0.1 s
    ( sleep 0.1; : > "$W/dev/video42" ) &
    ensure_video_node 42 "$W/dev" "$W/vsys"

    expose_uvc 42 "$ROOT/usb/surface/latitude_fake_uvc_desc.bin" "$W/front_fake" 0408 4052 front "Surface Front Camera" >/dev/null
    expose_uvc 43 "$ROOT/usb/surface/latitude_rear_fake_uvc_desc.bin" "$W/rear_fake" 1209 0001 back "Surface Rear Camera" >/dev/null
    add_rear_facing "$W/rear_fake" >/dev/null
)

[ -e "$W/dev/video42" ] && ok "ensure_video_node waits for asynchronous ueventd node creation" || bad "ensure_video_node failed"
grep -qx 'PRODUCT=408/4052/100' "$W/front_fake/usb_dev/intf/uevent" && \
    grep -qx 'front' "$W/front_fake/usb_dev/physical_location/panel" \
    && ok "front UVC node exposed as 0408:4052 (panel=front)" || bad "front UVC uevent/panel mismatch"
grep -qx 'PRODUCT=1209/1/100' "$W/rear_fake/usb_dev/intf/uevent" && \
    grep -qx 'back' "$W/rear_fake/usb_dev/physical_location/panel" \
    && ok "rear UVC node exposed as 1209:0001 (panel=back)" || bad "rear UVC uevent/panel mismatch"

merged="$W/rear_fake/internal_usb_camera_info.txtpb"
grep -q '"1209:0001"' "$merged" && [ "$(grep -c 'facing: FACING_BACK' "$merged")" -eq 1 ] \
    && ok "add_rear_facing appends 1209:0001 as FACING_BACK" || bad "add_rear_facing output broken"

# Idempotency when 1209:0001 is already present
(
    GBOS_IPU3_LIB_ONLY=1 GBOS_SKIP_BIND_MOUNT=1 CAMERA_INFO="$merged" \
        . "$ROOT/usb/surface/ipu3-camera.sh"
    add_rear_facing "$W/rear_fake2" > "$W/idem.log"
)
grep -q 'already lists 1209:0001' "$W/idem.log" && [ ! -e "$W/rear_fake2" ] \
    && ok "add_rear_facing is idempotent when 1209:0001 is already registered" || bad "add_rear_facing duplicated entry"

# Invariants: 1920x1080 loopback bounds, trailing wait, and gitignore for static binary
grep -q '^#define OUT_WIDTH 1920$' "$ROOT/kernel/ipu3-webcam.c" && \
    grep -q '^#define OUT_HEIGHT 1080$' "$ROOT/kernel/ipu3-webcam.c" && \
    grep -q 'min_width=1920 max_width=1920 min_height=1080 max_height=1080' "$ROOT/usb/surface/ipu3-camera.sh" \
    && ok "1920x1080 bounds match across ipu3-webcam.c and ipu3-camera.sh" || bad "1920x1080 bounds mismatch"
tail -n 1 "$ROOT/usb/surface/ipu3-camera.sh" | grep -qx 'wait' \
    && ok "ipu3-camera.sh ends with wait so Android init keeps child bridges alive" || bad "ipu3-camera.sh missing trailing wait"
grep -qx '/usb/surface/ipu3-webcam' "$ROOT/.gitignore" \
    && ok "/usb/surface/ipu3-webcam is gitignored" || bad "/usb/surface/ipu3-webcam missing from .gitignore"

echo "$n checks, $fail failed"
[ "$fail" -eq 0 ] && echo IPU3_CAMERA_TEST_PASS
exit "$fail"
