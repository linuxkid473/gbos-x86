#!/bin/sh
# fetch_ota_runtime.sh: put AOSP's ota_extractor and everything it needs to run into usb/installer/ota/, so the Updater app can apply
# Google's delta OTA packages on the laptop (Updater.java, GoogleDelta.java) instead of downloading the 7.7 GB recovery image.
#
#   sh tools/fetch_ota_runtime.sh [DEST]          (default usb/installer/ota, tracked in git like the Alpine tools: 17 MB)
#
# ota_extractor is update_engine's own payload code (every delta operation Google uses), a glibc Linux binary from the otatools.zip
# of the AOSP CI build pinned in tools/ota_apply.py (~520 MB download once, cached in build/ota/). Android has no glibc, so the
# runtime brings its own: Debian trixie's ld-linux-x86-64.so.2 + libc/libm/libdl/libpthread/librt (from the gbos-erofs image).
# The app runs  lib64/ld-linux-x86-64.so.2 --library-path lib64 bin/ota_extractor ...  as its own user.
# Debug info is stripped (smaller set); the code is unchanged. Writes DEST/MANIFEST (sha256 of every file) and DEST/VERSION.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
DEST=${1:-$ROOT/usb/installer/ota}
OT=$(python3 -I -c "import sys; sys.path.insert(0, '$ROOT/tools'); import ota_apply; print(ota_apply.otatools())")
BUILD=$(basename "$OT" | sed 's/^otatools-//')
T=$DEST.part; rm -rf "$T"; mkdir -p "$T/bin" "$T/lib64"
# AOSP libraries: the NEEDED closure of bin/ota_extractor inside otatools' lib64/
python3 -I - "$OT" "$T" <<'EOF'
import os, shutil, subprocess, sys
ot, t = sys.argv[1], sys.argv[2]
def needed(p):
    out = subprocess.run(['readelf', '-d', p], capture_output=True, text=True, check=True).stdout
    return [l.split('[')[1].split(']')[0] for l in out.splitlines() if '(NEEDED)' in l]
seen, todo, system = set(), ['bin/ota_extractor'], set()
shutil.copy(os.path.join(ot, 'bin/ota_extractor'), os.path.join(t, 'bin'))
while todo:
    for n in needed(os.path.join(ot, todo.pop())):
        if n in seen:
            continue
        seen.add(n)
        if os.path.exists(os.path.join(ot, 'lib64', n)):
            shutil.copy(os.path.join(ot, 'lib64', n), os.path.join(t, 'lib64'))
            todo.append('lib64/' + n)
        else:
            system.add(n)
open(os.path.join(t, 'system-libs'), 'w').write('\n'.join(sorted(system)) + '\n')
EOF
# glibc from Debian trixie (the gbos-erofs image), only the libraries the closure asked for
Z=; [ "$(getenforce 2>/dev/null)" = Enforcing ] && Z=:z
docker run --rm -u "$(id -u):$(id -g)" -v "$T":/t$Z gbos-erofs sh -ec '
  for n in $(cat /t/system-libs); do cp -L /lib/x86_64-linux-gnu/$n /t/lib64/ 2>/dev/null || cp -L /lib64/$n /t/lib64/; done
  dpkg-query -W -f="glibc \${Version} (Debian libc6)\n" libc6 > /t/glibc-version'
rm "$T/system-libs"
for f in "$T"/bin/* "$T"/lib64/*; do strip --strip-debug "$f" 2>/dev/null || true; done
chmod 755 "$T/bin/ota_extractor" "$T/lib64/ld-linux-x86-64.so.2"
{ echo "ota_extractor from AOSP CI build $BUILD (aosp_cf_x86_64_only_phone-userdebug otatools.zip), debug info stripped"
  cat "$T/glibc-version"; } > "$T/VERSION"; rm "$T/glibc-version"
cat > "$T/NOTICE" <<EOF
Unmodified third-party binaries (debug info stripped), redistributed under their licenses:
- bin/ota_extractor and every lib64/ library except the glibc ones below: the Android Open Source Project (update_engine,
  libchrome, libbrillo, protobuf, BoringSSL, liblz4, zlib, libc++, ...), Apache License 2.0 and the licenses of the bundled
  projects (BSD/MIT-style). Built by AOSP CI build $BUILD; source: https://android.googlesource.com/ (platform/system/update_engine
  and the projects it uses), notices: otatools.zip of that build at ci.android.com.
- lib64/ld-linux-x86-64.so.2, libc.so.6, libm.so.6, libdl.so.2, libpthread.so.0, librt.so.1: the GNU C Library, LGPL 2.1 or later;
  Debian package libc6 $(sed -n 's/^glibc \([^ ]*\).*/\1/p' "$T/VERSION"), source: https://sources.debian.org/src/glibc/
EOF
# the runtime must start here (glibc and our kernel: the same kind of Linux as on the laptop)
# (--help exits 1 after printing its flags)
"$T/lib64/ld-linux-x86-64.so.2" --library-path "$T/lib64" "$T/bin/ota_extractor" --help 2>&1 | grep -q -- '-payload_offset' \
  || { "$T/lib64/ld-linux-x86-64.so.2" --library-path "$T/lib64" "$T/bin/ota_extractor" --help 2>&1 | tail -3; echo "ota_extractor does not start"; exit 1; }
(cd "$T" && find . -type f ! -name MANIFEST | sort | sed 's#^\./##' | while read -r f; do echo "$(sha256sum "$f" | cut -c1-64)  $f"; done > MANIFEST)
rm -rf "$DEST"; mv "$T" "$DEST"
echo "ota runtime: $DEST ($(du -sh "$DEST" | cut -f1), $(wc -l < "$DEST/MANIFEST") files)"
