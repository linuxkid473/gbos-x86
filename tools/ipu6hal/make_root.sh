#!/bin/sh
# Assemble the small Linux root the IPU6 HAL test runs in on the laptop (chroot from Android):
# glibc and the other system libraries the HAL needs (from this Debian trixie image), Intel's
# closed -ipu6 libraries, libcamhal, the test tool, and the camera config made by make_config.py.
# Runs inside gbos-ipu6hal with /src = build/intel, /out = build/intel/out, /root = the root
# (build/ipu6hal-root, whose etc/camera/ipu6 make_config.py has filled). Writes /root.tgz next to it.
set -eu
R=/root
B=/src/ipu6-camera-bins/lib
mkdir -p $R/usr/bin $R/usr/lib/ipu6 $R/lib/x86_64-linux-gnu $R/lib64 $R/dev $R/proc $R/sys $R/tmp \
	$R/run/camera $R/var/cache/camera $R/out
cp /out/ipu6_capture_test $R/usr/bin/
cp /out/ipu6hal_feeder $R/usr/bin/
cp -P /out/prefix/lib/libcamhal.so* $R/usr/lib/ipu6/
cp $B/*-ipu6.so.0 $R/usr/lib/ipu6/
# System libraries: everything the tool, libcamhal and Intel's libraries resolve to outside /usr/lib/ipu6.
export LD_LIBRARY_PATH=$R/usr/lib/ipu6
for f in $R/usr/bin/* $R/usr/lib/ipu6/*.so*; do ldd "$f"; done 2>/dev/null |
	awk '$2 == "=>" && $3 ~ /^\// { print $3 } $1 ~ /^\/lib64\// { print $1 }' | sort -u |
	while read -r l; do
		case "$l" in $R/*) continue;; esac
		case "$l" in
		/lib64/*) cp -L "$l" $R/lib64/ ;;
		*) cp -L "$l" $R/lib/x86_64-linux-gnu/ ;;
		esac
	done
# Anything still unresolved is an error.
if for f in $R/usr/bin/* $R/usr/lib/ipu6/*.so*; do ldd "$f"; done 2>&1 | grep "not found"; then
	echo "unresolved libraries" >&2; exit 1
fi
echo "/usr/lib/ipu6" > $R/etc/ld.so.conf
printf 'root:x:0:0:root:/:/bin/sh\n' > $R/etc/passwd
cd / && tar -czf /root.tgz -C $R .
ls -la $R/lib64 $R/lib/x86_64-linux-gnu | grep -v "^total"
du -sh $R; ls -la /root.tgz
