# Hardware test: Android's front camera ("camera0" of the gbOS libcamera plugin) fed by Intel's IPU6
# HAL instead of our ipu6-loopback bridge. Run once as root through RUN_SH_BACKCHANNEL (copy to the
# stick as gbos/run.sh); needs CAMERA_LIBCAMERA=both in gbos.cfg (camera0 is then registered at
# boot from the bridge's channel) and gbos/ipu6hal-test/{root.tgz,intel-ipu6-psys.ko}.
# Steps: wait until our camera bridge is ready (the plugin has registered camera0), load PSYS, stop
# the bridges (service gbos_camera: front AND rear, so the rear camera is off for this boot),
# unpack the small Linux root, bind /dev /sys /proc, and leave ipu6hal_feeder running in it on
# @gbos-camera:camera0. The plugin reconnects to that name every 500 ms while the app has the
# camera open, so it picks up the feeder by itself. The feeder runs until shutdown; the binds stay.
# Output: run.log (this script), ipu6hal-feeder.txt (the feeder), feeder-dmesg.txt (at 3 and 10 min).
L=$(dirname "$0")
T=/postinstall/gbos/ipu6hal-test
R=/data/local/tmp/ipu6root
echo "== ipu6 HAL feeder $(date) on $(uname -r) $(sed -n 's/.*\(#[0-9]*\).*/\1/p' /proc/version)"
ls -l $T 2>&1
i=0
while ! grep -q 'Bridge ready' $L/camera-bridge-setup.txt 2>/dev/null && [ $i -lt 60 ]; do sleep 2; i=$((i + 1)); done
grep -E 'front camera:|Rear bridge ready|Bridge ready|libcamera' $L/camera-bridge-setup.txt 2>&1 | head -8
grep -q 'Bridge ready' $L/camera-bridge-setup.txt 2>/dev/null || echo "WARNING: bridge never ready; camera0 may not be registered"
if ! grep -q '^intel_ipu6_psys ' /proc/modules; then insmod $T/intel-ipu6-psys.ko; echo "insmod psys: $?"; fi
ls -l /dev/ipu-psys0 2>&1
echo "== stopping our camera bridges"
stop gbos_camera; sleep 4
ps -A | grep -E 'ipu6-loopback|camera-bridge' || echo "bridges stopped"
grep '@gbos-camera:' /proc/net/unix || echo "no frame channel left"
if grep -q " $R/" /proc/mounts; then
	echo "STOP: $R still has mounts from an earlier run:"; grep " $R/" /proc/mounts
	start gbos_camera; exit 1
fi
rm -rf $R; mkdir -p $R
tar -xzf $T/root.tgz -C $R; echo "unpack: $? ($(du -sh $R | cut -f1))"
for d in dev sys proc; do mount -o bind /$d $R/$d && echo "bind /$d ok"; done
echo "== starting the feeder"
# Restarted (5 s later) if it exits, at most 5 times: it exits when no frame comes for 5 s.
(
	n=0
	while :; do
		LD_LIBRARY_PATH=/usr/lib/ipu6 CAMERA_CFG_PATH=/etc/camera/ipu6-bayer/ \
			chroot $R /usr/bin/ipu6hal_feeder --idle-stop 3 ov5675 1920 1080 camera0
		echo "$(date +%T) feeder exited with status $?"
		n=$((n + 1)); [ $n -gt 5 ] && { echo "feeder out of restarts"; break; }
		sleep 5
	done
) >> $L/ipu6hal-feeder.txt 2>&1 < /dev/null &
i=0
while ! grep -q '@gbos-camera:camera0' /proc/net/unix && [ $i -lt 20 ]; do sleep 1; i=$((i + 1)); done
grep '@gbos-camera:' /proc/net/unix || echo "ERROR: the feeder is not listening"
cat $L/ipu6hal-feeder.txt
ps -A | grep ipu6hal_feeder
(for t in 180 420; do sleep $t; dmesg | grep -v 'avc:' | grep -i -E 'ipu|psys|isys|csi|ov5675|error|fail|bug|oops|call trace' > $L/feeder-dmesg.txt; done) < /dev/null > /dev/null 2>&1 &
echo "== done $(date): open the Camera app and switch to the front camera"
