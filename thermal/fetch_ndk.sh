#!/bin/sh
# Download the Android NDK r27d (the current LTS, Linux x86_64, ~660 MB) from dl.google.com, check its
# published SHA-1 and unpack it into ~/Android/ndk/. build.sh needs it; run this once.
# The size and checksum below are the ones in https://dl.google.com/android/repository/repository2-3.xml.
set -eu
NDK_ZIP=android-ndk-r27d-linux.zip
NDK_SHA1=22105e410cf29afcf163760cc95522b9fb981121
NDK_SIZE=663956036
DEST=${GBOS_NDK_DIR:-$HOME/Android/ndk}
[ -x "$DEST/android-ndk-r27d/toolchains/llvm/prebuilt/linux-x86_64/bin/clang" ] && { echo "NDK r27d already in $DEST"; exit 0; }
mkdir -p "$DEST/dl"
zip=$DEST/dl/$NDK_ZIP
curl -fL --progress-bar -C - -o "$zip" "https://dl.google.com/android/repository/$NDK_ZIP"
[ "$(wc -c < "$zip" | tr -d ' ')" = "$NDK_SIZE" ] || { echo "wrong size for $zip" >&2; exit 1; }
got=$(shasum -a 1 "$zip" | cut -d' ' -f1)
[ "$got" = "$NDK_SHA1" ] || { echo "SHA-1 mismatch for $zip: $got" >&2; exit 1; }
unzip -q "$zip" -d "$DEST"
echo "NDK r27d unpacked in $DEST/android-ndk-r27d"
