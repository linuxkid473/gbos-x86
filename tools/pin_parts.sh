#!/bin/sh
# pin_parts.sh [PARTS_DIR] [--check]: record (default) or check lapis/parts.sha256, the size and sha256 of each of Google's partitions
# that ./build.sh extracts from the recovery image (system_a vendor_a product_a system_ext_a system_dlkm_a vendor_dlkm_a).
#
# build.sh checks every partition it extracts against this file, so a new Google build needs no recovery.zip checksum: the
# partitions come from Google's delta OTA (tools/ota_apply.py) or the recovery image when porting, and they are what the stick,
# the patches (usb/patched/MANIFEST) and the laptops' delta-built super.img all use. tools/port_build.sh --write runs this.
# Default PARTS_DIR: lapis/parts. --check: exit 1 (and say which) when PARTS_DIR does not match the file.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
PARTS=$ROOT/lapis/parts; CHECK=0
for a in "$@"; do case "$a" in --check) CHECK=1;; -h|--help) sed -n '2,8p' "$0"; exit 0;; *) PARTS=$a;; esac; done
PIN=${GBOS_PARTS_PIN:-$ROOT/lapis/parts.sha256}
NAMES="system_a vendor_a product_a system_ext_a system_dlkm_a vendor_dlkm_a"
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
if [ $CHECK = 1 ]; then
  [ -s "$PIN" ] || { echo "no $PIN"; exit 1; }
  bad=0
  for n in $NAMES; do
    want=$(awk -v f="$n.img" '$3 == f { print $1, $2 }' "$PIN")
    [ -n "$want" ] || { echo "$n.img: not in $(basename "$PIN")"; bad=1; continue; }
    [ -f "$PARTS/$n.img" ] || { echo "$n.img: missing in $PARTS"; bad=1; continue; }
    sz=$(wc -c < "$PARTS/$n.img" | tr -d ' ')
    [ "$sz" = "${want#* }" ] || { echo "$n.img: $sz bytes, expected ${want#* }"; bad=1; continue; }
    [ "$(sha "$PARTS/$n.img")" = "${want%% *}" ] || { echo "$n.img: sha256 differs from $(basename "$PIN")"; bad=1; continue; }
    echo "$n.img: ok"
  done
  exit $bad
fi
BID=$(sed -n 's/^BUILD_ID=//p' "$ROOT/lapis/BUILD" | head -n 1)
{ echo "# Google build $BID: sha256, bytes and file of each partition build.sh extracts (tools/pin_parts.sh made it from lapis/parts)"
  for n in $NAMES; do
    [ -s "$PARTS/$n.img" ] || { echo "pin_parts: missing $PARTS/$n.img" >&2; exit 1; }
    echo "$(sha "$PARTS/$n.img") $(wc -c < "$PARTS/$n.img" | tr -d ' ') $n.img"
  done; } > "$PIN.part"
mv -f "$PIN.part" "$PIN"
echo "wrote $PIN (Google build $BID)"
