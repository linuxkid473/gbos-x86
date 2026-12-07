#!/bin/sh
# sysupdate.sh ota-hosts open|close (the Updater's Google-delta download lifts BLOCK_OTA's hosts block, then restores it), on the
# hosts file usb/hook.sh builds, rewritten in place (the bind mount must keep pointing at the same file). Prints OTA_HOSTS_TEST_PASS.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
H=$ROOT/usb/hook.sh
fails=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
hb=$(sed -n '/^if \[ "${BLOCK_OTA:-1}" != 0 \] && \[ -f \/new\/system\/etc\/hosts \]; then$/,/^fi$/p' "$H" | grep -v 'mount --bind\|chmod 644')
[ -n "$hb" ] || { echo "FAIL: BLOCK_OTA hosts block not found in usb/hook.sh"; exit 1; }
mkdir -p "$T/new/system/etc"; printf '127.0.0.1 localhost\n::1 ip6-localhost\n' > "$T/new/system/etc/hosts"
( BLOCK_OTA=1; log() { :; }; eval "$(echo "$hb" | sed "s|/new/|$T/new/|g; s|/tmp/gbos_hosts|$T/hosts|g")" )
cp "$T/hosts" "$T/hosts.blocked"; ln "$T/hosts" "$T/hosts.link"
su() { SU_HOSTS=$T/hosts SU_HOSTSREC=$T/rec/ota-hosts-open SU_KMSG=/dev/null sh "$ROOT/usb/sysupdate.sh" ota-hosts "$@"; }
[ "$(grep -c googlezip "$T/hosts")" = 8 ] && ok "hook's hosts file blocks 4 hosts (v4 + v6)" || bad "hook hosts: $(cat "$T/hosts")"
su open >/dev/null 2>&1 && ! grep -q googlezip "$T/hosts" && grep -qx '127.0.0.1 localhost' "$T/hosts" && ok "open: block lines gone, localhost kept" || bad "open: $(cat "$T/hosts")"
cmp -s "$T/hosts" "$T/hosts.link" && ok "open: rewritten in place (same inode)" || bad "open replaced the file"
su open 2>&1 | grep -q "not blocked" && [ -f "$T/rec/ota-hosts-open" ] && ok "open twice: no-op, record kept" || bad "open twice"
su close >/dev/null 2>&1 && cmp -s "$T/hosts" "$T/hosts.blocked" && [ ! -f "$T/rec/ota-hosts-open" ] && ok "close: exactly the blocked file again" || bad "close: $(diff "$T/hosts.blocked" "$T/hosts")"
su close 2>&1 | grep -q "nothing to restore" && cmp -s "$T/hosts" "$T/hosts.blocked" && ok "close twice: no-op" || bad "close twice"
printf '127.0.0.1 localhost\n' > "$T/hosts"; su open 2>&1 | grep -q "not blocked" && [ ! -f "$T/rec/ota-hosts-open" ] && ok "BLOCK_OTA=0 (no lines): open does nothing" || bad "BLOCK_OTA=0 open"
su close 2>&1 | grep -q "nothing to restore" && [ "$(cat "$T/hosts")" = "127.0.0.1 localhost" ] && ok "BLOCK_OTA=0: close adds nothing" || bad "BLOCK_OTA=0 close"
grep -q '^    ota-open|ota-close)$' "$ROOT/usb/sysupdate.sh" && grep -q '"ota-open"' "$ROOT/updater-app/src/org/gbos86/updater/Updater.java" \
  && grep -q '"ota-close"' "$ROOT/updater-app/src/org/gbos86/updater/Updater.java" && ok "app requests ota-open/ota-close" || bad "request actions"
[ $fails = 0 ] && echo OTA_HOSTS_TEST_PASS || { echo "$fails FAILED"; exit 1; }
