#!/bin/sh
# Size parsing for the optional zram swap (ZRAM in gbos.cfg, gbos_zram_bytes in usb/hook.sh).
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
sed -n '/^gbos_zram_bytes() {/,/^}/p' "$ROOT/usb/hook.sh" > "$TMP/f.sh"
. "$TMP/f.sh"
MEM=16000000   # kB
ok() { r=$(gbos_zram_bytes "$1" $MEM) || { echo "FAIL: $1 rejected" >&2; exit 1; }
       [ "$r" = "$2" ] || { echo "FAIL: ZRAM=$1 gave '$r', want '$2'" >&2; exit 1; }; }
bad() { if gbos_zram_bytes "$1" $MEM >/dev/null; then echo "FAIL: ZRAM=$1 accepted" >&2; exit 1; fi; }
ok '' ''; ok 0 ''; ok off ''
ok 1 8192000000; ok on 8192000000
ok 50% 8192000000; ok 200% 32768000000
ok 4G 4294967296; ok 2048M 2147483648; ok 512m 536870912
bad 0%; bad 201%; bad abc; bad 0G; bad 10M; bad -1G; bad 4T; bad '%'
grep -q '^gbos_zram_setup$' "$ROOT/usb/hook.sh"
grep -q '^#ZRAM=1$' "$ROOT/usb/gbos.cfg"
echo "zram tests passed"
