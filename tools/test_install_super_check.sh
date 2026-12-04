#!/bin/sh
# usb/install.sh's super_check_stick: the stick's super.img against the sha256 its system.manifest lists (a damaged stick once put
# 507 MiB of zeros into an NVMe install, Latitude 5300 2026-11-30). Runs install.sh's own function with stub say/ask/halt_here on a
# fake stick: matching image, damaged image (asks; CONTINUE goes on, anything else halts), stale manifest (other size: not checked),
# no manifest (not checked). Usage: tools/test_install_super_check.sh  (run under dash and bash by run_tests-style callers).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
G=$T/gbos; L=$T/log; mkdir -p "$G" "$L"
sed -n '/^SUPER_OK=0$/,/^}$/p' "$ROOT/usb/install.sh" > "$T/fn.sh"
grep -q '^super_check_stick() {' "$T/fn.sh" || { echo "FAIL: super_check_stick not found in usb/install.sh"; exit 1; }
say() { echo "$*" >> "$T/said"; }
ask() { echo "$1" >> "$T/said"; REPLY=$ANSWER; }
halt_here() { echo "HALT: $1" >> "$T/said"; exit 3; }
. "$T/fn.sh"
fail=0
head -c 1048576 /dev/urandom > "$G/super.img"
SHA=$(sha256sum "$G/super.img" | cut -d' ' -f1)
manifest() { printf 'gbos86-system-set 1\nseq 1\nf %s %s super.img\nf 00 1 hook.sh\n' "$1" "$2" > "$G/system.manifest"; }
# run NAME EXPECT_EXIT EXPECT_SUPER_OK [grep pattern for what was said or logged]
run() {
  rm -f "$T/said" "$L/install.log"
  ( SUPER_OK=0; super_check_stick; echo "SUPER_OK=$SUPER_OK" >> "$T/said" ); _rc=$?
  _ok=$(sed -n 's/^SUPER_OK=//p' "$T/said" 2>/dev/null)
  if [ "$_rc" != "$2" ]; then echo "FAIL $1: exit $_rc, expected $2"; fail=1; return; fi
  if [ "$2" = 0 ] && [ "$_ok" != "$3" ]; then echo "FAIL $1: SUPER_OK=$_ok, expected $3"; fail=1; return; fi
  if [ -n "${4:-}" ] && ! cat "$T/said" "$L/install.log" 2>/dev/null | grep -q "$4"; then echo "FAIL $1: no '$4'"; fail=1; return; fi
  echo "ok $1"
}
ANSWER=
manifest "$SHA" 1048576;            run "matching image"        0 1 "matches system.manifest"
rm -f "$G/system.manifest";         run "no manifest"           0 0 "not in a system.manifest"
manifest "$SHA" 2097152;            run "stale manifest (size)" 0 0 "stale manifest"
# Damage keeps the size: zero 64 KiB in the middle.
dd if=/dev/zero of="$G/super.img" bs=65536 seek=8 count=1 conv=notrunc 2>/dev/null
manifest "$SHA" 1048576
ANSWER=;                            run "damaged, cancelled"    3 0 "HALT: Cancelled"
ANSWER=no;                          run "damaged, other answer" 3 0 "probably damaged"
ANSWER=CONTINUE;                    run "damaged, CONTINUE"     0 0 "Type CONTINUE"
[ $fail = 0 ] && echo "test_install_super_check: PASS"
exit $fail
