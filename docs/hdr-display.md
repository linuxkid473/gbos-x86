# HDR10 Display Enablement & Color Calibration Guide

Reference and user guide for **HDR10 (`SMPTE ST.2084` PQ / `BT.2100 HLG`)** display support on Intel `xe`-driven laptops in `gbOS86`, including automatic EDID calibration, OEM `.icc`/`.icm` profile import, and manual `gbos.cfg` overrides for OLED and Mini-LED panels whose TCONs do not remap `BT.2020` in hardware.

---

## 1. Requirements

HDR10 output activates automatically when `HDR_DISPLAY=auto` is set in `gbos.cfg` (off by default) and all four requirements are met:

1. **GPU & Driver**: Intel integrated or discrete graphics using the **`xe`** DRM driver with display version **>= 13** (Alder Lake-P, Meteor Lake, Lunar Lake Xe2, Arrow Lake, Battlemage, and newer).
   - Legacy `i915`-driven GPUs and software-rendered setups (`GPU_SW=1`) remain in standard SDR (`sRGB`) mode.
2. **Kernel Display Pipeline (`kernel/xe_display/`)**:
   - Per-plane DRM `COLOR_PIPELINE` (`PLANE_PRE_CSC_GAMC` 1D LUT -> `PLANE_CSC` 3x4 CTM -> `PLANE_POST_CSC_GAMC` 1D LUT).
   - CRTC `LOG_GAMMA_LUT` (513-entry 12-bit multi-segmented PQ LUT), `CTM`, and `CTM_OFFSET`.
   - EDID-gated eDP `Colorspace` (`BT2020_RGB` DP VSC SDP) and `HDR_OUTPUT_METADATA`.
3. **Panel EDID HDR Capability**:
   - The active connector's `/sys/class/drm/card*-*/edid` must advertise **`SMPTE ST.2084` (PQ)** or **`BT.2100 HLG`** in its **HDR Static Metadata Data Block** (CTA-861 Extension `0x02` Extended Tag `0x06`, or DisplayID `0x70` -> CTA `0x81` block, common on laptop OLED eDP panels).
4. **Android `displayconfig` Luminance Curve**:
   - `/vendor/etc/displayconfig/display_port_0.xml` must provide a valid `screenBrightnessMap` and `highBrightnessMode` (`sdrHdrRatioMap`); `hook.sh` generates and mounts this file automatically at boot from the panel's EDID (or imported `.icm` / manual overrides).

---

## 2. How Android Desktop HDR Works (and Why Panels Differ)

Google's Android Desktop (`lapis`) compositor runs in **persistent HDR mode** by default (`vendor.hwc.drm.persistent_hdr=true` and `vendor.hwc.drm.force_color_mode=13` / `BT2100_PQ`) so opening or closing HDR video windows never causes a full-screen modeset blink. Every SDR surface is converted in hardware through:

```text
SDR Pixel -> Plane Pre-CSC (Linear sRGB) -> Plane CSC (Linear BT.2020)
          -> Pipe CSC (Panel Gamut) -> Pipe LOG_GAMMA_LUT (ST.2084 PQ)
```

Laptop HDR panels handle that `BT.2020 + PQ` signal in one of two ways:

| Panel / TCON Class | Example Hardware | Behavior in Persistent HDR |
| --- | --- | --- |
| **Hardware `BT.2020` TCON** (Intel AUX HDR TCON `DPCD 0x340` with `supports_2020_gamut=1`) | Dell XPS 13 9350 Tandem OLED | Panel TCON firmware decodes `BT.2020` + `ST.2084` into native panel primaries using factory calibration burned into the panel controller. **Pipe gamut CTM stays at identity.** |
| **Native-Gamut eDP 1.5 VESA AUX / PWM TCON** (no TCON `BT.2020` remap) | Various Lenovo / ASUS / HP ~100% DCI-P3 OLED panels | Panel accepts high-bit-depth PQ brightness but drives its emitters in native `~DCI-P3` primaries without expanding `BT.2020`. Without GPU pipe gamut mapping, `sRGB -> BT.2020` pre-shrinking makes UI and SDR content look ~25-30% desaturated ("washed out"). |

`gbOS86` uses a **3-tier hybrid calibration cascade** (**Manual `gbos.cfg` overrides** -> **Imported `.icc`/`.icm` profile** -> **Automatic EDID + TCON detection**) so panels with hardware `BT.2020` TCONs keep their factory TCON mapping untouched while native-gamut OLED panels automatically get `BT.2020 -> Panel Primaries` pipe CTM compensation and accurate nit curves.

---

## 3. Color & Luminance Calibration Cascade

### Tier 1 — Automatic EDID + TCON Calibration (Default)

With no extra files (`HDR_DISPLAY=auto`, `HDR_GAMUT=auto`):

1. **Luminance (`display_port_0.xml`)**: `hook.sh` parses CTA Extended Tag `0x06` peak and frame-average luminance bytes (`nits = 50 * 2^(CV/32)`) from the connected eDP EDID to build `screenBrightnessMap` and `sdrHdrRatioMap`.
2. **Gamut (`xe` Pipe CSC)**:
   - If `xe` detects an active hardware `BT.2020`-capable eDP HDR TCON (`edp_tcon_bt2020=1`), no extra gamut matrix is applied.
   - Otherwise (`edp_tcon_bt2020=0`), `gbOS86` reads the panel's factory 10-bit CIE 1931 Red, Green, Blue, and White Point `(x, y)` coordinates from **EDID Block 0 (`0x19..0x22`)**, computes the Bradford-adapted 3x3 **`BT.2020 -> Panel Native Primaries`** matrix, and loads it into `xe`'s linear-light pipe CSC (composing cleanly with Android Night Light and Extra Dim).

### Tier 2 — Importing a Factory `.icc` / `.icm` Profile (Recommended When Available)

If your laptop OEM provides a factory Windows Advanced Color (`MHC2`) or standard ICC v2/v4 profile — which includes exact per-panel or per-model primaries and peak/SDR luminance tags (`MHC2`, `lumi`, `rXYZ`/`gXYZ`/`bXYZ`/`wtpt`):

1. **Locate your panel's `.icm` / `.icc` file**:
   - **From an existing Windows install**: Copy the panel `.icm` file from `C:\Windows\System32\spool\drivers\color\` (for example, Lenovo's X-Rite / Monitor INF HDR `.icm` profile).
   - **From your OEM's support site**: Download and extract the *Monitor INF* or *Color Calibration* driver package for your exact laptop model and panel ID.
   - **From a colorimeter on Linux**: Generate a standard DisplayCAL / `argyllcms` matrix ICC profile for the panel's native gamut.
2. **Copy the profile onto the `GBOSSYS` partition**:
   - Place the file at **`gbos/display.icm`** (or `gbos/display.icc`) on the USB stick or installed `GBOSSYS` partition, **or** reference a custom filename in `gbos/gbos.cfg`:
     ```ini
     HDR_ICC=lenovo_oled_hdr.icm
     ```
   - From a running `gbOS86` root shell (Termux / ADB), `/dev/gbos-rw/stick/gbos/` maps directly to `GBOSSYS/gbos/`:
     ```sh
     adb push my_panel.icm /sdcard/Download/display.icm
     adb shell su -c 'cp /sdcard/Download/display.icm /dev/gbos-rw/stick/gbos/display.icm && sync'
     ```
3. **Reboot**: Stage0 automatically extracts the profile's primaries and luminance (preferring `MHC2` / `lumi` nits over generic EDID defaults) and applies both `display_port_0.xml` and the linear pipe gamut CTM.

### Tier 3 — Manual `gbos.cfg` Overrides (Highest Priority)

Edit `gbos/gbos.cfg` (on `GBOSSYS` or `/dev/gbos-rw/stick/gbos/gbos.cfg`) to override any individual piece:

```ini
# HDR mode:
#   auto    - Enable persistent HDR when an xe-connected EDID advertises ST.2084/HLG (default)
#   1       - Force persistent HDR on
#   dynamic - Phone-style on-demand HDR: keep desktop UI in native SDR (sRGB/Display-P3)
#             and switch to BT2100_PQ only while HDR content is on screen
#   0       - Disable HDR (pure SDR sRGB desktop and video)
HDR_DISPLAY=auto

# Gamut compensation in persistent HDR mode:
#   auto    - Identity when eDP TCON handles BT.2020 in hardware; otherwise use HDR_ICC or EDID Block 0 primaries
#   tcon    - Force identity pipe CTM (panel TCON handles BT.2020 natively)
#   edid    - Force BT.2020 -> EDID Block 0 native primaries matrix (fixes washed-out SDR on native-gamut OLEDs)
#   icc     - Force BT.2020 -> imported ICC/ICM primaries matrix
#   "r1 r2 r3 g1 g2 g3 b1 b2 b3" - Custom 3x3 linear matrix (row-major floats)
#HDR_GAMUT=auto

# Optional imported ICC/ICM filename inside gbos/ (auto-detected if named display.icm or display.icc):
#HDR_ICC=display.icm

# Optional luminance overrides (nits) for /vendor/etc/displayconfig/display_port_0.xml
# when EDID omits CTA Tag 0x06 luminance bytes or under-reports True Black peak nits:
#HDR_MAX_NITS=600
#HDR_SDR_NITS=400
```

You can also place a full custom `display_port_0.xml` at `gbos/display_port_0.xml` on `GBOSSYS`, or test forcing Intel's AUX HDR DPCD backlight driver on hybrid VESA/Intel TCONs by adding `MODOPTS="xe.enable_dpcd_backlight=3"` in `gbos.cfg` (remove it if brightness control stops responding).

---

## 4. Verification & Diagnostics

Run the following over `adb shell` (or a local root shell) to inspect active HDR detection, TCON mode, luminance mapping, and gamut calibration:

```sh
su -c '
  echo "=== Props ==="
  getprop ro.surface_flinger.has_HDR_display
  getprop vendor.hwc.drm.persistent_hdr
  getprop vendor.hwc.drm.force_color_mode
  echo "=== Backlight & Xe HDR Params ==="
  head -n 5 /sys/class/backlight/*/{type,max_brightness,actual_brightness} 2>/dev/null
  head -n 5 /sys/module/xe/parameters/edp_* 2>/dev/null
  echo "=== Active display_port_0.xml ==="
  head -n 35 /vendor/etc/displayconfig/display_port_0.xml 2>/dev/null
  echo "=== Stage0 HDR Log ==="
  dmesg | grep -iE "hook:.*HDR|backlight|edp"
'
```

### Troubleshooting Quick Reference

- **SDR UI looks desaturated / washed out with HDR enabled**:
  1. Set `HDR_GAMUT=edid` in `gbos.cfg` (or import your OEM Windows `.icm` as `gbos/display.icm`) if your panel TCON advertises `BT.2020` support without actually remapping `BT.2020` to native OLED primaries.
  2. Alternatively, test `HDR_DISPLAY=dynamic` in `gbos.cfg` so the desktop stays in native SDR (`sRGB`/`Display-P3`) and only enters `BT2100_PQ` during HDR playback.
- **Dark grays look lifted or HDR highlights clip early**:
  - Check `dmesg | grep "display_port_0.xml"` against your panel's rated VESA DisplayHDR True Black peak and sustained SDR nits (e.g. `600` peak / `400` SDR or `500` peak / `300` SDR) and set `HDR_MAX_NITS` and `HDR_SDR_NITS` (or import your Windows `.icm` profile).
- **Prefer pure SDR across the entire OS**:
  - Set `HDR_DISPLAY=0` in `gbos.cfg` and reboot.
