#!/bin/sh
# Ignore the Colorspace property on SDR eDP panels (and all i915 laptops). Google's drm_hwcomposer
# requests BT2020_RGB on the built-in panel; sRGB eDP panels that honour VSC SDP BT.2020 look pale.
# On xe (#ifndef I915, DISPLAY_VER >= 13) when the panel's EDID advertises HDR (ST.2084 / HLG),
# honour conn_state->colorspace so HDR10 BT.2020 output works. External DP/HDMI are unchanged. Idempotent.
set -e
cd /build/src/drivers/gpu/drm/i915/display
grep -q gbos_dp_colorspace intel_dp.c && { grep -c gbos_dp_colorspace intel_dp.c; exit 0; }
[ "$(grep -c '^	switch (conn_state->colorspace) {$' intel_dp.c)" = 2 ] || { echo "anchor mismatch"; exit 1; }
python3 - intel_dp.c <<'PYEOF'
import sys
p = sys.argv[1]; s = open(p).read()
anchor = "static void intel_dp_compute_vsc_colorimetry(const struct intel_crtc_state *crtc_state,\n"
helper = """/* gbos: eDP gets default colorimetry except on xe HDR (ST.2084/HLG) panels. */
static bool gbos_edp_has_hdr(const struct drm_connector *connector)
{
#ifndef I915
\tstruct intel_display *display = to_intel_display(connector->dev);
\tu8 eotf = connector->display_info.hdr_sink_metadata.hdmi_type1.eotf;

\treturn DISPLAY_VER(display) >= 13 &&
\t       (eotf & (BIT(HDMI_EOTF_SMPTE_ST2084) | BIT(HDMI_EOTF_BT_2100_HLG)));
#else
\t(void)connector;
\treturn false;
#endif
}

static enum drm_colorspace gbos_dp_colorspace(const struct drm_connector_state *conn_state)
{
\tif (conn_state->connector->connector_type == DRM_MODE_CONNECTOR_eDP &&
\t    !gbos_edp_has_hdr(conn_state->connector))
\t\treturn DRM_MODE_COLORIMETRY_DEFAULT;
\treturn conn_state->colorspace;
}

"""
assert s.count(anchor) == 1, "vsc_colorimetry anchor mismatch"
s = s.replace(anchor, helper + anchor, 1)
assert s.count("\tswitch (conn_state->colorspace) {\n") == 2, "switch anchor mismatch"
s = s.replace("\tswitch (conn_state->colorspace) {\n", "\tswitch (gbos_dp_colorspace(conn_state)) {\n")
open(p, 'w').write(s)
PYEOF
grep -c gbos_dp_colorspace intel_dp.c
