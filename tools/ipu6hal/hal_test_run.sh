# Phase-2 hardware test of Intel's IPU6 camera HAL on the Latitude 7320 front camera (OV5678 with the
# Windows tuning), run once as root through RUN_SH_BACKCHANNEL (copy to the stick as gbos/run.sh).
# Needs on the stick, outside the update set: gbos/ipu6hal-test/root.tgz (tools/ipu6hal/make_root.sh)
# and gbos/ipu6hal-test/intel-ipu6-psys.ko (usb/kmod). Steps: load the PSYS driver, stop our camera
# bridge (service gbos_camera), unpack the small Linux root to /data/local/tmp, bind /dev /sys /proc,
# run ipu6_capture_test in it (150 frames of 1920x1080 NV12; frames 3, 30 and the last saved),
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
# Only the HAL's Tiger Lake RGB-IR graph 100204 with hand-written OV5678 settings (ipu6-bayer),
# NV12 1920x1080: Windows' graph 100004 (ipu6) gives garbled output and boot 37 hard-froze in it.
# 150 frames (~5 s at 30 fps) to show the raw input keeps streaming (boots 32-39 stalled at ~7).
# HAL dumps of frames 2-4 (its range parser drops the last digit of the minimum: "20,4"):
# 1 = ISYS raw from the sensor, 2 = PSYS output, 8 = each executor's output.
for v in ipu6; do  # one config since 2026-11-28 (make_config.py): front 100204, rear 100000
	mkdir -p $R/out/$v
	LD_LIBRARY_PATH=/usr/lib/ipu6 CAMERA_CFG_PATH=/etc/camera/$v/ cameraDebug=3 \
		cameraDump=11 cameraDumpPath=/out/$v/ cameraDumpRange=20,4 \
		timeout 120 chroot $R /usr/bin/ipu6_capture_test ov5675 1920 1080 150 /out/$v > $L/hal-test-$v.txt 2>&1
	echo "test $v status $?"
	grep -E '^(camera_|config_|first frame|frames:|saved|dqbuf|re-qbuf)' $L/hal-test-$v.txt
	grep -E '^frame [0-9]+:' $L/hal-test-$v.txt | head -14
	echo "distinct raw timestamps: $(grep -E '^frame [0-9]+:' $L/hal-test-$v.txt | awk '{print $6}' | sort -u | wc -l)," \
		"reprocessed requests: $(grep -c 'Reprocess request' $L/hal-test-$v.txt)"
	ls -l $R/out/$v
	mkdir -p $L/$v; cp $R/out/$v/* $L/$v/ 2>/dev/null
	sleep 2
done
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
