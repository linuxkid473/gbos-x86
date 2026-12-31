#!/bin/sh
# Wraps the release program in "gbOS86 Image Builder.app" under target/, signed ad hoc only (no Apple developer
# certificate): without the bundle signature a downloaded copy is reported as damaged.
set -e
cd "$(dirname "$0")"
A="target/gbOS86 Image Builder.app"
rm -rf "$A"; mkdir -p "$A/Contents/MacOS"
cp target/release/gbos86-builder "$A/Contents/MacOS/"
cat > "$A/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>gbOS86 Image Builder</string>
<key>CFBundleExecutable</key><string>gbos86-builder</string>
<key>CFBundleIdentifier</key><string>com.gbos86.builder</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$A"
echo "$A"
