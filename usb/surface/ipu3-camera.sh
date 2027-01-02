#!/system/bin/sh
# Intel IPU3 CIO2 Camera Bridge Service (Surface Pro 4/5/6/7, Latitude 5290 2-in-1, etc.)
# Bridges front (ov5693 / ov5670) -> /dev/video42 (0408:4052, FACING_FRONT) and
# rear (ov8865 + dw9719 AF) -> /dev/video43 (1209:0001, FACING_BACK) via v4l2loopback.
# Sensor streaming is gated on-demand (privacy LED off & s2idle unblocked when idle).
set -u

BOOT_ID=${1:-unknown}
case "$BOOT_ID" in
    ''|*[!0-9]*) BOOT_ID=unknown ;;
esac
G=${GBOS_G:-/postinstall/gbos}
SURFACE=${MODDIR_OVERRIDE:-$G/surface}
CAMERA_INFO=${CAMERA_INFO:-/vendor/etc/camera/internal_usb_camera_info.txtpb}
REAR_USB_VID=1209
REAR_USB_PID=0001
LOGDIR=/postinstall/gbos/logs/boot-$BOOT_ID

strip_zeros() {
    v=$1
    while [ "${#v}" -gt 1 ] && [ "${v#0}" != "$v" ]; do v=${v#0}; done
    echo "$v"
}

ensure_video_node() { # nr [dev_root] [sys_root]
    nr=$1
    dev_root=${2:-/dev}
    sys_root=${3:-/sys/devices/virtual/video4linux}
    w=0
    while [ ! -e "$dev_root/video$nr" ] && [ $w -lt 20 ]; do
        sleep "${GBOS_IPU3_POLL_SLEEP:-0.25}"
        w=$((w + 1))
    done
    if [ ! -e "$dev_root/video$nr" ] && [ -r "$sys_root/video$nr/dev" ]; then
        dev_mm=$(cat "$sys_root/video$nr/dev" 2>/dev/null)
        mknod -m 0666 "$dev_root/video$nr" c "${dev_mm%:*}" "${dev_mm#*:}" 2>/dev/null || true
    fi
    [ -e "$dev_root/video$nr" ] || return 1
    chmod 666 "$dev_root/video$nr" 2>/dev/null || true
    chown cameraserver:camera "$dev_root/video$nr" 2>/dev/null || true
    chcon u:object_r:video_device:s0 "$dev_root/video$nr" 2>/dev/null || true
    return 0
}

expose_uvc() { # nr desc fake_dir vid pid panel prod_name
    nr=$1 desc=$2 fake=$3 vid=$4 pid=$5 panel=$6 prod=$7
    video_sys=${GBOS_VIDEO_SYS_ROOT:-/sys/devices/virtual/video4linux}/video$nr
    node_dir=$fake/usb_dev/intf/video4linux/video$nr
    [ -d "$video_sys" ] && [ -s "$desc" ] || return 1
    umount "$video_sys" 2>/dev/null || true
    rm -rf "$fake" 2>/dev/null || true
    mkdir -p "$node_dir" "$fake/usb_dev/physical_location" || return 1
    chmod 755 "$fake" "$fake/usb_dev" "$fake/usb_dev/physical_location" \
        "$fake/usb_dev/intf" "$fake/usb_dev/intf/video4linux" "$node_dir" 2>/dev/null || true
    cp -f "$desc" "$fake/descriptors"
    chmod 644 "$fake/descriptors"
    ln -sf ../descriptors "$fake/usb_dev/descriptors"
    ln -sf ../../descriptors "$fake/usb_dev/intf/descriptors"
    echo "$vid" > "$fake/usb_dev/idVendor"
    echo "$pid" > "$fake/usb_dev/idProduct"
    echo "$prod" > "$fake/usb_dev/product"
    echo "Microsoft" > "$fake/usb_dev/manufacturer"
    echo "fixed" > "$fake/usb_dev/removable"
    echo "$panel" > "$fake/usb_dev/physical_location/panel"
    echo "no" > "$fake/usb_dev/physical_location/dock"
    echo "yes" > "$fake/usb_dev/physical_location/lid"
    echo "center" > "$fake/usb_dev/physical_location/vertical_position"
    echo "center" > "$fake/usb_dev/physical_location/horizontal_position"
    cat > "$fake/usb_dev/intf/uevent" <<EOF
DRIVER=uvcvideo
PRODUCT=$(strip_zeros "$vid")/$(strip_zeros "$pid")/100
TYPE=239/2/1
INTERFACE=14/1/0
MODALIAS=usb:v$(echo "$vid" | tr a-f A-F)p$(echo "$pid" | tr a-f A-F)d0100dcEFdsc02dp01ic0Eisc01ip00in00
EOF
    chmod 644 "$fake/usb_dev/intf/uevent" "$fake/usb_dev/idVendor" "$fake/usb_dev/idProduct" \
        "$fake/usb_dev/product" "$fake/usb_dev/manufacturer" "$fake/usb_dev/removable" \
        "$fake/usb_dev/physical_location/"* 2>/dev/null || true
    for attr in "$video_sys"/*; do
        [ -f "$attr" ] && cp -f "$attr" "$node_dir/" 2>/dev/null || true
    done
    rm -f "$node_dir/device"
    ln -sf "$fake/usb_dev/intf" "$node_dir/device"
    if [ "${GBOS_SKIP_BIND_MOUNT:-0}" != 1 ]; then
        chmod 755 /data/local/tmp 2>/dev/null || true
        chmod 666 "/dev/video$nr" 2>/dev/null || true
        chown cameraserver:camera "/dev/video$nr" 2>/dev/null || true
        chcon u:object_r:video_device:s0 "/dev/video$nr" 2>/dev/null || true
        mount -o bind "$node_dir" "$video_sys" || return 1
    fi
    echo "Exposed /dev/video$nr as UVC $vid:$pid (panel=$panel)"
}

# Google's hal_usb looks up built-in cameras in internal_usb_camera_info.txtpb by VID:PID
# and only ships FACING_FRONT entries; bind-mount a copy adding 1209:0001 as FACING_BACK.
add_rear_facing() { # rear_fake_dir
    rear_fake=$1
    if [ ! -r "$CAMERA_INFO" ]; then
        echo "WARNING: $CAMERA_INFO missing; rear camera will be listed as external"
        return 1
    fi
    if grep -q "\"$REAR_USB_VID:$REAR_USB_PID\"" "$CAMERA_INFO" 2>/dev/null; then
        echo "rear facing: $CAMERA_INFO already lists $REAR_USB_VID:$REAR_USB_PID"
        return 0
    fi
    mkdir -p "$rear_fake" || return 1
    info=$rear_fake/internal_usb_camera_info.txtpb
    cp "$CAMERA_INFO" "$info" || return 1
    cat >> "$info" <<'EOF'
camera_modules {
  key: "1209:0001" # gbOS: Surface IPU3 rear OV8865 via ipu3-webcam
  value {
    lens_info {
      available_focal_lengths: 2.83
      minimum_focus_distance: 0.30
      optimal_focus_distance: 1.5
      available_apertures: 2.0
    }
    sensor_info {
      physical_size {
        width: 3.6736
        height: 2.7597
      }
      pixel_array_size {
        width: 3264
        height: 2448
      }
      active_array {
        left: 0
        top: 0
        right: 3264
        bottom: 2448
      }
    }
    enable_face_detection: false
    facing: FACING_BACK
  }
}
EOF
    chmod 644 "$info" 2>/dev/null || true
    chcon u:object_r:vendor_configs_file:s0 "$info" 2>/dev/null || true
    if [ "${GBOS_SKIP_BIND_MOUNT:-0}" != 1 ]; then
        mount -o bind "$info" "$CAMERA_INFO" || {
            echo "WARNING: could not bind-mount $CAMERA_INFO; rear camera will be listed as external"
            return 1
        }
    fi
    echo "rear facing: $REAR_USB_VID:$REAR_USB_PID added to $CAMERA_INFO as FACING_BACK"
}

if [ "${GBOS_IPU3_LIB_ONLY:-0}" = 1 ]; then
    return 0 2>/dev/null || exit 0
fi

[ -f "$G/gbos.cfg" ] && . "$G/gbos.cfg"

mkdir -p "$LOGDIR" 2>/dev/null || LOGDIR=/data/local/tmp
LOG=$LOGDIR/camera-ipu3.txt
exec >> "$LOG" 2>&1

echo "=== Starting Intel IPU3 CIO2 Camera Bridge ($(date)) ==="

if [ ! -x "$SURFACE/ipu3-webcam" ]; then
    echo "ipu3-webcam binary not present at $SURFACE/ipu3-webcam (build with tools/build_surface_tools.sh); exiting."
    exit 0
fi

# Load sensor & CIO2 modules if coldplug hasn't loaded all of them yet
for mod in ipu-bridge intel_skl_int3472_discrete tps68470-regulator clk-tps68470 gpio-tps68470 \
           ipu3-cio2 ov5693 ov8865 ov7251 dw9719; do
    modprobe "$mod" 2>/dev/null || true
done

# Wait up to 8 s for an ipu3-cio2 /dev/mediaN node
MEDIA_DEV=""
w=0
while [ $w -lt 16 ]; do
    for m in /dev/media0 /dev/media1 /dev/media2 /dev/media3; do
        [ -e "$m" ] || continue
        if "$SURFACE/ipu3-webcam" --diag "$m" 2>/dev/null | grep -q 'driver=ipu3-cio2'; then
            MEDIA_DEV="$m"
            break 2
        fi
    done
    sleep 0.5
    w=$((w + 1))
done

if [ -z "$MEDIA_DEV" ]; then
    echo "No ipu3-cio2 media device found after 8 s; exiting."
    ls -la /dev/media* /dev/video* /dev/v4l-subdev* 2>/dev/null || true
    dmesg | grep -iE 'ipu3|cio2|int3472|ov5693|ov8865|dw9719' | tail -n 60 2>/dev/null || true
    exit 0
fi

chmod 666 /dev/video* /dev/media* /dev/v4l-subdev* 2>/dev/null || true
chown cameraserver:camera /dev/video* /dev/media* /dev/v4l-subdev* 2>/dev/null || true
chcon u:object_r:video_device:s0 /dev/video* /dev/media* /dev/v4l-subdev* 2>/dev/null || true

echo "--- Media Graph Diagnostic ($MEDIA_DEV) ---"
"$SURFACE/ipu3-webcam" --diag "$MEDIA_DEV" || true
echo "--- Discovered Sensors ---"
SENSORS=$("$SURFACE/ipu3-webcam" --list "$MEDIA_DEV" 2>/dev/null || true)
echo "$SENSORS"

FRONT_SENSOR=""
REAR_SENSOR=""
for s in $(echo "$SENSORS" | awk '{print $1}'); do
    case "$s" in
        ov7251) continue ;;  # IR Windows Hello sensor (monochrome Y10)
        ov5693|ov5670|ov5648|ov2680) [ -z "$FRONT_SENSOR" ] && FRONT_SENSOR="$s" ;;
        ov8865|ov8858|ov8856|ov13858) [ -z "$REAR_SENSOR" ] && REAR_SENSOR="$s" ;;
    esac
done
[ "${CAMERA_REAR:-1}" = 0 ] && REAR_SENSOR=""
if [ -z "$FRONT_SENSOR" ] && [ -n "$SENSORS" ]; then
    for s in $(echo "$SENSORS" | awk '{print $1}'); do
        [ "$s" = "ov7251" ] || { FRONT_SENSOR="$s"; break; }
    done
fi

if [ -z "$FRONT_SENSOR" ] && [ -z "$REAR_SENSOR" ]; then
    echo "WARNING: ipu3-cio2 present on $MEDIA_DEV, but no RGB sensor entities linked yet."
    dmesg | grep -iE 'ipu3|cio2|int3472|ov5693|ov8865|dw9719' | tail -n 80 2>/dev/null || true
    exit 0
fi

# Ensure v4l2loopback is loaded with exact 1920x1080 bounds (matching latitude_fake_uvc_desc.bin)
if grep -q '^v4l2loopback ' /proc/modules 2>/dev/null; then
    cur_min_w=$(cat /sys/module/v4l2loopback/parameters/min_width 2>/dev/null || echo 0)
    if [ "$cur_min_w" != "1920" ] || [ ! -e /dev/video42 ] || { [ -n "$REAR_SENSOR" ] && [ ! -e /dev/video43 ]; }; then
        echo "Reloading v4l2loopback (min_width=$cur_min_w -> 1920)"
        killall ipu3-webcam 2>/dev/null || true
        sleep 0.3
        umount /sys/devices/virtual/video4linux/video42 2>/dev/null || umount -l /sys/devices/virtual/video4linux/video42 2>/dev/null || true
        umount /sys/devices/virtual/video4linux/video43 2>/dev/null || umount -l /sys/devices/virtual/video4linux/video43 2>/dev/null || true
        rmmod v4l2loopback 2>/dev/null || true
    fi
fi

if ! grep -q '^v4l2loopback ' /proc/modules 2>/dev/null; then
    for M in \
        "$G/kmod/v4l2loopback.ko" \
        "$SURFACE/v4l2loopback.ko" \
        "$G/modules/lib/modules/$(uname -r)/kernel/drivers/media/test-drivers/v4l2loopback/v4l2loopback.ko"; do
        [ -f "$M" ] || continue
        if [ -n "$REAR_SENSOR" ]; then
            insmod "$M" video_nr=42,43 card_label="Surface_Front_Camera,Surface_Rear_Camera" \
                exclusive_caps=1,1 min_width=1920 max_width=1920 min_height=1080 max_height=1080 && break
        else
            insmod "$M" video_nr=42 card_label="Surface_Front_Camera" \
                exclusive_caps=1 min_width=1920 max_width=1920 min_height=1080 max_height=1080 && break
        fi
    done
fi

if ! ensure_video_node 42; then
    echo "ERROR: /dev/video42 was not created by v4l2loopback"
    exit 1
fi
if [ -n "$REAR_SENSOR" ] && ! ensure_video_node 43; then
    echo "WARNING: /dev/video43 missing; disabling rear camera"
    REAR_SENSOR=""
fi

wait_bridge_ready() { # logfile
    lf=$1
    i=0
    while [ $i -lt 20 ]; do
        grep -q 'CIO2 .* configured:' "$lf" 2>/dev/null && return 0
        sleep 0.25
        i=$((i + 1))
    done
    return 1
}

start_supervised() { # sensor video_dev logfile
    s=$1 vdev=$2 lf=$3
    : > "$lf"
    (
        while true; do
            "$SURFACE/ipu3-webcam" "$MEDIA_DEV" "$s" "$vdev" >> "$lf" 2>&1
            rc=$?
            echo "$(date +%T) ipu3-webcam ($s -> $vdev) exited ($rc), restarting in 3 s" >> "$lf"
            sleep 3
        done
    ) &
    echo "Started supervised IPU3 bridge ($s -> $vdev, supervisor pid $!)"
}

FRONT_DESC=$G/surface/latitude_fake_uvc_desc.bin
[ -s "$FRONT_DESC" ] || FRONT_DESC=$G/surface/fake_uvc_desc.bin
REAR_DESC=$G/surface/latitude_rear_fake_uvc_desc.bin
[ -s "$REAR_DESC" ] || REAR_DESC=$FRONT_DESC

killall ipu3-webcam 2>/dev/null || true

if [ -n "$FRONT_SENSOR" ]; then
    start_supervised "$FRONT_SENSOR" /dev/video42 "$LOGDIR/ipu3-front.log"
    wait_bridge_ready "$LOGDIR/ipu3-front.log" || echo "WARNING: front bridge slow to configure"
    sleep 0.3
    expose_uvc 42 "$FRONT_DESC" /data/local/tmp/ipu3_front_sys 0408 4052 front "Surface Front Camera"
fi

if [ -n "$REAR_SENSOR" ] && [ -e /dev/video43 ]; then
    start_supervised "$REAR_SENSOR" /dev/video43 "$LOGDIR/ipu3-rear.log"
    wait_bridge_ready "$LOGDIR/ipu3-rear.log" || echo "WARNING: rear bridge slow to configure"
    sleep 0.3
    expose_uvc 43 "$REAR_DESC" /data/local/tmp/ipu3_rear_sys "$REAR_USB_VID" "$REAR_USB_PID" back "Surface Rear Camera"
    add_rear_facing /data/local/tmp/ipu3_rear_sys || true
fi

sleep 0.5
killall -9 android.hardware.camera.provider-usb-service.android-desktop 2>/dev/null || true
killall -9 cameraserver 2>/dev/null || true
echo "=== IPU3 Camera Bridge Initialized; supervising bridges ==="
wait
