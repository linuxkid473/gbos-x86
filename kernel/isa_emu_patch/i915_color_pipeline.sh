#!/bin/sh
# Give every i915 plane a Bypass-only COLOR_PIPELINE property: Google's drm_hwcomposer rejects
# planes without it. On xe (#ifndef I915, DISPLAY_VER >= 13), expose the hardware plane color
# pipeline (intel_color_pipeline_plane_init falls back to Bypass-only on non-HDR planes). Idempotent.
set -e
cd /build/src/drivers/gpu/drm/i915/display
grep -q drm_plane_create_color_pipeline_property skl_universal_plane.c || \
python3 - skl_universal_plane.c <<'PYEOF'
import sys
p = sys.argv[1]; s = open(p).read()
old = "\tdrm_plane_create_zpos_immutable_property(&plane->base, plane_id);\n"
new = old + """#ifndef I915
\tif (DISPLAY_VER(display) >= 13)
\t\tintel_color_pipeline_plane_init(&plane->base, pipe);
\telse
#endif
\t\tdrm_plane_create_color_pipeline_property(&plane->base, NULL, 0);
"""
assert s.count(old) == 1, "anchor mismatch in skl_universal_plane.c"
open(p, 'w').write(s.replace(old, new, 1))
PYEOF
grep -q drm_plane_create_color_pipeline_property intel_cursor.c || \
  sed -i 's/^\tdrm_plane_create_zpos_immutable_property(&cursor->base, zpos);$/&\n\tdrm_plane_create_color_pipeline_property(\&cursor->base, NULL, 0);/' intel_cursor.c
grep -n -B1 drm_plane_create_color_pipeline_property skl_universal_plane.c intel_cursor.c
