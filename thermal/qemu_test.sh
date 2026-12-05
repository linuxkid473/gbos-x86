#!/bin/sh
# Smoke test of the real Binder service: boots gbOS86's own kernel (usb/out/BOOTX64.EFI) under QEMU, mounts Google's system/vendor
# images read-only (local only, never committed), runs Android's own servicemanager plus gbos_thermal_hal in a chroot and a test client
# that calls IThermal over Binder. Runs the HAL on an empty tree, a fake /sys/class/thermal tree and the guest's real sysfs.
# Needs: qemu-system-x86_64, docker (for dump.erofs: gbos-erofs image), thermal/build.sh done, lapis/parts/{system,vendor}_a.img
# (GBOS_LAPIS_PARTS=dir, default ~/gbos-x86/lapis/parts) and a static x86-64 busybox (BUSYBOX=path). Several minutes under TCG.
set -eu
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(dirname "$HERE")
PARTS=${GBOS_LAPIS_PARTS:-$HOME/gbos-x86/lapis/parts}
KERNEL=${KERNEL:-$ROOT/usb/out/BOOTX64.EFI}
BUSYBOX=${BUSYBOX:-}
[ -n "$BUSYBOX" ] || for b in "$ROOT/kernel/out/busybox" "$HOME/gbos-x86/kernel/out/busybox"; do [ -x "$b" ] && BUSYBOX=$b && break; done
skip() { echo "SKIP: $*"; exit 77; }
command -v qemu-system-x86_64 >/dev/null || skip "qemu-system-x86_64 not installed"
[ -f "$KERNEL" ] || skip "no kernel at $KERNEL"
[ -x "${BUSYBOX:-/nonexistent}" ] || skip "no static busybox (BUSYBOX=path, tools/fetch_busybox.sh)"
for i in system_a vendor_a; do [ -f "$PARTS/$i.img" ] || skip "$PARTS/$i.img missing (Google's image, tools/fetch_google_parts.py)"; done
[ -x "$ROOT/usb/gbos_thermal_hal" ] && [ -x "$HERE/out/thermal_test_client" ] && [ -x "$HERE/out/thermal_test_props" ] || skip "run thermal/build.sh first"

W=$HERE/out/qemu; mkdir -p "$W"
if [ ! -s "$W/apex_payload.img" ]; then
  docker run --rm -v "$PARTS:/p:ro" gbos-erofs:latest dump.erofs --cat --path=/system/apex/com.android.runtime.apex /p/system_a.img 2>/dev/null > "$W/runtime.apex"
  unzip -o -q -d "$W" "$W/runtime.apex" apex_payload.img
fi

python3 -I - "$W/rd.cpio" "$HERE/qemu_init.sh" "$BUSYBOX" "$ROOT/usb/gbos_thermal_hal" "$HERE/out/thermal_test_client" "$HERE/out/thermal_test_props" <<'PY'
import sys
out, init, bb, hal, cli, props = sys.argv[1:]
def cpio(files):
    o = bytearray()
    for ino, (name, data, mode, major, minor) in enumerate(files + [('TRAILER!!!', b'', 0, 0, 0)], 1):
        raw = name.encode() + b'\0'
        f = [ino, mode, 0, 0, 1, 0, len(data), 0, 0, major, minor, len(raw), 0]
        o += b'070701' + b''.join(b'%08x' % n for n in f) + raw
        o += bytes(-len(o) % 4); o += data; o += bytes(-len(o) % 4)
    return bytes(o)
rd = lambda p: open(p, 'rb').read()
files = [(d, b'', 0o40755, 0, 0) for d in ('dev', 'proc', 'sys', 'bin', 'sbin')]
files += [('dev/console', b'', 0o20600, 5, 1), ('bin/busybox', rd(bb), 0o100755, 0, 0),
          ('init', rd(init), 0o100755, 0, 0),
          ('gbos_thermal_hal', rd(hal), 0o100755, 0, 0), ('thermal_test_client', rd(cli), 0o100755, 0, 0),
          ('thermal_test_props', rd(props), 0o100755, 0, 0)]
open(out, 'wb').write(cpio(files))
PY

LOG=$W/console.log
echo "booting QEMU (TCG, no hardware acceleration: a few minutes) ..."
# The kernel's built-in stage0 initramfs is unpacked first; our /init in rd.cpio replaces its /init.
qemu-system-x86_64 -machine q35 -cpu Skylake-Client -m 2048 -smp 2 -nographic -no-reboot -nic none \
  -kernel "$KERNEL" -initrd "$W/rd.cpio" \
  -drive if=none,id=d0,file="$PARTS/system_a.img",format=raw,readonly=on -device nvme,drive=d0,serial=sys0 \
  -drive if=none,id=d1,file="$PARTS/vendor_a.img",format=raw,readonly=on -device nvme,drive=d1,serial=ven0 \
  -drive if=none,id=d2,file="$W/apex_payload.img",format=raw,readonly=on -device nvme,drive=d2,serial=apx0 \
  -append "console=ttyS0 8250.nr_uarts=1 panic=-1 loglevel=4 rdinit=/init" > "$LOG" 2>&1 &
Q=$!
( sleep ${QEMU_TIMEOUT:-900}; kill $Q 2>/dev/null ) &
T=$!
wait $Q 2>/dev/null || true
kill $T 2>/dev/null || true
tr -d '\r' < "$LOG" > "$W/console.txt"

fail=0
bad() { echo "FAIL: $*"; fail=1; }
has() { grep -q -- "$1" "$W/console.txt"; }
# case NAME: the text between its BEGIN and END markers
case_text() { sed -n "/^QEMU_CASE_BEGIN $1\$/,/^QEMU_CASE_END $1\$/p" "$W/console.txt"; }
has '^QEMU_SYSTEM_READY' || { grep -E 'QEMU_|Kernel panic' "$W/console.txt" | tail -5; bad "guest did not get Google's system mounted (see $W/console.txt)"; exit 1; }
has '^QEMU_SERVICEMANAGER_UP' || { grep -E 'QEMU_|servicemanager|binder' "$W/console.txt" | tail -8; bad "Android's servicemanager did not stay up (see $W/console.txt)"; exit 1; }
has "^QEMU_POLICY_LOADED" || echo "note: the SELinux policy did not load; registration may fail"

check() { # case, pattern, message
  case_text "$1" | grep -Eq -- "$2" || bad "$1: $3"
}
for c in empty fake realsysfs; do
  check $c '^TEST_DONE' "the client did not get through every call (service missing or a call failed)"
  check $c '^TEST_VERSION 3$' "interface version is not 3"
  check $c '^TEST_REGISTER 1$' "registerThermalChangedCallback failed"
  check $c '^TEST_REGISTER_AGAIN_REJECTED 1$' "a duplicate callback was accepted"
  check $c '^TEST_UNREGISTER 1$' "unregister failed"
  check $c '^TEST_FORECAST_UNSUPPORTED 1$' "forecastSkinTemperature should be unsupported"
  check $c '^QEMU_HAL_IDLE ticks=[0-3]$' "HAL died, or used more than 3 clock ticks of CPU in 4 idle seconds (spinning?)"
done
check empty '^TEST_TEMPS 0$' "empty tree: temperatures not empty"
check empty '^TEST_COOLING 0$' "empty tree: cooling devices not empty"
check fake '^TEST_TEMPS 2$' "fake tree: expected 2 temperatures (TSKN, TCPU)"
check fake '^TEST_TEMP name=TSKN type=3 value=38\.05 status=0$' "TSKN"
check fake '^TEST_TEMP name=TCPU type=0 value=112\.50 status=5$' "TCPU (EMERGENCY at 112.5 C)"
check fake '^TEST_CPU_TEMPS 1$' "getTemperaturesWithType(CPU)"
check fake '^TEST_THRESHOLDS 2$' "thresholds"
check fake '^TEST_THRESHOLD name=TSKN n=7 nan 45\.05 nan nan nan 83\.05 nan$' "TSKN thresholds from the trip points (nan may print as -nan)"
check fake '^TEST_THRESHOLD name=TCPU n=7 nan 80\.00 85\.00 90\.00 95\.00 100\.00 125\.05$' "TCPU thresholds: defaults plus the critical trip as SHUTDOWN"
check fake '^TEST_COOLING 2$' "cooling devices"
check fake '^TEST_COOL name=Fan1 type=0 value=3$' "fan"
[ $fail = 0 ] && echo "thermal qemu_test: PASS (console: $W/console.txt)" || echo "console: $W/console.txt"
exit $fail
