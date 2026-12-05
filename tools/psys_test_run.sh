# Phase-1 hardware test of Intel's IPU6 PSYS driver (tools/build_ipu6_psys.sh), run once as root
# through the RUN_SH_BACKCHANNEL debug channel (gbos.cfg RUN_SH_BACKCHANNEL=1). Not used directly:
# tools/make_psys_test.sh appends the module (base64) and writes the stick's gbos/run.sh, because
# Android sees only the current boot's log folder (boot 27: logs/psys was not visible). Output goes
# to logs/boot-N/run.log. Loads the module once and reports whether /dev/ipu-psys0 appears and what
# the kernel says; it does not unload it (reboot to undo). Nothing else is changed.
KO=/data/local/tmp/intel-ipu6-psys.ko
echo "== psys test $(date) on $(uname -r) $(cat /proc/version | sed -n 's/.*\(#[0-9]*\).*/\1/p')"
echo "== before"; ls -l /dev/ipu* 2>&1; grep -E '^intel_ipu6' /proc/modules
ls -l /sys/bus/auxiliary/devices/ 2>&1 | grep -i ipu
echo "== module"
sed -n '/^__KO_BASE64__$/,$p' "$0" | sed 1d | base64 -d > "$KO"
ls -l "$KO" 2>&1; sha256sum "$KO" 2>&1; echo "expected: __KO_SHA256__"
mark=$(dmesg | wc -l)
insmod "$KO" async_fw_init=0; echo "insmod status $?"
sleep 5
echo "== after"; ls -l /dev/ipu* 2>&1; grep -E '^intel_ipu6' /proc/modules
for d in /sys/bus/auxiliary/devices/*psys*; do echo "$d -> $(readlink $d/driver 2>&1)"; done
echo "== kernel messages since insmod"
dmesg | tail -n +$((mark + 1)) | grep -v 'avc:' | grep -i -E 'ipu|psys|firmware|cpd|buttress|mmu|error|warn|bug|oops|call trace' | head -200
echo "== camera processes"; ps -A 2>/dev/null | grep -E 'ipu6-loopback|camera' | head
rm -f "$KO"
echo "== done $(date)"
exit 0
