#!/bin/sh
# On i915 (which lacks LOG_GAMMA_LUT), Google's drm_hwcomposer falls back to GAMMA_LUT and loads
# its log curve into the linear LUT, lifting shadows ("white veil"). Ignore userspace gamma/degamma
# LUTs on i915 while keeping hardware pipe CTM (crtc_state->uapi.ctm) so Extra Dim and Night Light
# work in hardware without disabling HW overlays. On xe (#ifndef I915, DISPLAY_VER >= 13), CRTC
# LOG_GAMMA_LUT is present so copy all CRTC color blobs normally. Idempotent.
set -e
cd /build/src/drivers/gpu/drm/i915/display
grep -q 'gbos: ignore userspace gamma' intel_display.c && { echo already; exit 0; }
python3 - intel_display.c <<'EOF_PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """\tdrm_property_replace_blob(&crtc_state->hw.degamma_lut,
\t\t\t\t  crtc_state->uapi.degamma_lut);
\tdrm_property_replace_blob(&crtc_state->hw.gamma_lut,
\t\t\t\t  crtc_state->uapi.gamma_lut);
\tdrm_property_replace_blob(&crtc_state->hw.ctm,
\t\t\t\t  crtc_state->uapi.ctm);
}"""
new = """#ifndef I915
\tif (DISPLAY_VER(to_intel_display(crtc)) >= 13) {
\t\tdrm_property_replace_blob(&crtc_state->hw.degamma_lut, crtc_state->uapi.degamma_lut);
\t\tdrm_property_replace_blob(&crtc_state->hw.gamma_lut, crtc_state->uapi.gamma_lut);
\t\tdrm_property_replace_blob(&crtc_state->hw.log_gamma_lut, crtc_state->uapi_log_gamma_lut);
\t\tdrm_property_replace_blob(&crtc_state->hw.ctm, crtc_state->uapi.ctm);
\t\tdrm_property_replace_blob(&crtc_state->hw.ctm_offset, crtc_state->uapi_ctm_offset);
\t\treturn;
\t}
#endif
\t/* gbos: ignore userspace gamma/degamma LUTs on i915, keep hardware CTM for Extra Dim / Night Light. */
\tdrm_property_replace_blob(&crtc_state->hw.degamma_lut, NULL);
\tdrm_property_replace_blob(&crtc_state->hw.gamma_lut, NULL);
\tdrm_property_replace_blob(&crtc_state->hw.ctm, crtc_state->uapi.ctm);
}"""
assert s.count(old) == 1, "anchor mismatch"
open(p, 'w').write(s.replace(old, new, 1))
EOF_PY
grep -n -B2 -A4 'gbos: ignore userspace gamma' intel_display.c
