#!/bin/sh
# build.sh [OUT.ko]: build the test helper t2_s3_mod.ko against the kernel tree in the docker volume (the kernel under test must come from it).
set -e
D=$(cd "$(dirname "$0")" && pwd); OUT=${1:-$D/t2_s3_mod.ko}
tar -C "$D" -cf - Makefile t2_s3_mod.c | docker run --rm -i --platform linux/amd64 -v "${GBOS_KERNEL_VOLUME:-gbos-ksrc}":/build:ro gbos-kbuild sh -c '
  mkdir /m; tar -C /m -xf - 2>/dev/null
  C=/build/inputs/clang-r584948c; [ -x $C/bin/clang-22 ] || C=/build/inputs/clang-r584948b
  export PATH=$C/bin:$PATH LD_LIBRARY_PATH=$C/lib
  make -C /build/src O=/build/out ARCH=x86_64 LLVM=$C/bin/ CC=$C/bin/clang-22 M=/m modules >&2 && cat /m/t2_s3_mod.ko' > "$OUT.part"
mv "$OUT.part" "$OUT"; echo "$OUT"
