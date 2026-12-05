#!/bin/sh
# BLOCK_OTA in usb/hook.sh: one hosts bind mount (a merge once ran the block twice, and the second copy emptied localhost),
# and the gbos_gservices_ota init service rendered for BLOCK_OTA=1 / 0 (empty overrides / null = delete, no "$" left for init).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
H=$ROOT/usb/hook.sh
fails=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }

n=$(grep -c 'mount --bind /tmp/gbos_hosts /new/system/etc/hosts' "$H")
[ "$n" = 1 ] && ok "hosts file bound once" || bad "hosts file bound $n times"

sel=$(sed -n '/^if \[ "${BLOCK_OTA:-1}" != 0 \]; then GBOS_GSERVICES_OTA_BIND=/,/; fi$/p' "$H")
svc=$(grep '^service gbos_gservices_ota ' "$H")
[ -n "$sel" ] && [ -n "$svc" ] || { echo "FAIL: selector or service line not found"; exit 1; }
grep -q '^    start gbos_gservices_ota$' "$H" && ok "service started at boot_completed" || bad "no start line"

render() { # $1 = BLOCK_OTA value ("" = unset); prints the service line as init sees it
  ( if [ -n "$1" ]; then BLOCK_OTA=$1; else unset BLOCK_OTA; fi
    N=7; eval "$sel"
    eval "cat <<EOF
$svc
EOF" )
}
for b in "" 1 0; do
  line=$(render "$b")
  case "$line" in *'$'*) bad "BLOCK_OTA=${b:-unset}: a \$ is left for init: $line" ;; *) ok "BLOCK_OTA=${b:-unset}: no \$ left" ;; esac
  case "$b" in
    0) want='--bind update_url:n: --bind update_required_setup:n: ' ;;
    *) want='--bind update_url:s: --bind update_required_setup:s: ' ;;
  esac
  case "$line" in *"content update --uri content://com.google.android.gsf.gservices/override $want"*) ok "BLOCK_OTA=${b:-unset}: binds" ;;
    *) bad "BLOCK_OTA=${b:-unset}: binds: $line" ;; esac
  case "$line" in *'/postinstall/gbos/logs/boot-7/gservices-ota.txt'*) ok "BLOCK_OTA=${b:-unset}: log path" ;; *) bad "log path: $line" ;; esac
done

# The command itself, run by a shell with a fake content that fails twice (GSF not up yet) then works.
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
cat > "$T/bin/content" <<'EOF'
#!/bin/sh
c=$(cat "$CNT" 2>/dev/null || echo 0); c=$((c + 1)); echo $c > "$CNT"; echo "content $*" >> "$ARGS"
[ $c -ge 3 ]
EOF
printf '#!/bin/sh\n:\n' > "$T/bin/sleep"; printf '#!/bin/sh\necho DATE\n' > "$T/bin/date"
chmod +x "$T/bin/"*
cmd=$(render 1 | sed -n 's|^service gbos_gservices_ota /system/bin/sh -c "\(.*\)"$|\1|p' | sed "s|/postinstall/gbos/logs/boot-7/gservices-ota.txt|$T/log|")
CNT=$T/cnt ARGS=$T/args PATH=$T/bin:$PATH sh -c "$cmd"
[ "$(cat "$T/cnt")" = 3 ] && grep -qx ok "$T/log" && ok "retries until the provider answers, then stops" || bad "retry loop: $(cat "$T/cnt") calls, log: $(cat "$T/log")"

[ $fails = 0 ] && echo BLOCK_OTA_TEST_PASS || { echo "$fails FAILED"; exit 1; }
