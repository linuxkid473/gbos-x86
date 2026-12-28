#!/bin/sh
set -eu
C=${CLANG_DIR:-/build/inputs/clang-r584948b}
CC=${CC:-$C/bin/clang-22}
LD=${LD:-$C/bin/ld.lld}
READELF=${READELF:-$C/bin/llvm-readelf}
HOSTCC=${HOSTCC:-cc}
LIB_DIR=${LIB_DIR:-libs}
OUTPUT=${OUTPUT:-gbos_face}

cd "$(dirname "$0")"
for lib in libc.so libm.so libdl.so libbinder_ndk.so liblog.so libcrypto.so; do
  [ -s "$LIB_DIR/$lib" ] || { echo "missing image-matched library: $LIB_DIR/$lib" >&2; exit 1; }
done
TMP=$(mktemp -d "${TMPDIR:-/tmp}/gbos-face-build.XXXXXX")
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

mkdir -p "$TMP/uapi/sys"
ln -s /usr/include/linux "$TMP/uapi/linux"
ln -s /usr/include/x86_64-linux-gnu/asm "$TMP/uapi/asm"
ln -s /usr/include/asm-generic "$TMP/uapi/asm-generic"
printf 'struct timeval { long tv_sec; long tv_usec; };\n' > "$TMP/uapi/sys/time.h"
printf '#include <stddef.h>\n' > "$TMP/uapi/stdlib.h"
printf '#include <stddef.h>\n' > "$TMP/uapi/string.h"

$CC --target=x86_64-linux-android36 -O2 -fPIE -fstack-protector-strong -ffreestanding \
  -isystem "$TMP/uapi" -I../build/face_models -fvisibility=hidden -Wall -Wextra -Werror -c gbos_face.c -o "$TMP/gbos_face.o"
$LD -pie --dynamic-linker=/system/bin/linker64 -z noexecstack -z now -z relro --hash-style=gnu \
  --no-undefined -e _start -o "$OUTPUT" "$TMP/gbos_face.o" -L"$LIB_DIR" \
  -lc -lm -lbinder_ndk -llog -lcrypto -ldl
$READELF -h "$OUTPUT" | grep -q 'Type:.*DYN' || { echo "HAL is not a PIE executable" >&2; exit 1; }
$READELF -d "$OUTPUT" | grep -E 'NEEDED|FLAGS'

$HOSTCC -std=c11 -O2 -Wall -Wextra -Werror -o "$TMP/face_policy_test" face_policy_test.c -lm
"$TMP/face_policy_test"
