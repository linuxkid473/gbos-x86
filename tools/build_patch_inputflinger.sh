#!/bin/sh
# Build musl-static x86_64 patch_inputflinger_scroll into usb/installer/bin/patch_inputflinger_scroll.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/usb/installer/bin/patch_inputflinger_scroll"
mkdir -p "$(dirname "$OUT")"

docker run --rm \
  -e HOST_UID="$(id -u)" \
  -e HOST_GID="$(id -g)" \
  -v "$ROOT/tools:/src:ro" \
  -v "$(dirname "$OUT"):/out" \
  alpine:latest sh -ec '
    apk add --no-cache gcc musl-dev >/dev/null
    gcc -O2 -static -s -Wall -Wextra /src/patch_inputflinger_scroll.c -o /out/patch_inputflinger_scroll
    chmod 0755 /out/patch_inputflinger_scroll
    chown "$HOST_UID:$HOST_GID" /out/patch_inputflinger_scroll
  '
ls -lh "$OUT"
