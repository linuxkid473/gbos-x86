#!/bin/sh
# Don't create the Colorspace property on SDR eDP panels (or any i915 eDP panel), so drm_hwcomposer
# cannot request BT2020_RGB on sRGB panels. On xe (#ifndef I915) HDR eDP panels (gbos_edp_has_hdr),
# attach Colorspace so SurfaceFlinger/drm_hwcomposer can drive HDR10 BT.2020. External DP/HDMI keep it. Idempotent.
set -e
cd /build/src/drivers/gpu/drm/i915/display
grep -q 'gbos: no Colorspace property on eDP' intel_dp.c && { echo already; exit 0; }
[ "$(grep -c '^		intel_attach_dp_colorspace_property(&connector->base);$' intel_dp.c)" = 1 ] || { echo "anchor mismatch"; exit 1; }
sed -i 's/^		intel_attach_dp_colorspace_property(&connector->base);$/		if (!intel_dp_is_edp(intel_dp) || gbos_edp_has_hdr(\&connector->base))	\/* gbos: no Colorspace property on eDP unless xe HDR *\/\n\t\t\tintel_attach_dp_colorspace_property(\&connector->base);/' intel_dp.c
grep -n -B3 -A2 'gbos: no Colorspace property on eDP' intel_dp.c
