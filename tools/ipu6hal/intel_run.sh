# Hardware test of CAMERA_INTEL_HAL (both cameras through Intel's IPU6 HAL) before the launcher
# change ships in an update: copy to the stick as gbos/run.sh (RUN_SH_BACKCHANNEL=1), with the new
# usb/installer/bin/ipu6-camera-bridge.sh as gbos/ipu6hal/ipu6-camera-bridge.sh next to
# ipu6hal-camera.sh, root.tgz and intel-ipu6-psys.ko, and CAMERA_INTEL_HAL=both in gbos.cfg.
# It bind-mounts the new launcher over the installed one (the update set on the stick stays as
# published), restarts the camera service if it already ran, and logs what the launcher did.
L=$(dirname "$0")
G=/postinstall/gbos
N=$G/ipu6hal/ipu6-camera-bridge.sh
B=$G/installer/bin/ipu6-camera-bridge.sh
echo "== Intel HAL launcher test $(date) on $(uname -r) $(sed -n 's/.*\(#[0-9]*\).*/\1/p' /proc/version)"
ls -l $G/ipu6hal 2>&1
grep -E '^CAMERA_(LIBCAMERA|INTEL_HAL|IDLE_STOP)=' $G/gbos.cfg
[ -s "$N" ] || { echo "STOP: no $N"; exit 1; }
grep " $B " /proc/mounts || mount -o bind "$N" "$B"
cmp "$N" "$B" && echo "new launcher in place"
if [ -s $L/camera-bridge-setup.txt ]; then
	echo "camera service already ran: restarting it on the new launcher"
	stop gbos_camera; sleep 3; start gbos_camera
fi
i=0
while [ $i -lt 90 ] && ! grep -q -E 'Bridge ready|^ERROR' $L/camera-bridge-setup.txt 2>/dev/null; do sleep 2; i=$((i + 1)); done
grep -E 'Intel|front camera|rear camera|Started|WARNING|ERROR|Bridge ready|libcamera plugins' $L/camera-bridge-setup.txt
echo "== front"; grep -v '^$' $L/camera-bridge-runtime.txt 2>/dev/null | head -20
echo "== rear"; grep -v '^$' $L/camera-bridge-rear-runtime.txt 2>/dev/null | head -20
grep '@gbos-camera:' /proc/net/unix
ps -A | grep -E 'ipu6hal_feeder|ipu6-loopback'
grep ' /data/local/tmp/ipu6root/' /proc/mounts
(for t in 180 300; do sleep $t; dmesg | grep -v 'avc:' | grep -i -E 'ipu|psys|isys|csi|ov5675|ov8856|error|fail|bug|oops|call trace' > $L/intel-dmesg.txt; done) < /dev/null > /dev/null 2>&1 &
echo "== done $(date): open the Camera app, use the front and the rear camera"
