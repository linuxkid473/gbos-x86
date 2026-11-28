#!/usr/bin/env python3
"""Assemble Intel's IPU6 HAL configuration for the Latitude 7320 front camera (OV5678).

    tools/ipu6hal/make_config.py HAL_CFG_DIR WINDOWS_DRIVERSTORE OUT_DIR

HAL_CFG_DIR          the HAL's installed config/linux/ipu6 (build/intel/out/prefix/etc/camera/ipu6)
WINDOWS_DRIVERSTORE  C:\\Windows\\System32\\DriverStore\\FileRepository as seen from Linux
OUT_DIR              becomes /etc/camera/ipu6 in the test root

What it does (the Windows files are proprietary: OUT_DIR is local only, never committed):
- copies the HAL's own Tiger Lake config;
- adds sensors/ov5675-uf.xml (this folder) and "ov5675-uf-6" to libcamhal_profile.xml's
  availableSensors (sensor "ov5675 1-0036" on "Intel IPU6 CSI2 6");
- ov5675.aiqb = the Windows driver's OV5678_0BF501T3_TGL.aiqb (the OV5678's own tuning);
- gcss/graph_settings_ov5675.xml = the Windows OV5678 graph settings, only the graph 100004
  entries (RGB_IR full pipe, YUV processing; Windows' video graph for this sensor);
- gcss/graph_descriptor.xml = the HAL's descriptor plus Windows' <graph id="100004"> (from the
  Windows Intel camera driver's graph_descriptor.xml). Its nodes (isa_lb_ir_video, isa_lb_video,
  post_gdc_video, ...) are defined in the HAL's descriptor with the same firmware program groups
  (pg_id 187, 189), so the Linux firmware runs them.
"""
import glob
import os
import re
import shutil
import sys

HERE = os.path.dirname(os.path.abspath(__file__))


def one(pattern):
    hits = sorted(glob.glob(pattern))
    if not hits:
        sys.exit(f"not found: {pattern}")
    return hits[0]


def main():
    cfg, store, out = sys.argv[1:4]
    if os.path.exists(out):
        shutil.rmtree(out)
    shutil.copytree(cfg, out)

    shutil.copy(os.path.join(HERE, "ov5675-uf.xml"), os.path.join(out, "sensors", "ov5675-uf.xml"))
    prof = os.path.join(out, "libcamhal_profile.xml")
    t = open(prof, encoding="utf-8").read()
    t, n = re.subn(r'(<availableSensors value=")', r'\1ov5675-uf-6,', t, count=1)
    if n != 1:
        sys.exit("availableSensors not found in libcamhal_profile.xml")
    open(prof, "w", encoding="utf-8").write(t)

    drv = one(os.path.join(store, "ov5678.inf_amd64_*"))
    shutil.copy(os.path.join(drv, "OV5678_0BF501T3_TGL.aiqb"), os.path.join(out, "ov5675.aiqb"))

    gs = open(os.path.join(drv, "graph_settings_OV5678_0BF501T3_TGL.xml"), encoding="latin1").read()
    blocks = list(re.finditer(r'<settings key="\d+" id="(\d+)".*?</settings>\s*', gs, re.S))
    if not blocks:
        sys.exit("no <settings> in the Windows graph settings")
    head, tail = gs[:blocks[0].start()], gs[blocks[-1].end():]
    keep = [b.group(0) for b in blocks if b.group(1) == "100004"]
    open(os.path.join(out, "gcss", "graph_settings_ov5675.xml"), "w", encoding="latin1").write(
        head + "".join(keep) + tail)

    ia = one(os.path.join(store, "iacamera64.inf_amd64_*"))
    wd = open(os.path.join(ia, "graph_descriptor.xml"), encoding="latin1").read()
    m = re.search(r'<graph id="100004".*?</graph>', wd, re.S)
    if not m:
        sys.exit("graph 100004 not in the Windows graph_descriptor.xml")
    gd_path = os.path.join(out, "gcss", "graph_descriptor.xml")
    gd = open(gd_path, encoding="latin1").read()
    if '<graph id="100004"' not in gd:
        i = gd.rindex("</graphs>")
        gd = gd[:i] + "    " + m.group(0) + "\n  " + gd[i:]
    # Every node the new graph uses must already be defined (same firmware program groups).
    defined = set(re.findall(r'<(?:node|sink) name="([^"]+)"', gd[:gd.index("<graphs>")]))
    used = {x.split(":")[0] for x in re.findall(r'(?:source|sink|target)="([^"]+)"', m.group(0))}
    missing = sorted(used - defined)
    if missing:
        sys.exit(f"graph 100004 uses nodes the HAL descriptor lacks: {missing}")
    open(gd_path, "w", encoding="latin1").write(gd)

    # PSYS policy for graph 100004: the same topology as the HAL's 100204 (RGB-IR full pipe) with
    # the YUV-domain node variants (isa_lb_video_bayer -> isa_lb_video, isa_lb_rgbir_video_bayer ->
    # isa_lb_ir_video, post_gdc_video_bayer -> post_gdc_video), so the same executors.
    pol_path = os.path.join(out, "psys_policy_profiles.xml")
    pol = open(pol_path, encoding="utf-8").read()
    if '<graph id="100004">' not in pol:
        entry = ('    <graph id="100004">\n'
                 '        <!-- gbOS86: Windows OV5678 video graph, executors as 100204 -->\n'
                 '        <pipe_executor name="ipu6_full_video"  pgs="isa_lb_video,post_gdc_ir_video"/>\n'
                 '        <pipe_executor name="ipu6_full_video1"  pgs="isa_lb_ir_video"/>\n'
                 '        <pipe_executor name="ipu6_full_video2"  pgs="post_gdc_video"/>\n\n'
                 '        <pipe_executor name="ipu6_full_still"  pgs="isa_lb_ir_stills,post_gdc_stills"/>\n'
                 '    </graph>\n')
        i = pol.rindex("</PsysPolicyConfig>")
        pol = pol[:i] + entry + pol[i:]
        open(pol_path, "w", encoding="utf-8").write(pol)
    print(f"{out}: ov5675-uf-6 added; {len(keep)} graph 100004 settings of {len(blocks)}; "
          f"graph 100004 in the descriptor ({len(used)} nodes, all defined)")

    # Test variant (boot 36: graph 100004's output came back garbled in the Linux HAL): the HAL's
    # own Tiger Lake RGB-IR graph 100204 with hand-written OV5678 settings
    # (ov5678_bayer_settings.xml, 1920x1080 NV12), wrapped in Windows' header and OV5678 sensor
    # modes. Same tuning (the Windows .aiqb).
    var = out.rstrip("/") + "-bayer"
    if os.path.exists(var):
        shutil.rmtree(var)
    shutil.copytree(out, var)
    body = open(os.path.join(HERE, "ov5678_bayer_settings.xml"), encoding="utf-8").read()
    open(os.path.join(var, "gcss", "graph_settings_ov5675_bayer.xml"), "w", encoding="latin1").write(
        head + body + tail)
    sp = os.path.join(var, "sensors", "ov5675-uf.xml")
    t = open(sp, encoding="utf-8").read()
    t2 = t.replace('<graphSettingsFile value="graph_settings_ov5675.xml"/>',
                   '<graphSettingsFile value="graph_settings_ov5675_bayer.xml"/>')
    if t2 == t:
        sys.exit("graphSettingsFile not found in the sensor profile")
    open(sp, "w", encoding="utf-8").write(t2)
    print(f"{var}: graph 100204 with ov5678_bayer_settings.xml")


if __name__ == "__main__":
    main()
