#!/bin/sh
# Host test for usb/ror_clear.sh: stub logcat (the RecoverySystem lines of a real boot) and cmd on PATH.
#   tools/test_ror_clear.sh
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail() { echo "test_ror_clear: FAIL: $*" >&2; [ -f "$T/out" ] && cat "$T/out" >&2; exit 1; }
mkdir -p "$T/bin"

# logcat: what NVMe boot 14 logged (the request is logged in Play services' process), plus a forged odd name.
cat > "$T/bin/logcat" <<'EOF'
#!/bin/sh
cat <<'L'
I/RecoverySystem(10262): Package<com.google.android.gms> requesting LSKF
I/RecoverySystem(10262): LSKF Request isValid = true
I/RecoverySystem(666): Package<a;reboot> requesting LSKF
L
EOF
# cmd: "recovery clear-lskf PKG"; the first call fails (request still in flight), then success. Logs its arguments.
cat > "$T/bin/cmd" <<EOF
#!/bin/sh
echo "\$*" >> "$T/calls"
n=\$(wc -l < "$T/calls")
if [ "\$n" -ge 2 ]; then echo "Clear LSKF for packageName: \$3, status: success"; else echo "Clear LSKF for packageName: \$3, status: failure"; fi
EOF
chmod +x "$T/bin/logcat" "$T/bin/cmd"

PATH=$T/bin:$PATH GBOS_ROR_WAIT=0 sh "$ROOT/usb/ror_clear.sh" "$T/out"
[ "$(cat "$T/calls")" = "recovery clear-lskf com.google.android.gms
recovery clear-lskf com.google.android.gms" ] || fail "unexpected cmd calls: $(cat "$T/calls")"
grep -q 'com.google.android.gms prepared resume on reboot: cleared (attempt 2)' "$T/out" || fail "no cleared line"
grep -q 'ignored a request line with an odd package name' "$T/out" || fail "odd package name not ignored"

# Every attempt fails: gives up after GBOS_ROR_TRIES and says so.
: > "$T/calls"; : > "$T/out"
printf '#!/bin/sh\necho "$*" >> "%s/calls"; echo "status: failure"\n' "$T" > "$T/bin/cmd"
PATH=$T/bin:$PATH GBOS_ROR_WAIT=0 GBOS_ROR_TRIES=3 sh "$ROOT/usb/ror_clear.sh" "$T/out"
[ "$(grep -c 'clear-lskf com.google.android.gms' "$T/calls")" = 3 ] || fail "expected 3 attempts"
grep -q 'clear FAILED after 3 attempts' "$T/out" || fail "no failure line"
echo ROR_CLEAR_TEST_PASS
