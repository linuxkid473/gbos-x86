#!/bin/sh
# Unit tests for gbOS86 3-tier HDR10 display detection, EDID/ICC gamut CTM, and displayconfig luminance cascade.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/gbos-hdr-test.XXXXXX")
trap 'rm -rf "$T"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
pass_cnt=0
check() {
  if "$@"; then
    pass_cnt=$((pass_cnt + 1))
  else
    fail "assertion failed: $*"
  fi
}

# Extract HDR functions from usb/hook.sh into an isolated sourced helper
sed -n '/^gbos_edid_has_hdr()/,/^# --- end software rendering ---/p' "$ROOT/usb/hook.sh" > "$T/hdr_funcs.sh"

# Generate synthetic binary test fixtures (EDIDs + ICC/MHC2 profile)
python3 - "$T" <<'EOF_PY'
import pathlib, struct, sys

t = pathlib.Path(sys.argv[1])

def make_edid(rx, ry, gx, gy, bx, by, wx, wy, hdr_mode="cta", max_cv=109, fall_cv=96):
    b = bytearray(256)
    b[0:8] = b"\x00\xff\xff\xff\xff\xff\xff\x00"
    def q10(v):
        return max(0, min(1023, int(round(v * 1024.0))))
    Rx, Ry, Gx, Gy = q10(rx), q10(ry), q10(gx), q10(gy)
    Bx, By, Wx, Wy = q10(bx), q10(by), q10(wx), q10(wy)
    b[25] = ((Rx & 3) << 6) | ((Ry & 3) << 4) | ((Gx & 3) << 2) | (Gy & 3)
    b[26] = ((Bx & 3) << 6) | ((By & 3) << 4) | ((Wx & 3) << 2) | (Wy & 3)
    b[27], b[28], b[29], b[30] = Rx >> 2, Ry >> 2, Gx >> 2, Gy >> 2
    b[31], b[32], b[33], b[34] = Bx >> 2, By >> 2, Wx >> 2, Wy >> 2
    b[126] = 1
    b[127] = (-sum(b[0:127])) & 0xFF

    if hdr_mode == "cta":
        # CTA-861 extension block 0x02 with Extended Tag 0x06 (ST.2084 = bit 2 -> eotf=0x04)
        b[128] = 0x02
        b[129] = 0x03
        cta = bytes([ (7 << 5) | 5, 0x06, 0x04, 0x00, max_cv, fall_cv ])
        b[130] = 4 + len(cta)
        b[132:132+len(cta)] = cta
    elif hdr_mode == "displayid":
        # DisplayID 0x70 -> CTA data block 0x81 (OLED eDP layout)
        b[128] = 0x70
        b[129] = 0x12
        cta = bytes([ (7 << 5) | 5, 0x06, 0x04, 0x00, max_cv, fall_cv ])
        did_blk = bytes([ 0x81, 0x00, len(cta) ]) + cta
        b[130] = len(did_blk)
        b[133:133+len(did_blk)] = did_blk
    elif hdr_mode == "sdr":
        b[128] = 0x02
        b[129] = 0x03
        b[130] = 4
    b[255] = (-sum(b[128:255])) & 0xFF
    return bytes(b)

# 1. Display-P3 OLED EDID (DisplayID 0x70 -> CTA 0x81, 530.095 / 400.000 nits: CV 109 / 96)
(t / "edid_p3_oled.bin").write_bytes(
    make_edid(0.680, 0.320, 0.265, 0.690, 0.150, 0.060, 0.3127, 0.3290, "displayid", 109, 96)
)
# 2. sRGB HDR EDID (CTA-861, no optional luminance bytes -> length 3)
b_srgb = bytearray(make_edid(0.640, 0.330, 0.300, 0.600, 0.150, 0.060, 0.3127, 0.3290, "cta", 0, 0))
b_srgb[132:138] = bytes([ (7 << 5) | 3, 0x06, 0x04, 0x00, 0x00, 0x00 ])
b_srgb[130] = 8
(t / "edid_srgb_hdr.bin").write_bytes(bytes(b_srgb))
# 3. Pure SDR EDID
(t / "edid_sdr.bin").write_bytes(
    make_edid(0.640, 0.330, 0.300, 0.600, 0.150, 0.060, 0.3127, 0.3290, "sdr")
)

# 4. Synthetic Windows Advanced Color (MHC2 + ICC v4 Display-P3 D50-adapted) .icm profile
def s15f16(v):
    return struct.pack(">i", int(round(v * 65536.0)))

def xyz_tag(x, y, z):
    return b"XYZ \x00\x00\x00\x00" + s15f16(x) + s15f16(y) + s15f16(z)

# D50-adapted Display-P3 PCS XYZ columns (standard ICC Display P3 values)
r_tag = xyz_tag(0.515121, 0.241196, -0.001053)
g_tag = xyz_tag(0.291977, 0.692245,  0.041885)
b_tag = xyz_tag(0.157104, 0.066574,  0.784073)
lumi_tag = xyz_tag(0.0, 400.0, 0.0)
mhc2_tag = b"MHC2\x00\x00\x00\x00" + struct.pack(">I", 2) + s15f16(0.0005) + s15f16(605.5)

tags = [("rXYZ", r_tag), ("gXYZ", g_tag), ("bXYZ", b_tag), ("lumi", lumi_tag), ("MHC2", mhc2_tag)]
hdr = bytearray(128)
hdr[36:40] = b"acsp"
hdr[12:16] = b"mntr"
hdr[16:20] = b"RGB "
hdr[20:24] = b"XYZ "
tbl = bytearray(struct.pack(">I", len(tags)))
offset = 132 + 12 * len(tags)
payload = bytearray()
for sig, data in tags:
    pad = (4 - (len(data) % 4)) % 4
    tbl += sig.encode("ascii") + struct.pack(">II", offset, len(data))
    payload += data + (b"\x00" * pad)
    offset += len(data) + pad
total = 128 + len(tbl) + len(payload)
hdr[0:4] = struct.pack(">I", total)
(t / "lenovo_oled.icm").write_bytes(bytes(hdr + tbl + payload))
EOF_PY

LOG_FILE="$T/hook.log"
log() { echo "$*" >> "$LOG_FILE"; }
GPU_DRIVER="xe"
gbos_gpu_cards() { echo "card0 $GPU_DRIVER"; }

. "$T/hdr_funcs.sh"

# --- Test 1: EDID HDR detection & luminance extraction ---
check gbos_edid_has_hdr "$T/edid_p3_oled.bin"
check gbos_edid_has_hdr "$T/edid_srgb_hdr.bin"
if gbos_edid_has_hdr "$T/edid_sdr.bin"; then fail "SDR EDID falsely detected as HDR"; fi

nits_p3=$(gbos_edid_hdr_nits "$T/edid_p3_oled.bin")
[ "$nits_p3" = "530.095 400.000" ] || fail "unexpected DisplayID HDR nits: $nits_p3"
pass_cnt=$((pass_cnt + 1))

nits_def=$(gbos_edid_hdr_nits "$T/edid_srgb_hdr.bin")
[ "$nits_def" = "530.095 400.000" ] || fail "unexpected fallback HDR nits: $nits_def"
pass_cnt=$((pass_cnt + 1))

# --- Test 2: EDID Block 0 BT.2020 -> Panel Primaries math & white-point preservation ---
ctm_p3=$(gbos_edid_bt2020_ctm "$T/edid_p3_oled.bin")
ctm_srgb=$(gbos_edid_bt2020_ctm "$T/edid_srgb_hdr.bin")

python3 - "$ctm_p3" "$ctm_srgb" <<'EOF_VERIFY'
import sys

def parse(s):
    vals = [int(x) for x in s.split(",")]
    assert len(vals) == 9, vals
    # Every row must sum to exact 1000000 (D65 neutral white preserved without tint/clipping)
    for r in range(3):
        assert sum(vals[r*3:(r+1)*3]) == 1000000, f"row {r} sum != 1000000: {vals}"
    return [v / 1e6 for v in vals]

p3 = parse(sys.argv[1])
# Textbook BT.2020 -> Display-P3 linear matrix:
ref_p3 = [1.343578, -0.282180, -0.061399, -0.065297, 1.075788, -0.010490, 0.002822, -0.019598, 1.016777]
for got, exp in zip(p3, ref_p3):
    assert abs(got - exp) < 0.004, f"P3 CTM mismatch: got {p3}, expected {ref_p3}"

srgb = parse(sys.argv[2])
# HWC PLANE_CSC applies sRGB -> BT.2020; multiplying by our BT.2020 -> sRGB pipe CTM must yield Identity,
# and multiplying by our BT.2020 -> Display-P3 pipe CTM must yield textbook sRGB -> Display-P3!
srgb_to_bt2020 = [
    0.627404, 0.329283, 0.043313,
    0.069097, 0.919540, 0.011362,
    0.016391, 0.088013, 0.895595,
]
srgb_to_p3 = [
    0.822462, 0.177538, 0.000000,
    0.033194, 0.966806, 0.000000,
    0.017083, 0.072397, 0.910520,
]
for r in range(3):
    for c in range(3):
        prod = sum(srgb[r*3+k] * srgb_to_bt2020[k*3+c] for k in range(3))
        target = 1.0 if r == c else 0.0
        assert abs(prod - target) < 0.005, f"(M_pipe * M_plane)[{r},{c}] = {prod} != {target}"
        prod_p3 = sum(p3[r*3+k] * srgb_to_bt2020[k*3+c] for k in range(3))
        assert abs(prod_p3 - srgb_to_p3[r*3+c]) < 0.005, f"sRGB->P3[{r},{c}] = {prod_p3} != {srgb_to_p3[r*3+c]}"
EOF_VERIFY
pass_cnt=$((pass_cnt + 2))

# --- Test 3: Binary ICC / Windows MHC2 .icm parser ---
icc_parsed=$(gbos_icc_parse "$T/lenovo_oled.icm")
icc_mx=$(printf '%s\n' "$icc_parsed" | sed -n 's/^MAX_NITS=//p')
icc_fa=$(printf '%s\n' "$icc_parsed" | sed -n 's/^SDR_NITS=//p')
icc_ctm=$(printf '%s\n' "$icc_parsed" | sed -n 's/^CTM=//p')
[ "$icc_mx" = "605.500" ] || fail "ICC MHC2 peak nits mismatch: $icc_mx"
[ "$icc_fa" = "400.000" ] || fail "ICC lumi SDR nits mismatch: $icc_fa"
python3 - "$icc_ctm" <<'EOF_ICC'
import sys
vals = [int(x) for x in sys.argv[1].split(",")]
assert len(vals) == 9
for r in range(3):
    assert sum(vals[r*3:(r+1)*3]) == 1000000
assert abs(vals[0]/1e6 - 1.3436) < 0.003, vals
EOF_ICC
pass_cnt=$((pass_cnt + 3))

# --- Test 4: Mock sysfs 3-tier cascade (Auto TCON vs Auto EDID vs ICC vs Manual gbos.cfg) ---
SYSFS="$T/sys"
GBOS_HDR_ICC_DIR="$T/gbos"
XE_EDP_HDR_CTM_PATH="$SYSFS/module/xe/parameters/edp_hdr_ctm"
XE_EDP_TCON_BT2020_PATH="$SYSFS/module/xe/parameters/edp_tcon_bt2020"
mkdir -p "$SYSFS/class/drm/card0-eDP-1" "$SYSFS/module/xe/parameters" "$GBOS_HDR_ICC_DIR"
cp "$T/edid_p3_oled.bin" "$SYSFS/class/drm/card0-eDP-1/edid"
echo connected > "$SYSFS/class/drm/card0-eDP-1/status"
: > "$XE_EDP_HDR_CTM_PATH"

# 4a. Tier 1a: Hardware BT.2020 TCON active (edp_tcon_bt2020=1, e.g. Dell XPS 13 9350 Tandem OLED) -> Identity
echo 1 > "$XE_EDP_TCON_BT2020_PATH"
gbos_hdr_apply_gamut
[ "$(cat "$XE_EDP_HDR_CTM_PATH")" = "1000000,0,0,0,1000000,0,0,0,1000000" ] || fail "TCON=1 did not keep identity"
pass_cnt=$((pass_cnt + 1))

# 4b. Tier 1b: Native-gamut eDP panel (edp_tcon_bt2020=0, e.g. eDP 1.5 Lenovo OLED) -> Auto EDID Block 0 P3 CTM
echo 0 > "$XE_EDP_TCON_BT2020_PATH"
gbos_hdr_apply_gamut
[ "$(cat "$XE_EDP_HDR_CTM_PATH")" = "$ctm_p3" ] || fail "TCON=0 did not auto-apply EDID CTM: $(cat "$XE_EDP_HDR_CTM_PATH")"
[ "$(gbos_hdr_resolve_nits)" = "530.095 400.000 edid" ] || fail "Tier 1 nits mismatch: $(gbos_hdr_resolve_nits)"
pass_cnt=$((pass_cnt + 2))

# 4c. Tier 2: Imported gbos/display.icm overrides even when edp_tcon_bt2020=1
echo 1 > "$XE_EDP_TCON_BT2020_PATH"
cp "$T/lenovo_oled.icm" "$GBOS_HDR_ICC_DIR/display.icm"
gbos_hdr_apply_gamut
[ "$(cat "$XE_EDP_HDR_CTM_PATH")" = "$icc_ctm" ] || fail "Tier 2 ICC CTM not applied"
[ "$(gbos_hdr_resolve_nits)" = "605.500 400.000 icc:display.icm" ] || fail "Tier 2 ICC nits mismatch: $(gbos_hdr_resolve_nits)"
pass_cnt=$((pass_cnt + 2))

# 4d. Tier 3: Manual gbos.cfg overrides (HDR_GAMUT=tcon, custom matrix, HDR_MAX_NITS/HDR_SDR_NITS)
HDR_GAMUT=tcon gbos_hdr_apply_gamut
[ "$(cat "$XE_EDP_HDR_CTM_PATH")" = "1000000,0,0,0,1000000,0,0,0,1000000" ] || fail "HDR_GAMUT=tcon failed"
HDR_GAMUT="1.225 -0.225 0 -0.042 1.042 0 -0.020 -0.078 1.098" gbos_hdr_apply_gamut
[ "$(cat "$XE_EDP_HDR_CTM_PATH")" = "1225000,-225000,0,-42000,1042000,0,-20000,-78000,1098000" ] || fail "custom HDR_GAMUT matrix failed: $(cat "$XE_EDP_HDR_CTM_PATH")"
[ "$(HDR_MAX_NITS=650 HDR_SDR_NITS=350 gbos_hdr_resolve_nits)" = "650 350 gbos.cfg" ] || fail "manual nits override failed"
pass_cnt=$((pass_cnt + 3))

# 4e. HDR_DISPLAY=dynamic & i915 guard
check env -u HDR_DISPLAY sh -c ". '$T/hdr_funcs.sh'; SYSFS='$SYSFS'; gbos_gpu_cards() { echo 'card0 xe'; }; HDR_DISPLAY=dynamic gbos_gpu_has_hdr_display"
GPU_DRIVER="i915"
if HDR_DISPLAY=1 gbos_gpu_has_hdr_display; then fail "HDR_DISPLAY=1 must not activate on legacy i915"; fi
if HDR_DISPLAY=dynamic gbos_gpu_has_hdr_display; then fail "HDR_DISPLAY=dynamic must not activate on legacy i915"; fi
pass_cnt=$((pass_cnt + 2))

echo "HDR_CALIBRATION_TEST_PASS ($pass_cnt checks)"
