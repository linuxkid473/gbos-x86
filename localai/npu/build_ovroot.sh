#!/bin/sh
# Builds the Ubuntu 24.04 OpenVINO GenAI 2026.5.1 + Level Zero v1.37.0 + Intel NPU Driver v1.39.1
# chroot tarball (build/ovroot.tar.gz) for /data/gbos-localai/ovroot on Lunar Lake / Meteor Lake / Arrow Lake.
set -eu
cd "$(dirname "$0")"
ROOT=$(cd ../.. && pwd)
mkdir -p "$ROOT/build"
docker build --platform linux/amd64 -f Dockerfile.ovroot -t gbos-ovroot:2026.5.1 .
CID=$(docker create gbos-ovroot:2026.5.1)
trap 'docker rm -f "$CID" >/dev/null 2>&1 || true' EXIT
docker export "$CID" | gzip -1 > "$ROOT/build/ovroot.tar.gz"
ls -lh "$ROOT/build/ovroot.tar.gz"
