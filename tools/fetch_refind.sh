#!/bin/sh
# Fetches rEFInd (GPLv3, Roderick W. Smith) into usb/refind/: refind_x64.efi, icons/, licenses. refind.conf there is ours.
# Pinned: refind-bin-0.14.2.zip, 4510998 bytes, from SourceForge's download host (the /files/.../download page answers 403 to curl).
set -eu
VER=0.14.2
SHA=410c7828c4fec2f2179bd956073522415831d27c00416381b8f71153c190a311
D=$(cd "$(dirname "$0")/.." && pwd)/usb/refind; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
curl -fsSL -A "Wget/1.21" -o "$T/r.zip" "https://downloads.sourceforge.net/project/refind/$VER/refind-bin-$VER.zip"
echo "$SHA  $T/r.zip" | sha256sum -c -
python3 -I -c "import zipfile,sys; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])" "$T/r.zip" "$T/x"
S="$T/x/refind-bin-$VER"
mkdir -p "$D"; rm -rf "$D/icons"
cp "$S/refind/refind_x64.efi" "$D/"; cp -r "$S/refind/icons" "$D/"; cp "$S/LICENSE.txt" "$S/COPYING.txt" "$D/"
echo "rEFInd $VER in $D"
