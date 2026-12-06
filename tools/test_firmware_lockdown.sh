#!/bin/sh
# Shell unit test of the safety pieces taken from alesimula/project-churro (HANDOFF.md 2026-12-01), against fake trees (no root,
# nothing touches the machine):
#   gbos_firmware_lockdown   fwupd / futility / flashrom & co. hidden or unusable
#   gbos_effects_on_cpu      camera effects on the CPU when there is no NPU
#   gbos_stage0_fstab_overlay + gbos_has_emmc   vold limited to USB (second NVMe always, MMC when an eMMC disk exists)
#   gbos_pstore_release      EFI pstore records deleted once copied
# plus the check_tpm_clear wiring. Each function is pulled out of hook.sh, so what is tested is what boots.
#   sh tools/test_firmware_lockdown.sh        Prints FIRMWARE_LOCKDOWN_TEST_PASS.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
HOOK=$HERE/../usb/hook.sh
T=$(mktemp -d "${TMPDIR:-/tmp}/fwlock.XXXXXX"); trap 'rm -rf "$T"' EXIT
fails=0; n=0
ok()  { n=$((n+1)); echo "ok   $1"; }
bad() { n=$((n+1)); fails=$((fails+1)); echo "FAIL $1"; }
block() { # start-marker end-marker
  sed -n "/^# --- $1/,/^# --- $2 ---/p" "$HOOK" > "$T/block.sh"
  [ -s "$T/block.sh" ] || { echo "FAIL: marker block '$1' not found"; exit 1; }
  . "$T/block.sh"
}

# ---------------------------------------------------------------- firmware lockdown
block "firmware lockdown" "end firmware lockdown"
R=$T/root; mkdir -p "$R/vendor/etc/init" "$R/vendor/etc/vintf/manifest" "$R/vendor/bin"
for f in fwupd futility-executor fwtool vpd vpd-executor flashrom; do echo "service $f" > "$R/vendor/etc/init/$f.rc"; done
echo '<manifest/>' > "$R/vendor/etc/vintf/manifest/vendor.google.desktop.futility-executor.xml"
echo '<manifest/>' > "$R/vendor/etc/vintf/manifest/vendor.google.desktop.vpd_executor.vpd-executor.xml"
for b in flashrom futility vpd fwtool elogtool fwupdmgr fwupd-binder fwupd_blocking_update crossystem; do echo bin > "$R/vendor/bin/$b"; done
: > "$T/binds"
mount() { [ "$1" = --bind ] && echo "$2 -> $3" >> "$T/binds"; }
out=$(gbos_firmware_lockdown "$R")
for f in fwupd futility-executor fwtool; do
  grep -qx "/tmp/empty.rc -> $R/vendor/etc/init/$f.rc" "$T/binds" && ok "$f.rc hidden" || bad "$f.rc not hidden"
done
for f in vpd vpd-executor flashrom; do
  grep -q "init/$f.rc" "$T/binds" && bad "$f.rc hidden (must stay: system_server waits for the VPD executor)" || ok "$f.rc kept"
done
grep -q "futility-executor.xml -> .*vendor.google.desktop.futility-executor.xml" "$T/binds" && ok "futility-executor VINTF hidden" || bad "futility-executor VINTF"
grep -q "vpd-executor.xml" "$T/binds" && bad "VPD executor VINTF hidden" || ok "VPD executor VINTF kept"
for b in flashrom futility vpd fwtool elogtool fwupdmgr fwupd-binder fwupd_blocking_update; do
  grep -qx "/dev/null -> $R/vendor/bin/$b" "$T/binds" && ok "$b bound to /dev/null" || bad "$b not made unusable"
done
grep -q "bin/crossystem" "$T/binds" && bad "crossystem touched (hook.sh binds its own stub)" || ok "crossystem left to the stub"
echo "$out" | grep -qx "8 firmware tools made unusable" && ok "summary: $(echo "$out" | tail -n 1)" || bad "summary: '$out'"
unset -f mount
grep -q '^gbos_firmware_lockdown /new ' "$HOOK" && ok "hook.sh runs the lockdown" || bad "hook.sh never runs gbos_firmware_lockdown"
grep -q 'FW_LOCKDOWN\|FIRMWARE_LOCKDOWN=' "$HOOK" && bad "a switch turns the lockdown off" || ok "no switch to turn it off"

# ---------------------------------------------------------------- camera effects
block "camera effects accelerator" "end camera effects accelerator"
cat > "$T/eff.json" <<'EOF'
{ "stream_manipulators": [ { "VcEffects": { "segmentation_litert_accelerator": "Npu", "relighting_litert_accelerator":"Npu",
  "retouch_litert_accelerator": "Npu", "face_litert_accelerator": "Cpu" } } ] }
EOF
if gbos_effects_on_cpu "$T/eff.json" "$T/eff.out"; then
  c=$(grep -o '"Cpu"' "$T/eff.out" | wc -l | tr -d ' ')
  { [ "$c" = 4 ] && ! grep -q Npu "$T/eff.out"; } && ok "effects: 3 NPU models on the CPU" || bad "effects: '$(cat "$T/eff.out")'"
else bad "effects: config with Npu not rewritten"; fi
echo '{ "stream_manipulators": [] }' > "$T/eff2.json"
gbos_effects_on_cpu "$T/eff2.json" "$T/eff2.out" && bad "effects: rewrote a config without Npu" || ok "effects: config without NPU left alone"
# MIPI (libcamera) config: a copy of the effective USB one, the rest of the folder kept. mount is faked (no root): the copy back
# then lands in the same folder, which is what a tmpfs over it would show.
C=$T/cam; mkdir -p "$C/sensors"; echo '{ "usb": 1 }' > "$C/effect_config_usb.json"; echo s > "$C/sensors/ov.json"; echo y > "$C/x.yaml"
mount() { echo "mount $*" >> "$T/mipi.log"; }
gbos_effects_mipi "$C" "$T/vcam"; rc=$?
{ [ $rc = 0 ] && cmp -s "$C/effect_config_usb.json" "$C/effect_config_mipi.json" && [ -f "$C/sensors/ov.json" ] && [ -f "$C/x.yaml" ] \
  && grep -q "tmpfs $C\$" "$T/mipi.log"; } && ok "effects: MIPI config added as a copy of the USB one" || bad "effects: MIPI config (rc $rc)"
: > "$T/mipi.log"; gbos_effects_mipi "$C" "$T/vcam"; rc=$?
{ [ $rc = 1 ] && [ ! -s "$T/mipi.log" ]; } && ok "effects: existing MIPI config left alone" || bad "effects: MIPI config replaced (rc $rc)"
mount() { return 1; }; rm -f "$C/effect_config_mipi.json"
gbos_effects_mipi "$C" "$T/vcam"; rc=$?
{ [ $rc = 2 ] && [ ! -e "$C/effect_config_mipi.json" ]; } && ok "effects: failed mount reported, folder unchanged" || bad "effects: failed mount (rc $rc)"
unset -f mount
grep -q '^gbos_effects_mipi /new/vendor/etc/camera ' "$HOOK" && ok "hook.sh adds the MIPI config" || bad "hook.sh never runs gbos_effects_mipi"
awk '/^gbos_effects_mipi \/new/{m=NR} /for _ec in \/new\/vendor\/etc\/camera/{c=NR} END{exit !(m>c && c>0)}' "$HOOK" \
  && ok "MIPI config copied after the CPU rewrite" || bad "MIPI config copied before the CPU rewrite"

# ---------------------------------------------------------------- vold rules
sed -n '/^gbos_stage0_fstab_overlay() {/,/^}/p; /^gbos_has_emmc() {/,/^}/p' "$HOOK" > "$T/fstab.sh"; . "$T/fstab.sh"
# Google's lines, spacing as in the lapis vendor image
cat > "$T/fstab" <<'EOF'
/dev/block/by-name/userdata /data ext4 noatime wait,check
/devices/*/nvme/nvme[1-9]*/* auto   auto     defaults voldmanaged=sdcard1:auto
/devices/*/mmc_host*      auto      auto     defaults voldmanaged=sdcard1:auto
/devices/*/usb*           auto      auto     defaults voldmanaged=usb:auto
EOF
r=$(gbos_stage0_fstab_overlay "$T/fstab" 1 0)
{ ! echo "$r" | grep -q 'nvme\[1-9\]' && echo "$r" | grep -q mmc_host && echo "$r" | grep -q 'voldmanaged=usb' && echo "$r" | grep -q '^LABEL=gbos-data'; } \
  && ok "vold, no eMMC: second NVMe gone, SD and USB kept" || bad "vold, no eMMC: $r"
r=$(gbos_stage0_fstab_overlay "$T/fstab" 1 1)
{ ! echo "$r" | grep -q 'nvme\[1-9\]' && ! echo "$r" | grep -q mmc_host && echo "$r" | grep -q 'voldmanaged=usb'; } \
  && ok "vold, eMMC disk: NVMe and MMC gone, USB kept" || bad "vold, eMMC: $r"
r=$(gbos_stage0_fstab_overlay "$T/fstab" 0 1)
[ "$(echo "$r" | grep -c voldmanaged)" = 0 ] && ok "vold, stick not hidden: no vold rule left" || bad "vold, USB off: $r"
r=$(gbos_stage0_fstab_overlay "$T/fstab" 1)
echo "$r" | grep -q mmc_host && ok "vold: two arguments (old callers) keep the MMC rule" || bad "vold two args: $r"
mkdir -p "$T/sys/bus/mmc/devices/mmc0:0001" "$T/sys/bus/mmc/devices/mmc1:aaaa"
echo SD > "$T/sys/bus/mmc/devices/mmc1:aaaa/type"
[ "$(SYS=$T/sys gbos_has_emmc)" = 0 ] && ok "eMMC detection: SD card only -> 0" || bad "eMMC detection with SD card"
echo MMC > "$T/sys/bus/mmc/devices/mmc0:0001/type"
[ "$(SYS=$T/sys gbos_has_emmc)" = 1 ] && ok "eMMC detection: MMC card -> 1" || bad "eMMC detection with eMMC"
[ "$(SYS=$T/nosys gbos_has_emmc)" = 0 ] && ok "eMMC detection: no MMC bus -> 0" || bad "eMMC detection without bus"
grep -q 'gbos_stage0_fstab_overlay "$F" "$VOLD_USB_OK" "$GBOS_EMMC"' "$HOOK" && ok "hook.sh passes the eMMC flag" || bad "hook.sh eMMC flag wiring"

# ---------------------------------------------------------------- pstore
block "pstore release" "end pstore release"
P=$T/pstore; C=$T/copy; mkdir -p "$P" "$C"
echo crash1 > "$P/dmesg-efi-1"; cp "$P/dmesg-efi-1" "$C/"
echo crash2 > "$P/dmesg-efi-2"; echo short > "$C/dmesg-efi-2"     # copy truncated
echo crash3 > "$P/dmesg-efi-3"                                     # not copied
r=$(gbos_pstore_release "$P" "$C")
{ [ "$r" = "2 1" ] && [ ! -e "$P/dmesg-efi-1" ] && [ -e "$P/dmesg-efi-2" ] && [ -e "$P/dmesg-efi-3" ]; } \
  && ok "pstore: copied record deleted, truncated and missing copies kept ($r)" || bad "pstore: got '$r'"
rm -rf "$P"/*; [ "$(gbos_pstore_release "$P" "$C")" = "0 0" ] && ok "pstore: empty store -> 0 0" || bad "pstore empty"
grep -q 'cp -r /sys/fs/pstore $L/pstore-prev' "$HERE/../usb/stage0_init.sh" && ok "stage0 copies pstore to pstore-prev (what the release checks)" || bad "stage0 pstore copy changed"

# ---------------------------------------------------------------- check_tpm_clear
grep -q '^  rm -f /tmp/sysinit/check_tpm_clear.rc' "$HOOK" && ok "check_tpm_clear.rc removed from the system init copy" || bad "check_tpm_clear still starts"

echo "$n checks, $fails failed"
[ $fails = 0 ] && echo FIRMWARE_LOCKDOWN_TEST_PASS || exit 1
