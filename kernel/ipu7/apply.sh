#!/bin/sh
# Intel IPU7 / Lattice USBIO + OV02C10 sensor stability fixes:
#   0001  media: ov02c10 I2C post-power-on settle delay and usbio bulk transfer / autosuspend wake recovery
#         for Intel Core Ultra laptops routing camera GPIO/I2C through the Lattice USBIO bridge (2ac1:20c9 / 2ac1:20ca).
#
# Applied to /build/src inside gbos-kbuild. Idempotent via .gbos-ipu7/.
set -e
P=${P:-/host/kernel/ipu7}
SRC=${SRC:-/build/src}
cd "$SRC"

STAMP=.gbos-ipu7
mkdir -p "$STAMP"
apply_once() {
  n=$(basename "$1")
  if [ -f "$STAMP/$n" ]; then
    echo "ipu7: already applied $n"
  else
    git apply -p1 "$1"
    : > "$STAMP/$n"
    echo "ipu7: applied $n"
  fi
}
apply_once "$P/0001-media-ov02c10-usbio-stability.patch"
