#!/bin/sh
# Host rehearsal of the Intel HAL camera path without the laptop: ipu6hal_feeder linked statically
# against a stub libcamhal (stub_camhal.cpp: fake NV12 frames), packed into a small root.tgz, started
# through tools/ipu6hal/ipu6hal-camera.sh for both cameras at once (front ov5675 on camera0 1920x1080,
# rear ov8856 on camera1 1920x1440) in a privileged container (insmod stubbed, a fake /dev/ipu-psys0),
# with channel_client.c playing the libcamera plugin. No media device here: the link release only
# logs that /dev/media0 is missing. Run from the repo root:   sh tools/ipu6hal/rehearsal/run.sh
# Needs the gbos-ipu6hal image and build/intel/out/prefix/include (tools/ipu6hal/build_hal.sh).
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
INC=${IPU6HAL_INCLUDE:-$ROOT/build/intel/out/prefix/include/libcamhal}
# In a git worktree build/ is usually only in the main checkout.
[ -d "$INC/api" ] || INC=$(cd "$(git -C "$ROOT" rev-parse --git-common-dir)/.." && pwd)/build/intel/out/prefix/include/libcamhal
docker run --rm --privileged -v "$ROOT/tools/ipu6hal:/tool:ro" -v "$ROOT/kernel:/kernel:ro" -v "$INC:/inc:ro" \
	gbos-ipu6hal sh -c '
set -eu
W=/work; mkdir -p $W; cd $W
I="-I/kernel -I/inc/api -I/inc/utils -I/inc/linux"
g++ -O2 -Wall -static $I -o ipu6hal_feeder /tool/ipu6hal_feeder.cpp /tool/rehearsal/stub_camhal.cpp
gcc -O2 -Wall -I/kernel -o client /tool/rehearsal/channel_client.c
mkdir -p r/usr/bin r/dev r/sys r/proc && cp ipu6hal_feeder r/usr/bin/
D=/postinstall/gbos/ipu6hal; mkdir -p $D
tar -czf $D/root.tgz -C r .
cp /tool/ipu6hal-camera.sh $D/; echo x > $D/intel-ipu6-psys.ko
# Kernel check: a module for another kernel is refused with a clear line; this one matches.
echo "6.18.0-other #1" > $D/intel-ipu6-psys.ko.kernel
sh $D/ipu6hal-camera.sh --prepare > kmis.log 2>&1 && { cat kmis.log; echo "REHEARSAL FAIL: mismatched module accepted"; exit 1; }
grep -q "was built for kernel 6.18.0-other #1, running" kmis.log || { cat kmis.log; echo "REHEARSAL FAIL: no mismatch line"; exit 1; }
echo "$(uname -r) $(sed -n "s/.*\(#[0-9][0-9]*\).*/\1/p" /proc/version | head -n 1)" > $D/intel-ipu6-psys.ko.kernel
# insmod stub: the node appears 1 s later, as ueventd makes it on the laptop (boot 42).
mkdir -p /stub; printf "#!/bin/sh\necho STUB insmod \$*\n(sleep 1; mknod /dev/ipu-psys0 c 1 3) &\n" > /stub/insmod; chmod +x /stub/insmod
rm -f /dev/ipu-psys0
mkdir -p /data/local/tmp
export PATH=/stub:$PATH
fail() { echo "REHEARSAL FAIL: $*"; cat front.log rear.log 2>/dev/null | grep -v "^$" | tail -30; exit 1; }
sh $D/ipu6hal-camera.sh --prepare > prep.log 2>&1 || fail "prepare"
grep -q "root unpacked" prep.log || fail "prepare did not unpack the root"
# gbos.cfg: front enhancement set (CRLF and quotes, as Windows editors leave them), rear malformed.
printf "CAMERA_INTEL_ENHANCE_FRONT=\"40,20\"\r\nCAMERA_INTEL_ENHANCE_REAR=lots\r\n" > /work/gbos.cfg
export GBOS_CFG=/work/gbos.cfg
# The feeder picks the stub camera by name: STUB_CAMERA reaches it through the chroot.
STUB_CAMERA=ov5675-uf sh $D/ipu6hal-camera.sh --idle-stop 2 /dev/media0 channel:camera0 > front.log 2>&1 & FP=$!
i=0; while ! grep -q "^bridge active:" front.log && [ $i -lt 30 ]; do sleep 0.2; i=$((i + 1)); done
grep -q "^bridge active:" front.log || fail "front not active"
STUB_CAMERA=ov8856-uf sh $D/ipu6hal-camera.sh --sensor ov8856 --rotate 180 --idle-stop 0 /dev/media0 channel:camera1 /cal > rear.log 2>&1 & RP=$!
i=0; while ! grep -q "^bridge active:" rear.log && [ $i -lt 30 ]; do sleep 0.2; i=$((i + 1)); done
grep -q "^bridge active:" rear.log || fail "rear not active"
! grep -q "root unpacked" front.log rear.log || fail "a camera unpacked the root again"
[ "$(grep -c " /data/local/tmp/ipu6root/" /proc/mounts)" = 3 ] || fail "expected 3 binds"
grep "@gbos-camera:" /proc/net/unix | grep -q camera0 || fail "camera0 not listening"
grep "@gbos-camera:" /proc/net/unix | grep -q camera1 || fail "camera1 not listening"
./client camera0 probe > p0.txt; ./client camera1 probe > p1.txt; cat p0.txt p1.txt
grep -q "PROBE max 1920x1440 still 2560x1920 caps 0x2 rotation 0" p0.txt || fail "front probe"
grep -q "PROBE max 1920x1440 still 3264x2448 caps 0x3 rotation 180 focus 7.0" p1.txt || fail "rear probe"
grep -q "PROBE closed by the feeder" p0.txt || fail "probe connection"
! grep -q "camera started" front.log rear.log || fail "a probe started the camera"
./client camera0 70 > c0.txt & C0=$!
ROT=180 ./client camera1 40 > c1.txt
wait $C0 || true
cat c0.txt c1.txt
grep -q "^PASS: camera0 70" c0.txt || fail "camera0 frames"
grep -q "^PASS: camera1 40" c1.txt || fail "camera1 frames"
grep -q "hello 1920x1080" c0.txt || fail "front size"
grep -q "hello 1920x1440" c1.txt || fail "rear size"
sleep 4
grep -q "idle stop after" front.log || fail "front idle stop (2 s)"
grep -q "idle stop after" rear.log || fail "rear idle stop (0 -> 3 s)"
ROT=180 ./client camera1 10 | grep -q "^PASS" || fail "rear reconnect"
# v2 clients: NV12, the app aspect, stills, controls.
./client camera0 30 v2 1280 720 0 0 > v0a.txt; cat v0a.txt
grep -q "^PASS" v0a.txt && grep -q "hello 1920x1080 NV12" v0a.txt || fail "front v2 16:9"
./client camera0 30 v2 1440 1080 2560 1920 > v0b.txt; cat v0b.txt
grep -q "^PASS" v0b.txt && grep -q "hello 1920x1440 NV12" v0b.txt && grep -q "still 2560x1920 cookie 77 flags 0x[0-9a-f]*: ok" v0b.txt || fail "front v2 4:3 + still"
grep -q "STUB config stream 1 2560x1920" front.log || fail "front still output not configured"
ROT=180 ./client camera1 40 v2 1920 1080 3264 2448 > v1a.txt; cat v1a.txt
grep -q "^PASS" v1a.txt && grep -q "still 3264x2448 cookie 77 flags 0x[0-9a-f]*: ok" v1a.txt || fail "rear v2 still"
grep -q "STUB still buffer queued on stream 1" rear.log && grep -q "STUB still buffer queued on stream 2" rear.log || fail "rear still pipe buffers"
grep -q "still 3264x2448 delivered (still pipe" rear.log || fail "rear still log"
grep -q "AF locked in [1-9]" v1a.txt || fail "rear AF trigger did not lock"
grep -q "ISO 400" v1a.txt || fail "rear ISO"
grep -q "STUB set_parameters af=auto .*aelock=1 .*trigger=1 regions=1 region=1640,1232-3280,2464" rear.log || fail "rear controls (rotated region)"
grep -q "first frame sent: frame [0-9]* ([1-9][0-9]* held back, AE converged" rear.log || fail "AE settle"
kill $FP $RP; wait $FP $RP 2>/dev/null || true
sh $D/ipu6hal-camera.sh --release-links ov8856 > rel.log 2>&1 || true
cat rel.log
grep -q "media links" rel.log || fail "release-links did not run the feeder"
! grep -q "REPROCESS" front.log rear.log || fail "raw-reprocessing request"
grep -q "STUB set_parameters af=continuous-video" rear.log || fail "rear did not ask for continuous AF"
grep -q "STUB set_parameters af=other" front.log || fail "front parameters (enhancement only, no AF)"
grep -q "STUB enhancement contrast=40 saturation=20 sharpness=0" front.log || fail "front enhancement"
grep -q "contrast +40, saturation +20" front.log || fail "front log lacks the enhancement"
grep -q "frame 60: luma p1 [0-9]* p50 [0-9]* p99 [0-9]*, chroma 77.3" front.log || fail "picture statistics at frame 60"
! grep -q "STUB enhancement" rear.log || fail "rear got an enhancement from a malformed value"
grep -q "AF continuous" rear.log || fail "rear log lacks AF continuous"
# Low light (default front 150,800,50; ISO 400 -> +20 extra on top of +20), none on the rear.
grep -q "low light up to +50 more (ISO 150-800)" front.log || fail "front low-light default not passed"
grep -q "low light: ISO 400 (smoothed 400) -> saturation +40 (+20 extra)" front.log || fail "front low-light step"
grep -q "STUB enhancement contrast=40 saturation=40 sharpness=0" front.log || fail "front low-light saturation not applied"
! grep -q "low light" rear.log || fail "rear got low light without a setting"
grep -q "AF success, focus distance 2.50" rear.log || fail "rear AF state not logged"
! grep -q "AF local\|AF success" front.log || fail "front logged AF"
# A HAL that refuses the still layout: stills off, preview still served, probe says no still.
STUB_REFUSE_STILL=1 STUB_CAMERA=ov5675-uf sh $D/ipu6hal-camera.sh --idle-stop 2 /dev/media0 channel:camera2 > refuse.log 2>&1 & XP=$!
i=0; while ! grep -q "^bridge active:" refuse.log && [ $i -lt 30 ]; do sleep 0.2; i=$((i + 1)); done
./client camera2 probe | grep -q "still 0x0" || fail "refused still advertised"
./client camera2 20 v2 1440 1080 2560 1920 | grep -q "^PASS" || fail "preview after a refused still layout"
grep -q "REFUSED by the HAL" refuse.log || fail "refusal not logged"
kill $XP; wait $XP 2>/dev/null || true
for d in proc sys dev; do umount /data/local/tmp/ipu6root/$d; done
rm -rf /data/local/tmp/ipu6root
# Update-set copy: wrapper + feeder in installer/ipu6hal/, root.tgz and the PSYS driver from the pack (GBOS_IPU6HAL_PACK).
S=/postinstall/gbos/installer/ipu6hal; mkdir -p $S; cp /tool/ipu6hal-camera.sh ipu6hal_feeder $S/
printf "CAMERA_INTEL_ENHANCE_FRONT=40,20\nCAMERA_INTEL_LOWLIGHT_REAR=200,1000,30\n" > /work/gbos.cfg
GBOS_IPU6HAL_PACK=$D sh $S/ipu6hal-camera.sh --prepare > sprep.log 2>&1 || { cat sprep.log; fail "shipped prepare"; }
grep -q "feeder from $S (update set)" sprep.log || { cat sprep.log; fail "shipped feeder not copied into the root"; }
cmp -s $S/ipu6hal_feeder /data/local/tmp/ipu6root/usr/bin/ipu6hal_feeder || fail "root feeder differs from the shipped one"
# Bright scene: ISO 100, no extra saturation.
STUB_ISO=100 STUB_CAMERA=ov5675-uf GBOS_IPU6HAL_PACK=$D sh $S/ipu6hal-camera.sh --idle-stop 2 /dev/media0 channel:camera3 > bright.log 2>&1 & BP=$!
i=0; while ! grep -q "^bridge active:" bright.log && [ $i -lt 30 ]; do sleep 0.2; i=$((i + 1)); done
./client camera3 40 | grep -q "^PASS" || fail "bright frames"
! grep -q "low light:" bright.log || fail "extra saturation in bright light"
grep -q "STUB enhancement contrast=40 saturation=20 " bright.log || fail "bright: base enhancement"
kill $BP; wait $BP 2>/dev/null || true
# Dark rear with its own setting: ISO 1600 -> the full +30 (no --enhance on the rear: base 0).
STUB_ISO=1600 STUB_CAMERA=ov8856-uf GBOS_IPU6HAL_PACK=$D sh $S/ipu6hal-camera.sh --sensor ov8856 --idle-stop 2 /dev/media0 channel:camera4 > dark.log 2>&1 & DP=$!
i=0; while ! grep -q "^bridge active:" dark.log && [ $i -lt 30 ]; do sleep 0.2; i=$((i + 1)); done
./client camera4 40 | grep -q "^PASS" || fail "dark rear frames"
grep -q "low light: ISO 1600 (smoothed 1600) -> saturation +30 (+30 extra)" dark.log || { cat dark.log | grep -v ^STUB; fail "dark rear low light"; }
grep -q "STUB enhancement contrast=0 saturation=30 " dark.log || fail "dark rear saturation not applied"
kill $DP; wait $DP 2>/dev/null || true
for d in proc sys dev; do umount /data/local/tmp/ipu6root/$d; done
echo "--- front"; grep -v "^STUB" front.log; echo "--- rear"; grep -v "^STUB" rear.log
echo IPU6HAL_REHEARSAL_PASS
'
