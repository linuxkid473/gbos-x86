#!/bin/sh
# run_tests.sh: run every tools/test_*.sh (or the ones named) and print one line per test, then a summary.
#   sh tools/run_tests.sh                 all tests
#   sh tools/run_tests.sh boot_tuning ksu only these (with or without the test_ prefix / .sh suffix)
#   TEST_TIMEOUT=300 (seconds per test)   TEST_LOGS=DIR (keep each test's output there; default: a temp dir, kept on failure)
# Tests listed in tools/tests.skip (name, then the reason) are reported as SKIP: they need things a plain Linux machine or a
# CI runner does not have (Google's OS images in lapis/parts, the gbos-ksrc docker volume, a built kernel, root).
# Exit status: 0 when nothing failed.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 2
SKIPF=$ROOT/tools/tests.skip
LOGS=${TEST_LOGS:-$(mktemp -d "${TMPDIR:-/tmp}/gbos-tests.XXXXXX")}
mkdir -p "$LOGS"
if [ $# -gt 0 ]; then
  LIST=; for a in "$@"; do a=${a#tools/}; a=${a#test_}; a=${a%.sh}; LIST="$LIST tools/test_$a.sh"; done
else
  LIST=$(ls tools/test_*.sh)
fi
pass=0; fail=0; skip=0; FAILED=
for t in $LIST; do
  n=$(basename "$t" .sh); n=${n#test_}
  [ -f "$t" ] || { echo "FAIL  $n (no such test)"; fail=$((fail+1)); FAILED="$FAILED $n"; continue; }
  why=$(awk -v n="$n" '$1 == n { $1 = ""; sub(/^ /, ""); print; exit }' "$SKIPF" 2>/dev/null)
  if [ -n "$why" ] && [ $# -eq 0 ]; then echo "SKIP  $n ($why)"; skip=$((skip+1)); continue; fi
  s=$(date +%s)
  timeout "${TEST_TIMEOUT:-300}" sh "$t" > "$LOGS/$n.log" 2>&1; rc=$?
  d=$(( $(date +%s) - s ))
  if [ $rc = 0 ]; then echo "PASS  $n (${d}s)"; pass=$((pass+1))
  else
    [ $rc = 124 ] && r="timed out" || r="exit $rc"
    echo "FAIL  $n ($r, ${d}s): $(grep -v '^[[:space:]]*$' "$LOGS/$n.log" | tail -1 | cut -c1-160)"
    fail=$((fail+1)); FAILED="$FAILED $n"
  fi
done
echo "== $pass passed, $fail failed, $skip skipped${FAILED:+ (failed:$FAILED)}"
if [ $fail = 0 ] && [ -z "${TEST_LOGS:-}" ]; then rm -rf "$LOGS"; else echo "== logs: $LOGS"; fi
[ $fail = 0 ]
