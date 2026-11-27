# Phase-1 hardware test of Intel's IPU6 PSYS driver (tools/build_ipu6_psys.sh), run once as root
# through the RUN_SH_BACKCHANNEL debug channel (gbos.cfg RUN_SH_BACKCHANNEL=1; copy this file to
# the stick as gbos/run.sh and the module to gbos/logs/psys/intel-ipu6-psys.ko). Output goes to
# logs/boot-N/run.log. Loads the module once and reports whether /dev/ipu-psys0 appears and what
# the kernel says; it does not unload it (reboot to undo). Nothing else is changed.
KO=/postinstall/gbos/logs/psys/intel-ipu6-psys.ko
echo "== psys test $(date) on $(uname -r) $(cat /proc/version | sed -n 's/.*\(#[0-9]*\).*/\1/p')"
echo "== before"; ls -l /dev/ipu* 2>&1; grep -E '^intel_ipu6' /proc/modules
ls -l /sys/bus/auxiliary/devices/ 2>&1 | grep -i ipu
echo "== module"; ls -l "$KO" 2>&1; sha256sum "$KO" 2>&1
mark=$(dmesg | wc -l)
insmod "$KO" async_fw_init=0; echo "insmod status $?"
sleep 5
echo "== after"; ls -l /dev/ipu* 2>&1; grep -E '^intel_ipu6' /proc/modules
for d in /sys/bus/auxiliary/devices/*psys*; do echo "$d -> $(readlink $d/driver 2>&1)"; done
echo "== kernel messages since insmod"
dmesg | tail -n +$((mark + 1)) | grep -i -E 'ipu|psys|firmware|cpd|buttress|mmu|error|warn|bug|oops' | head -200
echo "== camera bridge state"; ps -A 2>/dev/null | grep -E 'ipu6-loopback|camera' | head
# Side question (2026-11-27): boots 25/26 never logged "gbos: Windows ISP values", so the loaded
# ov5675 may not be ours (usb/modules has gbos_windows_isp). Which one is it?
echo "== ov5675 in use"; grep -E '^ov5675 ' /proc/modules; ls /sys/module/ov5675/parameters 2>&1
echo "loaded: refcnt $(cat /sys/module/ov5675/refcnt 2>&1), taint $(cat /sys/module/ov5675/taint 2>&1), coresize $(cat /sys/module/ov5675/coresize 2>&1) (ours: has /sys/module/ov5675/parameters/gbos_windows_isp)"
for f in $(find / -xdev -name 'ov5675.ko*' 2>/dev/null; find /vendor_dlkm /vendor /system_dlkm /lib/modules -name 'ov5675.ko*' 2>/dev/null); do
	echo "$f $(sha256sum "$f" 2>/dev/null | cut -c1-16) srcversion=$(strings "$f" 2>/dev/null | grep -m1 '^srcversion=' | cut -d= -f2) windows_isp=$(strings "$f" 2>/dev/null | grep -c gbos_windows_isp)"
done | sort -u
echo "== done $(date)"
