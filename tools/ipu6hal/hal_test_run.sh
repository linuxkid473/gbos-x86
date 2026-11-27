# Phase-2 hardware test of Intel's IPU6 camera HAL on the Latitude 7320 front camera (OV5678 with the
# Windows tuning), run once as root through RUN_SH_BACKCHANNEL (copy to the stick as gbos/run.sh).
# Needs on the stick, outside the update set: gbos/ipu6hal-test/root.tgz (tools/ipu6hal/make_root.sh)
# and gbos/ipu6hal-test/intel-ipu6-psys.ko (usb/kmod). Steps: load the PSYS driver, stop our camera
# bridge (service gbos_camera), unpack the small Linux root to /data/local/tmp, bind /dev /sys /proc,
# run ipu6_capture_test in it (90 frames of 1920x1080 YUYV; frames 30, 60 and the last saved),
# copy results into this boot's log folder, clean up and start the bridge again.
# Output: run.log (this script), hal-test.txt (the HAL's log), hal-dmesg.txt, ipu6hal-*.yuyv.
L=$(dirname "$0")
T=/postinstall/gbos/ipu6hal-test
R=/data/local/tmp/ipu6root
echo "== ipu6 HAL test $(date) on $(uname -r) $(sed -n 's/.*\(#[0-9]*\).*/\1/p' /proc/version)"
ls -l $T 2>&1
if ! grep -q '^intel_ipu6_psys ' /proc/modules; then insmod $T/intel-ipu6-psys.ko; echo "insmod psys: $?"; fi
ls -l /dev/ipu-psys0 2>&1
echo "== stopping our camera bridge"
stop gbos_camera; sleep 4
ps -A | grep -E 'ipu6-loopback|camera-bridge' || echo "bridge stopped"
if grep -q " $R/" /proc/mounts; then
	echo "STOP: $R still has mounts from an earlier run:"; grep " $R/" /proc/mounts
	start gbos_camera; exit 1
fi
rm -rf $R; mkdir -p $R
tar -xzf $T/root.tgz -C $R; echo "unpack: $? ($(du -sh $R | cut -f1))"
for d in dev sys proc; do mount -o bind /$d $R/$d && echo "bind /$d ok"; done
mark=$(dmesg | wc -l)
echo "== HAL test"
# HAL dumps of frames 60-62 (its range parser drops the last digit of the minimum: "600,62"):
# 1 = ISYS raw from the sensor, 2 = PSYS output, 8 = each executor's output.
LD_LIBRARY_PATH=/usr/lib/ipu6 CAMERA_CFG_PATH=/etc/camera/ipu6/ cameraDebug=1 \
	cameraDump=11 cameraDumpPath=/out/ cameraDumpRange=600,62 \
	timeout 180 chroot $R /usr/bin/ipu6_capture_test ov5675 1920 1080 90 /out > $L/hal-test.txt 2>&1
echo "test status $?"
grep -v -E '^\[.*CamHAL\[LV2\]' $L/hal-test.txt | grep -E -v 'There is no file /dev/media' | tail -60
ls -l $R/out
cp $R/out/* $L/ 2>/dev/null
dmesg | tail -n +$((mark + 1)) | grep -v 'avc:' > $L/hal-dmesg.txt
echo "== kernel (ipu/psys) during the test"; grep -i -E 'ipu|psys|isys|csi|ov5675|error|fail|bug|oops|call trace' $L/hal-dmesg.txt | head -60
for d in proc sys dev; do umount $R/$d || umount -l $R/$d; done
# Never delete the root while anything is still mounted in it (rm -rf would walk into /dev, /sys).
if grep -q " $R/" /proc/mounts; then
	echo "NOT removing $R: still mounted:"; grep " $R/" /proc/mounts
else
	rm -rf $R
fi
echo "== starting our camera bridge again"
start gbos_camera; sleep 6
ps -A | grep -E 'ipu6-loopback' | head -3
echo "== done $(date)"
