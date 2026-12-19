#!/bin/sh
# Build Google's BoringSSL (libcrypto.so) from AOSP source for any Haswell-or-newer x86_64 CPU, as a drop-in for the libcrypto.so
# copies in Google's image (system, vendor and the APEXes). Google's own copies are compiled for Panther Lake: SHA-NI, VAES,
# VPCLMULQDQ and GFNI code paths run unconditionally and our kernel has to emulate them (slow); the binary patches in usb/patched
# (tools/sha_redirect.py) only cover SHA-256 and only match one exact Google build. This build picks its code paths at run time
# (CPUID), so it needs no emulation and does not depend on the Google build. Idea from Project Churro (crypto/); our own script.
#
#   tools/boringssl-android/build.sh [OUT_DIR]          (default build/boringssl)
#
# Writes OUT_DIR/libcrypto.so (FIPS, hash injected: Android's boringssl_self_test64 reboots the machine unless FIPS_mode() is 1),
# OUT_DIR/crypto_test + testdata.tar (BoringSSL's own test suite and its vectors, for tools/boringssl-android/qemu_test.py) and
# OUT_DIR/build-info.txt.
# Same flags as AOSP's Android.bp (boringssl_flags + libcrypto_defaults): -fvisibility=hidden, OPENSSL_SMALL,
# BORINGSSL_ANDROID_SYSTEM, BORINGSSL_FIPS with the shared-library module (fips_shared.lds + inject_hash), -Bsymbolic,
# no C++ runtime. Only the target CPU differs: x86-64-v3 (Haswell/Excavator: AVX2, BMI2, FMA, MOVBE) + AES-NI + PCLMUL.
#
# Downloads (once, into the docker volume gbos-swsr, shared with tools/radv-android): Android NDK r30 (~739 MB, dl.google.com),
# AOSP platform/external/boringssl at $BORINGSSL_TAG (~290 MB shallow clone, android.googlesource.com), googletest v1.17.0
# (~5 MB, github.com, for crypto_test only), the Go toolchain go.mod asks for (~70 MB, go.dev) and BoringSSL's Go modules.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${1:-$HERE/../../build/boringssl}; mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd)
# What to build: the upstream boringssl.googlesource.com commit BORINGSSL_COMMIT, or with BORINGSSL_COMMIT= (empty) the AOSP tag
# BORINGSSL_TAG. The default commit is the one Google's lapis build 16833189 was made from: its exports match Google's copies
# exactly (compare_exports.py; android-17.0.0_r1 lacks 63 of them, r2 is newer: 3 missing, 49 extra). Upstream e2da59b2d,
# 2026-05-22 "Bump BORINGSSL_API_VERSION", the last commit before CBS_get_u48, which Google's copy does not have.
BORINGSSL_COMMIT=${BORINGSSL_COMMIT-e2da59b2d9e85f20a87d4b9116bc4a3de3525603}
BORINGSSL_TAG=${BORINGSSL_TAG:-android-17.0.0_r2}
# BORINGSSL_FLAVOR=httpengine builds libcrypto_httpengine.so instead: the replacement for Cronet's own BoringSSL in the tethering APEX
# (lib64/libcrypto_httpengine.so, which libhttpengine.so loads for every download over TLS). Same source and CPU target; differences:
# not FIPS (Chromium's copy is not), soname libcrypto_httpengine.so, exactly the exports in httpengine_exports.txt under the version
# INTERSECTED_SYMBOLS (libhttpengine.so's version need), and the std::__Cr names of the two std::atomic functions. No OPENSSL_SMALL
# (Chromium does not use it; it trades speed for size).
FLAVOR=${BORINGSSL_FLAVOR:-libcrypto}
case $FLAVOR in libcrypto) OUTNAME=libcrypto.so;; httpengine) OUTNAME=libcrypto_httpengine.so;; *) echo "BORINGSSL_FLAVOR: libcrypto or httpengine" >&2; exit 2;; esac
Z=; [ "$(getenforce 2>/dev/null)" = Enforcing ] && Z=:z
docker build --platform linux/amd64 -q -t gbos-sslbuild - <<'DOCKERFILE' >/dev/null
FROM --platform=linux/amd64 debian:trixie-slim
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends curl ca-certificates unzip git ninja-build cmake golang-go perl \
    python3 binutils file >/dev/null && rm -rf /var/lib/apt/lists/*
WORKDIR /w
DOCKERFILE
docker volume create gbos-swsr >/dev/null
docker run --rm --platform linux/amd64 -e TAG="$BORINGSSL_TAG" -e COMMIT="$BORINGSSL_COMMIT" -e FLAVOR="$FLAVOR" -e OUTNAME="$OUTNAME" -v gbos-swsr:/w -v "$OUT":/out$Z -v "$HERE":/h:ro gbos-sslbuild sh -ec '
  cd /w
  NDK=/w/android-ndk-r30
  if [ ! -d $NDK ]; then
    curl -fL --retry 5 -o ndk.zip https://dl.google.com/android/repository/android-ndk-r30-linux.zip
    echo "5107f898313790e449e87eee2183d9a20602dee9  ndk.zip" | sha1sum -c -
    unzip -q ndk.zip; rm ndk.zip
  fi
  if [ -n "$COMMIT" ]; then
    # an exact upstream commit (what Google built from), from a full clone of boringssl.googlesource.com
    S=/w/boringssl-$COMMIT
    if [ ! -d $S/src ]; then
      [ -d /w/boringssl-upstream ] || git clone -q https://boringssl.googlesource.com/boringssl /w/boringssl-upstream
      git -C /w/boringssl-upstream cat-file -e $COMMIT^{commit} 2>/dev/null || git -C /w/boringssl-upstream fetch -q origin
      mkdir -p $S; git -C /w/boringssl-upstream worktree add -q --detach $S/src $COMMIT
      git -C /w/boringssl-upstream rev-parse $COMMIT > $S/BORINGSSL_REVISION
    fi
    TAG=$COMMIT
  else
    S=/w/boringssl-$TAG
    [ -d $S ] || git clone -q --depth 1 --branch $TAG https://android.googlesource.com/platform/external/boringssl $S
  fi
  # AOSP keeps googletest in its own project (external/googletest); the BoringSSL CMake wants it in third_party (tests only)
  [ -d $S/src/third_party/googletest ] || git clone -q --depth 1 --branch v1.17.0 https://github.com/google/googletest $S/src/third_party/googletest
  B=/w/boringssl-build-$TAG-$FLAVOR; rm -rf $B; mkdir -p $B
  FLAGS="-march=x86-64-v3 -maes -mpclmul -DOPENSSL_SMALL -DBORINGSSL_ANDROID_SYSTEM"
  # The NDK libc++ puts std in the inline namespace __ndk1, the platform one in __1, so the two exported functions that take a
  # std::atomic get other mangled names; Google libssl.so imports the __1 ones. Export those names too (same code).
  ALIASES=
  for f in _ZN4bssl19CRYPTO_refcount_incEPNS:atomicIjEE _ZN4bssl33CRYPTO_refcount_dec_and_test_zeroEPNS:atomicIjEE; do
    ALIASES="$ALIASES -Wl,--defsym=${f%%:*}t3__16${f#*:}=${f%%:*}t6__ndk16${f#*:}"
  done
  FIPSOPT=-DFIPS=1; SOLD=
  if [ "$FLAVOR" = httpengine ]; then
    FLAGS="-march=x86-64-v3 -maes -mpclmul"; FIPSOPT=-DFIPS=0; ALIASES=
    for f in _ZN4bssl19CRYPTO_refcount_incEPNS:atomicIjEE _ZN4bssl33CRYPTO_refcount_dec_and_test_zeroEPNS:atomicIjEE; do
      ALIASES="$ALIASES -Wl,--defsym=${f%%:*}t4__Cr6${f#*:}=${f%%:*}t6__ndk16${f#*:}"
    done
    { echo "INTERSECTED_SYMBOLS {"; echo "  global:"; grep -v "^#" /h/httpengine_exports.txt | sed "s/\$/;/"; echo "  local: *;"; echo "};"; } > /w/httpengine.map
    SOLD="-Wl,--version-script=/w/httpengine.map"
  fi
  # inject_hash.go runs from the build directory: a Go workspace points it at the BoringSSL module (src/go.mod). go.mod asks
  # for a newer Go than Debian has; fetched with curl (the go command tries IPv6 first and fails where docker has none)
  GOV=$(sed -n "s/^go //p" $S/src/go.mod)
  case $GOV in *.*.*) ;; *) GOV=$GOV.0;; esac   # "go 1.24" in go.mod = release go1.24.0
  if [ ! -x /w/go$GOV/bin/go ]; then
    curl -fsL --retry 5 -o go.tgz https://go.dev/dl/go$GOV.linux-amd64.tar.gz
    mkdir -p /w/go$GOV && tar -xzf go.tgz -C /w/go$GOV --strip-components=1 && rm go.tgz
  fi
  printf "go %s\nuse %s/src\n" $GOV $S > /w/go.work
  export PATH=/w/go$GOV/bin:$PATH GOPATH=/w/go GOCACHE=/w/go-cache GOWORK=/w/go.work GOTOOLCHAIN=local
  cfg() { cmake -S $S/src -B $1 -G Ninja -DCMAKE_BUILD_TYPE=Release -DGO_EXECUTABLE=/w/go$GOV/bin/go \
    -DCMAKE_TOOLCHAIN_FILE=$NDK/build/cmake/android.toolchain.cmake -DANDROID_ABI=x86_64 -DANDROID_PLATFORM=android-29 \
    -DANDROID_STL=c++_static -DBUILD_SHARED_LIBS=1 $FIPSOPT \
    -DCMAKE_C_FLAGS="$FLAGS" -DCMAKE_CXX_FLAGS="$FLAGS" \
    -DCMAKE_SHARED_LINKER_FLAGS="-Wl,-Bsymbolic -Wl,--build-id=sha1 $2" >/dev/null; }
  BT=$B
  if [ "$FLAVOR" = httpengine ]; then
    # the shipped library exports only httpengine_exports.txt, which crypto_test (it uses BoringSSL internals) cannot link against:
    # the tests come from a second build with the same flags and the full export list
    cfg $B "$ALIASES $SOLD"
    # CMake adds -Wl,-soname,$SONAME after the linker flags, so a -soname of ours would lose: set its variable in the generated file
    sed -i "s/^  SONAME = libcrypto\.so\$/  SONAME = libcrypto_httpengine.so/" $B/build.ninja
    grep -q "^  SONAME = libcrypto_httpengine.so" $B/build.ninja || { echo "could not set the soname in build.ninja" >&2; exit 1; }
    ninja -C $B crypto >/dev/null
    BT=$B-test; rm -rf $BT; mkdir -p $BT; cfg $BT ""
  else
    cfg $B "$ALIASES $SOLD"
  fi
  ninja -C $BT crypto crypto_test test_support_lib >/dev/null
  # debug info only (15 MB -> ~2 MB); the FIPS hash covers the module text and rodata, which stripping does not touch
  $NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip --strip-debug -o /out/$OUTNAME $B/libcrypto.so
  # the httpengine flavor ships a library with 323 exports; crypto_test (qemu_test.py --httpengine) needs the full one of the second build
  [ "$FLAVOR" = httpengine ] && $NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip --strip-debug -o /out/libcrypto-test.so $BT/libcrypto.so
  cp $BT/crypto_test /out/crypto_test 2>/dev/null || cp $(find $BT -name crypto_test -type f | head -1) /out/crypto_test
  # crypto_test reads its known-answer vectors from the source tree (BORINGSSL_TEST_DATA_ROOT)
  (cd $S/src && find crypto pki third_party/wycheproof_testvectors -type f ! -name "*.[chS]" ! -name "*.cc" ! -name "*.go" \
    ! -name "*.inc" | tar -cf /out/testdata.tar -T -)
  { echo "source ${COMMIT:+upstream }$TAG"; echo "boringssl $(cat $S/BORINGSSL_REVISION)"; echo "ndk $(grep Pkg.Revision $NDK/source.properties)"; echo "flags $FLAGS"
    echo "flavor $FLAVOR"; echo "sha256 $(sha256sum /out/$OUTNAME | cut -d" " -f1)"; } > /out/build-info.txt
  cat /out/build-info.txt
  readelf -d /out/$OUTNAME | grep -E "NEEDED|SONAME"
'
echo "built $OUT/$OUTNAME"
