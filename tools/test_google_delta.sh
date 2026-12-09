#!/bin/sh
# Tests of the Updater app's Google-delta path (updater-app/src/org/gbos86/updater/core/GoogleDelta.java).
#   sh tools/test_google_delta.sh [G PKG LINES]     prints GOOGLE_DELTA_TEST_PASS
# Always: the signed delta list (gbos86-google-delta.feed) is parsed and every kind of bad list is refused.
# With Google's data (not in git): applies a real Google delta OTA PKG to the installed set G (super.img + super.layout of the old
# build, installer/ota from tools/fetch_ota_runtime.sh) through usb/sysupdate.sh super-part and ota_extractor, exactly as the app
# does, and checks the new super.img against LINES (the new build's google_part/google_super lines, tools/super_parts.py).
# Default data: build/ota/e2e/old, build/ota/pkg-*.zip, build/ota/e2e/new/google.txt (skipped with a note when missing).
# Needs ~12 GB free next to G for the run (new super.img + one partition's source and result).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
[ -n "${JAVA_HOME:-}" ] && PATH=$JAVA_HOME/bin:$PATH
command -v javac >/dev/null && command -v openssl >/dev/null || { echo "needs javac (JDK 17+) and openssl" >&2; exit 1; }
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT HUP INT TERM
die() { echo "FAIL: $*"; exit 1; }

mkdir -p "$T/cls" "$T/list"
javac -encoding UTF-8 --release 8 -Xlint:-options -d "$T/cls" "$ROOT"/updater-app/src/org/gbos86/updater/core/*.java \
  "$ROOT/updater-app/test/org/gbos86/updater/core/GoogleDeltaTest.java" || die "javac"

# signed lists
L=$T/list
for k in key other; do
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$L/$k.pem" 2>/dev/null
done
openssl rsa -in "$L/key.pem" -noout -modulus | sed 's/^Modulus=//' > "$L/key.mod"
U=https://ota.googlezip.net/packages/ota-api/package
S1=$(printf a | sha256sum | cut -c1-64)
sign() { # NAME [KEY]: signs $L/body into $L/NAME
  openssl dgst -sha256 -sign "$L/${2:-key}.pem" -out "$L/s.bin" "$L/body"
  { cat "$L/body"; printf 'rsa3072-sha256 %s\n' "$(od -An -tx1 -v "$L/s.bin" | tr -d ' \n')"; } > "$L/$1"
}
body() { # lines on stdin, the end line added
  { echo "gbos86-google-delta 1"; cat; } > "$L/b0"; { cat "$L/b0"; echo "end $(wc -l < "$L/b0")"; } > "$L/body"
}
good() { printf 'to 17068098\ndelta 16833189 %s/5905045eb21d0f4581cf6cd344534f141a3a9b55.zip 120516481 %s\ndelta 16693588 %s/%s.zip 130000000 %s\n' \
  "$U" "$S1" "$U" "$(printf b | sha1sum | cut -c1-40)" "$S1"; }
good | body; sign list.good; sign list.otherkey other
good | sed 's#ota.googlezip.net#example.com#' | body; sign list.badurl
{ good; echo "note hi"; } | body; sign list.unknown
good | body; sed -i 's/^end .*/end 9/' "$L/body"; sign list.badend
{ good; good | sed -n 2p; } | body; sign list.twice
good | sed 1d | body; sign list.noto
good | body; sed -i 1s/1$/2/ "$L/body"; sign list.header
java -cp "$T/cls" org.gbos86.updater.core.GoogleDeltaTest list "$L" || die "delta list"

# Google's real delta
G=${1:-$ROOT/build/ota/e2e/old}
PKG=${2:-$(ls "$ROOT"/build/ota/pkg-*.zip 2>/dev/null | head -n 1)}
LINES=${3:-$ROOT/build/ota/e2e/new/google.txt}
if [ -f "$G/super.img" ] && [ -n "$PKG" ] && [ -f "$PKG" ] && [ -f "$LINES" ] && [ -f "$G/installer/ota/bin/ota_extractor" ]; then
  W=$(dirname "$G")/delta-test.work
  rm -rf "$W"; mkdir -p "$W"
  java -cp "$T/cls" org.gbos86.updater.core.GoogleDeltaTest e2e "$G" "$PKG" "$LINES" "$W" "$ROOT/usb/sysupdate.sh"; R=$?
  rm -rf "$W"
  [ $R = 0 ] || die "Google delta end to end"
else
  echo "note: no Google data for the end-to-end run ($G/super.img, build/ota/pkg-*.zip, $LINES, $G/installer/ota): skipped"
fi
echo GOOGLE_DELTA_TEST_PASS
