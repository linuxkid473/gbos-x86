#!/system/bin/sh
# Dell XPS 13 9350 (Lunar Lake IPU7 + OV02C10) on-demand camera bridge service.
# Runs from gbos_ipu7_camera in hook.sh: exposes Intel libcamhal (ipu7x) over v4l2loopback
# (/dev/video42) to Android's USB Camera HAL (1920x1080 YUYV, LED on only while an app uses it).
set -u

BOOT_ID=${1:-unknown}
case "$BOOT_ID" in ''|*[!0-9]*) BOOT_ID=unknown ;; esac
LOGDIR=/postinstall/gbos/logs/boot-$BOOT_ID
mkdir -p "$LOGDIR" 2>/dev/null || true
LOG=$LOGDIR/ipu7-camera.txt
exec >> "$LOG" 2>&1

echo "=== XPS 13 9350 IPU7 Camera Bridge ($(date)) ==="

if ! grep -qx 'XPS 13 9350' /sys/class/dmi/id/product_name 2>/dev/null; then
    echo "Not Dell XPS 13 9350; exiting"
    exit 0
fi

PACK=/postinstall/gbos/ipu7hal
[ -s "$PACK/root.tgz" ] || { echo "Missing $PACK/root.tgz"; exit 1; }

wait_ipu7_subdevs() {
    _i=0
    while [ $_i -lt 30 ]; do
        if [ -e /dev/media0 ] && [ -e /dev/ipu7-psys0 ] && [ -e /dev/v4l-subdev0 ]; then
            for _n in /dev/media* /dev/ipu7-psys* /dev/v4l-subdev* /dev/video*; do
                [ -e "$_n" ] || continue
                [ "$_n" = "/dev/video42" ] && continue
                chmod 666 "$_n" 2>/dev/null || true
            done
            return 0
        fi
        sleep 0.5
        _i=$((_i + 1))
    done
    return 1
}

if ! wait_ipu7_subdevs; then
    echo "Timed out waiting for /dev/media0, /dev/ipu7-psys0, and /dev/v4l-subdev0"
fi

# Load v4l2loopback on /dev/video42
if [ ! -e /dev/video42 ]; then
    for M in \
        "/postinstall/gbos/modules/lib/modules/$(uname -r)/extra/v4l2loopback.ko" \
        "/postinstall/gbos/kmod/v4l2loopback.ko"; do
        if [ -f "$M" ]; then
            insmod "$M" video_nr=42 exclusive_caps=1 card_label=IPU7_Camera && break
        fi
    done
fi
i=0
while [ ! -e /dev/video42 ] && [ $i -lt 10 ]; do sleep 0.5; i=$((i + 1)); done
[ -e /dev/video42 ] || { echo "Missing /dev/video42"; exit 1; }

chmod 666 /dev/video42 2>/dev/null
chown cameraserver:camera /dev/video42 2>/dev/null
chcon u:object_r:video_device:s0 /dev/video42 2>/dev/null

# Unpack glibc chroot once per boot
R=/data/local/tmp/ipu7root
if ! grep -q " $R/proc " /proc/mounts; then
    rm -rf "$R" && mkdir -p "$R"
    tar -xzf "$PACK/root.tgz" -C "$R" || { echo "Failed to unpack $PACK/root.tgz"; exit 1; }
    for d in dev sys proc; do mount -o bind "/$d" "$R/$d"; done
else
    # Refresh feeder binary from root.tgz in case root.tgz was updated live
    tar -xzf "$PACK/root.tgz" -C "$R" usr/bin/ipu7_v4l2_feeder ./usr/bin/ipu7_v4l2_feeder 2>/dev/null || true
fi

# Bind fake UVC sysfs onto /dev/video42 and restart Android USB camera provider once
FAKE_DIR=/data/local/tmp/fake_sys_42
V_REAL=/sys/devices/virtual/video4linux/video42
if ! grep -q " $V_REAL " /proc/mounts; then
    rm -rf "$FAKE_DIR"
    mkdir -p "$FAKE_DIR/usb_dev/intf/video4linux/video42"

    DESC=/postinstall/gbos/surface/latitude_fake_uvc_desc.bin
    [ -f "$DESC" ] || DESC=/postinstall/gbos/surface/fake_uvc_desc.bin
    cp -f "$DESC" "$FAKE_DIR/descriptors"
    ln -sf ../descriptors "$FAKE_DIR/usb_dev/descriptors"
    ln -sf ../../descriptors "$FAKE_DIR/usb_dev/intf/descriptors"

    cat << 'EOF_UEVENT' > "$FAKE_DIR/usb_dev/intf/uevent"
DRIVER=uvcvideo
PRODUCT=408/4052/100
TYPE=239/2/1
INTERFACE=14/1/0
MODALIAS=usb:v0408p4052d0100dcEFdsc02dp01ic0Eisc01ip00in00
EOF_UEVENT

    for attr in "$V_REAL"/*; do
        [ -f "$attr" ] && cp -f "$attr" "$FAKE_DIR/usb_dev/intf/video4linux/video42/" 2>/dev/null || true
    done
    ln -sf "$FAKE_DIR/usb_dev/intf" "$FAKE_DIR/usb_dev/intf/video4linux/video42/device"
    chmod -R 755 "$FAKE_DIR"
    chmod 644 "$FAKE_DIR/descriptors" "$FAKE_DIR/usb_dev/intf/uevent"

    mount -o bind "$FAKE_DIR/usb_dev/intf/video4linux/video42" "$V_REAL"

    (
        sleep 2
        killall -9 android.hardware.camera.provider-usb-service.android-desktop 2>/dev/null || true
        killall -9 cameraserver 2>/dev/null || true
    ) &
fi

echo "=== Running ipu7_v4l2_feeder in foreground (/dev/video42, 1920x1080 on-demand, fork-isolated) ==="
KVER=$(uname -r)
MODBASE=/postinstall/gbos/modules/lib/modules/$KVER
MODDIR=$MODBASE/extra
RETRIES=0
while true; do
    wait_ipu7_subdevs || true
    for _cvs in /sys/bus/i2c/devices/i2c-INTC10DE:00/cmd /sys/bus/platform/devices/INTC10DE:00/cmd; do
        if [ -w "$_cvs" ]; then
            echo acquire > "$_cvs" 2>/dev/null || true
            break
        fi
    done

    T_START=$(date +%s 2>/dev/null || echo 0)
    env LD_LIBRARY_PATH=/usr/lib/ipu7x:/usr/lib CAMERA_CFG_PATH=/etc/camera/ipu7x/ \
        chroot "$R" /usr/bin/ipu7_v4l2_feeder --out /dev/video42 --width 1920 --height 1080
    rc=$?
    T_END=$(date +%s 2>/dev/null || echo 0)
    if [ $((T_END - T_START)) -ge 30 ]; then
        RETRIES=0
    fi
    if [ "$rc" -eq 0 ]; then
        echo "=== ipu7_v4l2_feeder exited cleanly (0) ==="
        break
    fi

    RETRIES=$((RETRIES + 1))
    echo "=== ipu7_v4l2_feeder exited ($rc, attempt $RETRIES), resetting CVS mux and reloading IPU7 ISYS/PSYS ==="
    for _cvs in /sys/bus/i2c/devices/i2c-INTC10DE:00/cmd /sys/bus/platform/devices/INTC10DE:00/cmd; do
        if [ -w "$_cvs" ]; then
            echo release > "$_cvs" 2>/dev/null || true
            sleep 0.2
            break
        fi
    done
    # NEVER toggle USB 2ac1:20c9 authorized: disconnecting usbio destroys i2c-OVTI02C1:00 and drops ipu_bridge swnode.
    if [ -f "$MODDIR/intel-ipu7-isys.ko" ] && [ -f "$MODDIR/intel-ipu7-psys.ko" ]; then
        rmmod intel_ipu7_psys intel_ipu7_isys 2>/dev/null || true
        sleep 1
        insmod "$MODDIR/intel-ipu7-isys.ko" 2>/dev/null || true
        insmod "$MODDIR/intel-ipu7-psys.ko" 2>/dev/null || true
    fi
    if [ "$RETRIES" -ge 5 ]; then
        echo "=== Backoff 10s after $RETRIES consecutive recoveries ==="
        sleep 10
        RETRIES=0
    else
        sleep 2
    fi
done
