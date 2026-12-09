#!/system/bin/sh
# Run by init right after apexd has activated all APEXes (and before zygote): bind the SHA-NI-free libcrypto (our source-built
# BoringSSL, or Google's with the SHA-NI patch) over every APEX copy whose sha256 a MANIFEST apex line names. Mounts go into init's (default) namespace.
# The "apex" lines of patched/MANIFEST (tools/port_build.py) give the path inside an APEX, the sha256 of the original
# and the patched file; a copy with any other hash is left alone and logged, so a new Google build shows up here.
M=/postinstall/gbos/patched/MANIFEST
[ -f $M ] || { log -t gbos "apex_patch: $M missing"; exit 0; }
while read -r kind rel want file rest; do
  [ "$kind" = apex ] || continue
  P=/postinstall/gbos/$file
  [ -f $P ] || { log -t gbos "apex_patch: $P missing"; continue; }
  # several apex lines may name the same file (our BoringSSL replaces more than one original): a copy bound by an earlier line is skipped
  ours=$(sha256sum $P | cut -d' ' -f1)
  for d in /apex/*; do
    case $d in *@*) continue;; esac
    f=$d/$rel
    [ -f $f ] || continue
    have=$(sha256sum $f | cut -d' ' -f1)
    [ "$have" = "$ours" ] && continue
    if [ "$have" = "$want" ]; then
      mount -o bind $P $f && log -t gbos "apex_patch: patched $f" || log -t gbos "apex_patch: bind FAILED $f"
    else
      log -t gbos "apex_patch: $f left alone (sha256 $have, patch is for $want)"
    fi
  done
done < $M
