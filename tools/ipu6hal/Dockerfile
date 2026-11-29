# Build environment for Intel's IPU6 camera HAL (intel/ipu6-camera-hal) and the gbOS86 test tools
# that run on the laptop in a glibc runtime. Debian trixie: glibc 2.41 (the closed -ipu6 libraries
# need >= 2.38).
FROM debian:trixie
RUN apt-get update && apt-get install -y --no-install-recommends \
	build-essential cmake pkg-config libexpat1-dev libdrm-dev zlib1g-dev ca-certificates file patchelf \
	&& rm -rf /var/lib/apt/lists/*
