# Hardware test of the Intel IPU6 HAL cameras (CAMERA_INTEL_HAL=both): copy to the stick as gbos/run.sh
# (RUN_SH_BACKCHANNEL=1), next to gbos/ipu6hal/{root.tgz,intel-ipu6-psys.ko,intel-ipu6-psys.ko.kernel,
# ipu6hal-camera.sh} (tools/ipu6hal/build_pack.sh). Since 2026-11-29 the launcher and the libcamera
# plugin come with the lab update; gbos/ipu6hal/ipu6-camera-bridge.sh and gbos_ipu6.so are test copies
# that are bind-mounted over the installed ones only when those differ (an update that did not
# install), so the test runs the same code either way. It restarts the camera service if it already
# ran on other code, logs what the launcher did, and snapshots the kernel's camera lines (3, 10 and
# 20 minutes; suspend/resume markers included) to intel-dmesg.txt.
L=$(dirname "$0")
G=/postinstall/gbos
echo "== Intel HAL camera test $(date) on $(uname -r) $(sed -n 's/.*\(#[0-9]*\).*/\1/p' /proc/version)"
ls -l $G/ipu6hal 2>&1
cat $G/ipu6hal/intel-ipu6-psys.ko.kernel 2>&1
grep -E '^CAMERA_(LIBCAMERA|INTEL_[A-Z_]*|IDLE_STOP|REAR_ROTATION)=' $G/gbos.cfg
grep -h 'lab marker' $L/stage0-dmesg.txt $L/kmsg.log 2>/dev/null | tail -n 1
restart=0
bind() {	# bind $1 (stick test copy) over $2 (installed) when they differ
	[ -s "$1" ] || return 0
	if cmp -s "$1" "$2"; then echo "installed = test copy: $2"; return 0; fi
	grep -q " $2 " /proc/mounts || mount -o bind "$1" "$2"
	cmp -s "$1" "$2" && echo "test copy bound over $2" && restart=1
}
bind $G/ipu6hal/ipu6-camera-bridge.sh $G/installer/bin/ipu6-camera-bridge.sh
bind $G/ipu6hal/gbos_ipu6.so $G/installer/lib/libcamera-pipeline/gbos_ipu6.so
if [ $restart = 1 ] && [ -s $L/camera-bridge-setup.txt ]; then
	echo "camera service already ran on other code: restarting it"
	# The launcher keeps an existing plugin copy over /vendor/lib64/libcamera/pipeline: refresh it.
	C=/data/local/tmp/gbos-libcamera-pipeline
	if [ -f $C/gbos_ipu6.so ]; then
		lbl=$(ls -Z $C/gbos_ipu6.so | awk '{print $1}')
		cp $G/ipu6hal/gbos_ipu6.so $C/gbos_ipu6.so && chmod 644 $C/gbos_ipu6.so && chcon "$lbl" $C/gbos_ipu6.so
		cmp -s $G/ipu6hal/gbos_ipu6.so $C/gbos_ipu6.so && echo "plugin copy refreshed ($lbl)"
	fi
	stop gbos_camera; sleep 3; start gbos_camera
fi
i=0
while [ $i -lt 90 ] && ! grep -q -E 'Bridge ready|^ERROR' $L/camera-bridge-setup.txt 2>/dev/null; do sleep 2; i=$((i + 1)); done
grep -E 'Intel|ipu6hal|front camera|rear camera|Started|WARNING|ERROR|Bridge ready|libcamera plugins' $L/camera-bridge-setup.txt
echo "== front"; grep -v '^$' $L/camera-bridge-runtime.txt 2>/dev/null | head -20
echo "== rear"; grep -v '^$' $L/camera-bridge-rear-runtime.txt 2>/dev/null | head -20
grep '@gbos-camera:' /proc/net/unix
ps -A | grep -E 'ipu6hal_feeder|ipu6-loopback'
grep ' /data/local/tmp/ipu6root/' /proc/mounts
(for t in 180 420 600; do sleep $t
	dmesg | grep -v 'avc:' | grep -i -E 'ipu|psys|isys|csi|ov5675|ov8856|dw9714|PM: suspend|PM: resume|suspend entry|suspend exit|error|fail|bug|oops|call trace' > $L/intel-dmesg.txt
	logcat -d 2>/dev/null | grep -E 'GbosIpu6|Camera3-Device|CameraService.*(rror|isconnect)' | tail -n 600 > $L/intel-plugin-logcat.txt
done) < /dev/null > /dev/null 2>&1 &
echo "== done $(date): open the Camera app; photos front and rear, tap to focus (rear), switch cameras often, suspend and resume once"
