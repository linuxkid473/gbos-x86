#!/bin/sh
# secureboot_sign.sh: make the gbOS86 Secure Boot key (once) and sign usb/out/BOOTX64.EFI with it. Run it yourself in a
# terminal: it asks for the key's passphrase. Needs docker. Run it again after every new kernel.
#   sh tools/secureboot_sign.sh [KEY_DIR]        KEY_DIR: default ~/.gbos86-signing/secureboot, never in the repo
# Commit the two results: usb/out/BOOTX64.EFI (now signed) and usb/secureboot/gbos86.cer. From then on images are built
# with the Secure Boot chain. Losing the key or its passphrase means every user has to enrol a new one.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
KEY=${1:-$HOME/.gbos86-signing/secureboot}
case "$KEY/" in "$ROOT"/*) echo "keep the key outside the repo"; exit 1 ;; esac
mkdir -p "$KEY" && chmod 700 "$KEY"
docker run --rm -it --platform linux/amd64 -v "$KEY":/key -v "$ROOT":/repo debian:trixie-slim sh -c '
  set -e
  apt-get update -qq >/dev/null && apt-get install -y -qq sbsigntool openssl >/dev/null 2>&1
  if [ ! -f /key/gbos86.key ]; then
    echo "New key. Choose a passphrase."
    openssl req -new -x509 -newkey rsa:2048 -sha256 -days 3650 -subj "/CN=gbOS86 Secure Boot/" -keyout /key/gbos86.key -out /key/gbos86.crt
  fi
  cp /repo/usb/out/BOOTX64.EFI /tmp/k
  while sbattach --remove /tmp/k >/dev/null 2>&1; do :; done   # an earlier signature
  sbsign --key /key/gbos86.key --cert /key/gbos86.crt --output /tmp/signed /tmp/k
  sbverify --cert /key/gbos86.crt /tmp/signed
  cp /tmp/signed /repo/usb/out/BOOTX64.EFI
  openssl x509 -in /key/gbos86.crt -outform der -out /repo/usb/secureboot/gbos86.cer'
echo "Signed. Now commit usb/out/BOOTX64.EFI and usb/secureboot/gbos86.cer."
