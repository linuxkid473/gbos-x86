#!/bin/sh
# Build the auth-bound key test app (tests/keytest-app) into build/keytest/gbos86-keytest.apk.
# Same toolchain as updater-app/build.sh (JDK 17+, Android SDK platform 35 + build-tools), signed with a throwaway test key.
# To run it on the laptop: copy the APK to the stick's gbos/apps/ (installed at the next boot by apps_install.sh),
# open "gbOS86 Key test", tap Run, enter the PIN/password when asked. Results: screen + logcat tag gbos-keytest.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
API=${API:-35}
SDK=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}}
JAR=$SDK/platforms/android-$API/android.jar
BT=$(ls -d "$SDK"/build-tools/* 2>/dev/null | sort -V | tail -n 1)
OUT=$ROOT/build/keytest
[ -f "$JAR" ] && [ -n "$BT" ] || { echo "need the Android SDK (platform android-$API, build-tools)" >&2; exit 1; }
rm -rf "$OUT/classes" "$OUT/dex"; mkdir -p "$OUT/classes" "$OUT/dex"
"$BT/aapt2" link -o "$OUT/base.apk" -I "$JAR" --manifest "$HERE/AndroidManifest.xml" \
  --min-sdk-version 30 --target-sdk-version "$API" --version-code 1 --version-name 1
javac -encoding UTF-8 -source 1.8 -target 1.8 -Xlint:-options -bootclasspath "$JAR" -classpath "$BT/core-lambda-stubs.jar" -d "$OUT/classes" $(find "$HERE/src" -name '*.java')
"$BT/d8" --release --min-api 30 --lib "$JAR" --output "$OUT/dex" $(find "$OUT/classes" -name '*.class')
python3 -I - "$OUT/base.apk" "$OUT/dex/classes.dex" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], 'a', zipfile.ZIP_DEFLATED) as z:
    z.write(sys.argv[2], 'classes.dex')
PY
"$BT/zipalign" -p -f 4 "$OUT/base.apk" "$OUT/aligned.apk"
KS=$OUT/testkey.p12
[ -f "$KS" ] || keytool -genkeypair -keystore "$KS" -storetype PKCS12 -storepass gbos86-test -alias test -keyalg RSA \
  -keysize 3072 -validity 10000 -dname "CN=gbOS86 key test" >/dev/null
"$BT/apksigner" sign --ks "$KS" --ks-pass pass:gbos86-test --ks-key-alias test --out "$OUT/gbos86-keytest.apk" "$OUT/aligned.apk"
echo "built $OUT/gbos86-keytest.apk ($(stat -c %s "$OUT/gbos86-keytest.apk") bytes)"
