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

# Wait up to 15 s for IPU7 ISYS/PSYS nodes
i=0
while [ $i -lt 30 ]; do
    [ -e /dev/media0 ] && [ -e /dev/ipu7-psys0 ] && break
    sleep 0.5
    i=$((i + 1))
done
[ -e /dev/media0 ] && [ -e /dev/ipu7-psys0 ] || {
    echo "Timed out waiting for /dev/media0 and /dev/ipu7-psys0"
    exit 1
}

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
fi

# Start UVC sysfs + HAL restart in a short delayed subshell, then exec the feeder in the
# foreground so Android init does not kill it when the oneshot service exits.
FAKE_DIR=/data/local/tmp/fake_sys_42
V_REAL=/sys/devices/virtual/video4linux/video42
umount "$V_REAL" 2>/dev/null || true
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

echo "=== Running ipu7_v4l2_feeder in foreground (/dev/video42, 1920x1080 on-demand, auto-recover) ==="
MODDIR=/postinstall/gbos/modules/lib/modules/$(uname -r)/extra
RETRIES=0
while true; do
    env LD_LIBRARY_PATH=/usr/lib/ipu7x:/usr/lib CAMERA_CFG_PATH=/etc/camera/ipu7x/ \
        chroot "$R" /usr/bin/ipu7_v4l2_feeder --out /dev/video42 --width 1920 --height 1080
    rc=$?
    if [ "$rc" != 2 ] || [ "$RETRIES" -ge 2 ]; then
        echo "=== ipu7_v4l2_feeder exited ($rc, retries=$RETRIES), stopping cleanly ==="
        break
    fi
    RETRIES=$((RETRIES + 1))
    echo "=== ipu7_v4l2_feeder stalled (attempt $RETRIES/2), resetting IPU7 and restarting ==="
    if [ -f "$MODDIR/intel-ipu7.ko" ]; then
        rmmod intel_ipu7_psys intel_ipu7_isys intel_ipu7 2>/dev/null || true
        sleep 1
        insmod "$MODDIR/intel-ipu7.ko" 2>/dev/null || true
        insmod "$MODDIR/intel-ipu7-isys.ko" 2>/dev/null || true
        insmod "$MODDIR/intel-ipu7-psys.ko" 2>/dev/null || true
    fi
    sleep 1
done
