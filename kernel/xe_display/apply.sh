#!/bin/sh
# Intel xe / Xe2+ display HDR10 COLOR_PIPELINE, CRTC LOG_GAMMA_LUT, PSR2 selective-fetch LNL_SFF/CFF fix,
# and xe s2idle dark-wake GGTT BO restore race fix.
#
#   0001  DRM Plane Color Pipeline (3x4 CTM + 1D LUTs) and CRTC LOG_GAMMA_LUT / CTM_OFFSET for xe (#ifndef I915,
#         leaving i915.ko untouched; SDR planes receive Bypass-only COLOR_PIPELINE), plus Xe2 (DISPLAY_VER >= 20)
#         PSR2_MAN_TRK_CTL_LNL_SFF/CFF selective-fetch bits.
#   0002  xe_pm_suspend / xe_bo_restore_and_map_ggtt: flush xe->destroy_wq before suspend, lock BO and validate
#         pinned + XE_PL_TT SG state on resume, and guard xe_res_first_sg against NULL SG to prevent NULL deref
#         during repeated s2idle dark-wakes on integrated xe GPUs.
#   0003  xe eDP HDR linear-light pipe CSC gamut compensation parameter (edp_hdr_ctm, composed with Night Light /
#         Extra Dim CTM when LOG_GAMMA_LUT is active on eDP) and Intel AUX HDR TCON BT.2020 capability indicator
#         (edp_tcon_bt2020), plus clearing TCON 2084/2020 DPCD bits when leaving HDR dynamically.
#
# Applied to untouched /build/src before kernel/isa_emu_patch/i915_*.sh. Idempotent via .gbos-xe_display/.
set -e
P=${P:-/host/kernel/xe_display}
SRC=${SRC:-/build/src}
cd "$SRC"

STAMP=.gbos-xe_display
mkdir -p "$STAMP"
apply_once() {
  n=$(basename "$1")
  if [ -f "$STAMP/$n" ]; then
    echo "xe_display: already applied $n"
  else
    git apply -p1 "$1"
    : > "$STAMP/$n"
    echo "xe_display: applied $n"
  fi
}
apply_once "$P/0001-drm-i915-xe-plane-color-pipeline-and-xe2-psr2.patch"
apply_once "$P/0002-drm-xe-fix-s2idle-resume-ggtt-race.patch"
apply_once "$P/0003-drm-xe-edp-hdr-gamut-ctm-and-tcon-state.patch"
