#!/bin/sh
# Host test for gbos_dmi_modules (usb/hwdetect.sh): DMI-only drivers are found from the DMI modalias, which busybox
# modprobe never matched (it cuts the modalias and the alias pattern at the first "."; Latitude 7320, boot 47).
#   sh tools/test_dmi_coldplug.sh
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*"; exit 1; }

. "$ROOT/usb/hwdetect.sh"

mkdir -p "$T/sys/class/dmi/id"
cat > "$T/modules.alias" <<'EOF'
alias pci:v00008086d00009A19sv*sd*bc*sc*i* intel_ipu6
alias dmi*:svn*DellInc.*:ct*8*: dell_laptop
alias dmi*:svn*DellInc.*:ct*32*: dell_laptop
alias dmi*:svn*DellInc.*: dell_pc
alias dmi*:svn*LENOVO*:pvrThinkPad*: thinkpad_acpi
alias dmi*:svn*SAMSUNGELECTRONICSCO.,LTD.*:pn*N150P*: samsung_laptop
EOF

dmi() {
  printf '%s\n' "$1" > "$T/sys/class/dmi/id/modalias"
  GBOS_SYSFS_ROOT="$T/sys" GBOS_MODALIAS="$T/modules.alias" gbos_dmi_modules | tr '\n' ' '
}

# The Latitude 7320 Detachable's modalias from boot 47's kmsg.log.
got=$(dmi 'dmi:bvnDellInc.:bvr1.49.0:bd07/27/2026:br1.49:svnDellInc.:pnLatitude7320Detachable:pvr:rvnDellInc.:rn0TNW0H:rvrA01:cvnDellInc.:ct32:cvr:sku0A45:')
[ "$got" = "dell_laptop dell_pc " ] || fail "Latitude 7320: got '$got'"

# A Dell desktop (chassis 3): dell_pc only. ct*8* must not match ct3.
got=$(dmi 'dmi:bvnDellInc.:bvr1.0:bd01/01/2020:br1.0:svnDellInc.:pnOptiPlex7070:pvr:rvnDellInc.:rn0:rvrA00:cvnDellInc.:ct3:cvr:')
[ "$got" = "dell_pc " ] || fail "Dell desktop: got '$got'"

# "." and "," in a pattern are literal.
got=$(dmi 'dmi:bvnX:svnSAMSUNGELECTRONICSCO.,LTD.:pnN150P:ct10:')
[ "$got" = "samsung_laptop " ] || fail "Samsung: got '$got'"
got=$(dmi 'dmi:bvnX:svnSAMSUNGELECTRONICSCOx,LTDx:pnN150P:ct10:')
[ "$got" = "" ] || fail "'.' matched any character: got '$got'"

# No DMI modalias: nothing, no error.
rm -f "$T/sys/class/dmi/id/modalias"
got=$(GBOS_SYSFS_ROOT="$T/sys" GBOS_MODALIAS="$T/modules.alias" gbos_dmi_modules) || fail "no modalias: non-zero status"
[ -z "$got" ] || fail "no modalias: got '$got'"

# The coldplug pass hands DMI modules to modprobe, not the raw dmi: modalias.
grep -q "grep -v '^dmi:'; gbos_dmi_modules; }" "$ROOT/usb/hwdetect.sh" || fail "gbos_coldplug_pass does not use gbos_dmi_modules"

echo "test_dmi_coldplug: PASS"
