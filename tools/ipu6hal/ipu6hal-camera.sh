#!/system/bin/sh
# One Latitude 7320 camera through Intel's IPU6 HAL (gbos.cfg CAMERA_INTEL_HAL=front|rear|both).
# Lives on the stick in gbos/ipu6hal/ with root.tgz (tools/ipu6hal/make_root.sh: glibc, Intel's
# libraries, libcamhal, ipu6hal_feeder and the camera config with the Windows tuning, which is
# proprietary: this folder is never part of an update set) and intel-ipu6-psys.ko (for the running
# kernel). usb/installer/bin/ipu6-camera-bridge.sh starts it in place of ipu6-loopback, with the
# same arguments:
#
#   ipu6hal-camera.sh [--sensor ov8856] [--rotate R] [--idle-stop S] /dev/media0 channel:<id> [CAL]
#   ipu6hal-camera.sh --release-links <sensor>
#   ipu6hal-camera.sh --prepare          (PSYS driver and root only; the script runs it first, so
#                                         the 15 s it waits for "bridge active:" is the feeder's)
#
# It loads the PSYS driver, unpacks the root to /data/local/tmp/ipu6root once per boot (binds /dev,
# /sys, /proc; never deletes it while anything is mounted in it), then execs ipu6hal_feeder in it:
# front ov5675 (OV5678) NV12 1920x1080, rear ov8856 NV12 1920x1440, served on the frame channel
# like the bridge. The feeder prints "bridge active:" once it listens and exits 3 when the HAL
# stops delivering, like the bridge, so the script's start, wait and restart logic applies as is.
# --release-links disables the sensor's CSI2 -> capture links that Intel's HAL leaves enabled (run
# before falling back to ipu6-loopback, which refuses a linked CSI2).
set -u
D=$(dirname "$0")
R=/data/local/tmp/ipu6root
SENSOR=ov5675 ROT=0 IDLE=0 OUT=

feeder() {
    LD_LIBRARY_PATH=/usr/lib/ipu6 CAMERA_CFG_PATH=/etc/camera/ipu6/ chroot "$R" /usr/bin/ipu6hal_feeder "$@"
}

ready() { grep -q " $R/proc " /proc/mounts; }

prepare() {
    if ! grep -q '^intel_ipu6_psys ' /proc/modules; then
        insmod "$D/intel-ipu6-psys.ko" || { echo "ipu6hal: insmod intel-ipu6-psys.ko failed"; return 1; }
    fi
    # ueventd creates the node a moment after insmod returns (boot 42: checked at once, missing).
    i=0
    while [ ! -c /dev/ipu-psys0 ] && [ $i -lt 20 ]; do sleep 0.5; i=$((i + 1)); done
    [ -c /dev/ipu-psys0 ] || { echo "ipu6hal: no /dev/ipu-psys0 10 s after loading the PSYS driver"; return 1; }
    # The front and the rear start one after the other; the lock only guards a restart racing them.
    # /data survives reboots: a lock older than 2 minutes is left from a killed start.
    if [ -n "$(find "$R.lock" -maxdepth 0 -mmin +2 2>/dev/null)" ]; then
        echo "ipu6hal: removing a stale $R.lock"
        rmdir "$R.lock" 2>/dev/null
    fi
    i=0
    while ! mkdir "$R.lock" 2>/dev/null; do
        i=$((i + 1))
        [ $i -ge 60 ] && { echo "ipu6hal: $R.lock held for 60 s"; return 1; }
        sleep 1
    done
    rc=0
    if ! ready; then
        if grep -q " $R/" /proc/mounts; then
            echo "ipu6hal: $R has mounts but no /proc bind; not touching it:"; grep " $R/" /proc/mounts
            rc=1
        elif [ ! -s "$D/root.tgz" ]; then
            echo "ipu6hal: missing $D/root.tgz"
            rc=1
        else
            rm -rf "$R" && mkdir -p "$R" && tar -xzf "$D/root.tgz" -C "$R" || rc=1
            size=$(du -sh "$R" 2>/dev/null | cut -f1)  # before the binds (du would walk /sys)
            for d in dev sys proc; do
                [ $rc = 0 ] && { mount -o bind /$d "$R/$d" || rc=1; }
            done
            [ $rc = 0 ] && echo "ipu6hal: root unpacked to $R ($size)" ||
                echo "ipu6hal: cannot prepare $R"
        fi
    fi
    rmdir "$R.lock"
    return $rc
}

if [ "${1:-}" = --prepare ]; then
    prepare
    exit $?
fi
if [ "${1:-}" = --release-links ]; then
    ready || exit 1
    feeder --release-links "${2:-ov5675}"
    exit $?
fi
while [ $# -gt 0 ]; do
    case "$1" in
        --sensor) SENSOR=$2; shift 2 ;;
        --rotate) ROT=$2; shift 2 ;;
        --idle-stop) IDLE=$2; shift 2 ;;
        --*) shift ;;
        /dev/*) shift ;;
        channel:*) OUT=${1#channel:}; shift ;;
        *) shift ;;
    esac
done
# The rear has a VCM (dw9714): continuous autofocus. The front is fixed focus.
case "$SENSOR" in
    ov5675) W=1920 H=1080 OPTS= ;;
    ov8856) W=1920 H=1440 OPTS="--af continuous" ;;
    *) echo "ipu6hal: unknown sensor $SENSOR"; exit 1 ;;
esac
[ -n "$OUT" ] || { echo "ipu6hal: needs an output channel:<id> (CAMERA_LIBCAMERA)"; exit 1; }
# gbos.cfg CAMERA_INTEL_ENHANCE_FRONT / _REAR="CONTRAST,SATURATION" (each -128..127, 0 = the
# tuning's own): the ISP's manual contrast and saturation. Empty: Intel's tuning as it is.
CFG=${GBOS_CFG:-/postinstall/gbos/gbos.cfg}
case "$SENSOR" in ov5675) KEY=CAMERA_INTEL_ENHANCE_FRONT ;; *) KEY=CAMERA_INTEL_ENHANCE_REAR ;; esac
ENH=$(sed -n "s/^$KEY=//p" "$CFG" 2>/dev/null | tail -n 1 | tr -d '\r"')
case "$ENH" in
    '') ;;
    -[0-9]*,*|[0-9]*,*) case "$ENH" in *[!0-9,-]*) ENH= ;; esac ;;
    *) ENH= ;;
esac
[ -n "$ENH" ] && OPTS="$OPTS --enhance $ENH"
[ "$ROT" = 0 ] || echo "ipu6hal: WARNING: rotation $ROT is not applied on the Intel HAL path"
# The bridge's idle stop 0 means "keep streaming"; the feeder only streams for a client anyway and
# closes the camera this many seconds after the client leaves.
case "$IDLE" in ''|0|*[!0-9]*) IDLE=3 ;; esac
prepare || exit 1
echo "ipu6hal: $SENSOR ${W}x${H} on channel $OUT (idle stop $IDLE s)"
LD_LIBRARY_PATH=/usr/lib/ipu6 CAMERA_CFG_PATH=/etc/camera/ipu6/ \
    exec chroot "$R" /usr/bin/ipu6hal_feeder --idle-stop "$IDLE" $OPTS "$SENSOR" "$W" "$H" "$OUT"
