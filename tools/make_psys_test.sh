#!/bin/sh
# Write the one-boot PSYS test (tools/psys_test_run.sh with usb/kmod/intel-ipu6-psys.ko appended
# as base64) to OUT, to be copied to the stick as gbos/run.sh (needs RUN_SH_BACKCHANNEL=1).
#   tools/make_psys_test.sh [OUT]    (default build/psys-test/run.sh)
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
KO=$ROOT/usb/kmod/intel-ipu6-psys.ko
OUT=${1:-$ROOT/build/psys-test/run.sh}
mkdir -p "$(dirname "$OUT")"
SHA=$(sha256sum "$KO" | cut -d' ' -f1)
sed "s/__KO_SHA256__/$SHA/" "$ROOT/tools/psys_test_run.sh" > "$OUT"
echo "__KO_BASE64__" >> "$OUT"
base64 -w 76 "$KO" >> "$OUT"
# Self-check: the embedded module decodes back to the same bytes.
[ "$(sed -n '/^__KO_BASE64__$/,$p' "$OUT" | sed 1d | base64 -d | sha256sum | cut -d' ' -f1)" = "$SHA" ]
sh -n "$OUT"
echo "$OUT ($(wc -c < "$OUT") bytes, module $SHA)"
