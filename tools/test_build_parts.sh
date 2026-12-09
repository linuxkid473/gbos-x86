#!/bin/sh
# build.sh takes Google's partitions by their own checksums (lapis/parts.sha256, tools/pin_parts.sh), not the recovery.zip's:
# pin_parts.sh records and checks; build.sh's have_parts re-extracts another build's partitions; fetch downloads recovery.zip
# without a file checksum only as "parts-checked", skips a complete one, and still checks a sha256 when one is given.
# Prints BUILD_PARTS_TEST_PASS.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }
NAMES="system_a vendor_a product_a system_ext_a system_dlkm_a vendor_dlkm_a"
mkdir -p "$T/r/lapis/parts" "$T/r/tools"
cp "$ROOT/tools/pin_parts.sh" "$T/r/tools/"; printf 'BOARD=lapis\nBUILD_ID=123\n' > "$T/r/lapis/BUILD"
for n in $NAMES; do echo "data of $n" > "$T/r/lapis/parts/$n.img"; done
PP() { sh "$T/r/tools/pin_parts.sh" "$@"; }

PP "$T/r/lapis/parts" >/dev/null && [ "$(grep -c '\.img$' "$T/r/lapis/parts.sha256")" = 6 ] && head -n 1 "$T/r/lapis/parts.sha256" | grep -q '^# Google build 123:' \
  && ok "pin_parts writes 6 partitions and the build id" || bad "pin_parts write: $(cat "$T/r/lapis/parts.sha256")"
PP "$T/r/lapis/parts" --check >/dev/null && ok "--check: unchanged partitions pass" || bad "--check unchanged"
echo "data of vendor_x" > "$T/r/lapis/parts/vendor_a.img"   # same size, other bytes
PP "$T/r/lapis/parts" --check 2>&1 | grep -q "vendor_a.img: sha256 differs" && ok "--check: same size, other content refused" || bad "--check content"
echo "longer data of vendor_a" > "$T/r/lapis/parts/vendor_a.img"
PP "$T/r/lapis/parts" --check 2>&1 | grep -q "vendor_a.img: .* bytes, expected" && ok "--check: other size refused" || bad "--check size"
rm "$T/r/lapis/parts/vendor_a.img"
PP "$T/r/lapis/parts" --check 2>&1 | grep -q "vendor_a.img: missing" && ok "--check: missing partition refused" || bad "--check missing"
PP "$T/r/lapis/parts" >/dev/null 2>&1 && bad "pin_parts wrote a pin with a partition missing" || ok "pin_parts refuses a missing partition"
echo "data of vendor_a" > "$T/r/lapis/parts/vendor_a.img"

# build.sh's own have_parts, fetch and partition step, run in $T/r with a fake curl
sed -n '/^PARTS="/p; /^say() /p; /^die() /p; /^sha() /p; /^have_parts() {/,/^}/p; /^fetch() {/,/^}/p' "$ROOT/build.sh" > "$T/fn.sh"
grep -q '^fetch() {' "$T/fn.sh" && grep -q '^have_parts() {' "$T/fn.sh" || { echo "FAIL: build.sh functions not found"; exit 1; }
mkdir -p "$T/bin"
cat > "$T/bin/curl" <<'C'
#!/bin/sh
echo "curl $*" >> "$CURLLOG"
case " $* " in *" -sIL "*) printf 'HTTP/2 200\r\ncontent-length: %s\r\n' "$(wc -c < "$SRC" | tr -d ' ')"; exit 0;; esac
o=; while [ $# -gt 0 ]; do [ "$1" = -o ] && o=$2; shift; done; cp "$SRC" "$o"
C
chmod +x "$T/bin/curl"
echo "the recovery image" > "$T/src.zip"
run() { ( cd "$T/r" && PATH="$T/bin:$PATH" CURLLOG=$T/curl.log SRC=$T/src.zip sh -c ". '$T/fn.sh'; $1" ) > "$T/out" 2>&1; }
PP "$T/r/lapis/parts" >/dev/null
run 'have_parts' && ok "have_parts: this build's partitions" || bad "have_parts current"
echo "an older build's system partition, other size" > "$T/r/lapis/parts/system_a.img"
run 'have_parts' && bad "have_parts accepted another build's partitions" || ok "have_parts: another build's partitions are extracted again"
: > "$T/curl.log"; run 'fetch https://x/recovery.zip lapis/recovery.zip parts-checked' && cmp -s "$T/src.zip" "$T/r/lapis/recovery.zip" \
  && ok "fetch parts-checked: downloads without a file checksum" || bad "fetch parts-checked: $(cat "$T/out")"
: > "$T/curl.log"; run 'fetch https://x/recovery.zip lapis/recovery.zip parts-checked' && ! grep -q -- ' -o ' "$T/curl.log" && grep -q "already here" "$T/out" \
  && ok "fetch parts-checked: a complete file is not downloaded again" || bad "fetch re-downloaded: $(cat "$T/curl.log")"
rm -f "$T/r/lapis/recovery.zip"
run "fetch https://x/recovery.zip lapis/recovery.zip $(printf '%064d' 0)" && bad "fetch accepted a wrong sha256" || { [ ! -f "$T/r/lapis/recovery.zip" ] && grep -q "checksum mismatch" "$T/out" && ok "fetch: a given sha256 is still checked (wrong one: file deleted)" || bad "fetch wrong sha: $(cat "$T/out")"; }
run "fetch https://x/recovery.zip lapis/recovery.zip $(sha256sum "$T/src.zip" | cut -d' ' -f1)" && ok "fetch: right sha256 accepted" || bad "fetch right sha: $(cat "$T/out")"
run 'fetch https://x/a.tar.xz build/dl/a.tar.xz ""' && bad "fetch downloaded without any checksum" || ok "fetch: no checksum and not parts-checked is refused"

# the partition step as build.sh has it: a wrong partition deletes the parts and the zip
grep -q 'sh tools/pin_parts.sh lapis/parts --check' "$ROOT/build.sh" && grep -q 'fetch "$GOOGLE" lapis/recovery.zip "${ZSHA:-parts-checked}"' "$ROOT/build.sh" \
  && ok "build.sh checks the extracted partitions and uses parts-checked only for recovery.zip" || bad "build.sh partition step"
[ "$(grep -c 'parts-checked' "$ROOT/build.sh")" -le 7 ] && ! grep -n 'fetch .*parts-checked' "$ROOT/build.sh" | grep -v 'recovery.zip' | grep -q . \
  && ok "no other download uses parts-checked" || bad "parts-checked used elsewhere"
# the repo's pin matches lapis/BUILD
B=$(sed -n 's/^BUILD_ID=//p' "$ROOT/lapis/BUILD"); head -n 1 "$ROOT/lapis/parts.sha256" | grep -q "^# Google build $B:" && [ "$(grep -c '^[0-9a-f]\{64\} [0-9]* [a-z_]*\.img$' "$ROOT/lapis/parts.sha256")" = 6 ] \
  && ok "lapis/parts.sha256 is for lapis/BUILD's build $B" || bad "lapis/parts.sha256 vs lapis/BUILD"
[ -d "$ROOT/lapis/parts" ] && { sh "$ROOT/tools/pin_parts.sh" --check >/dev/null && ok "lapis/parts here matches lapis/parts.sha256" || bad "lapis/parts here differs from lapis/parts.sha256"; }
[ $fails = 0 ] && echo BUILD_PARTS_TEST_PASS || { echo "$fails FAILED"; exit 1; }
