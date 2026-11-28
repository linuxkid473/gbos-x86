#!/usr/bin/env python3
"""Assemble Intel's IPU6 HAL configuration for the Latitude 7320 cameras (front OV5678, rear OV8856).

    tools/ipu6hal/make_config.py HAL_CFG_DIR WINDOWS_DRIVERSTORE OUT_DIR

HAL_CFG_DIR          the HAL's installed config/linux/ipu6 (build/intel/out/prefix/etc/camera/ipu6)
WINDOWS_DRIVERSTORE  C:\\Windows\\System32\\DriverStore\\FileRepository as seen from Linux
OUT_DIR              becomes /etc/camera/ipu6 in the root (build/ipu6hal-root/etc/camera/ipu6)

What it does (the Windows files are proprietary: OUT_DIR is local only, never committed):
- copies the HAL's own Tiger Lake config;
- adds sensors/ov5675-uf.xml and sensors/ov8856-uf.xml (this folder) and "ov5675-uf-6",
  "ov8856-uf-1" to libcamhal_profile.xml's availableSensors (sensors "ov5675 1-0036" on
  "Intel IPU6 CSI2 6" and "ov8856 2-0036" on "Intel IPU6 CSI2 1");
- front: ov5675.aiqb = Windows' OV5678_0BF501T3_TGL.aiqb; gcss/graph_settings_ov5675.xml =
  Windows' OV5678 header and sensor modes + ov5678_bayer_settings.xml (Intel's Tiger Lake RGB-IR
  graph 100204 with hand-written OV5678 sizes: NV12 1920x1080 (boots 39-44), 1920x1440, and
  2560x1920 + 1920x1440 for full-size stills). Windows' own graph
  100004 gave garbled output in the Linux HAL (boots 35-37) and is not used.
- rear: ov8856.aiqb = Windows' OV8856_0BA801T3_TGL.aiqb; gcss/graph_settings_ov8856.xml =
  Windows' OV8856 graph settings, header + the single key 8007 entry (graph 100000, the Bayer
  full pipe that the Linux descriptor defines with the same 92 kernels; one NV12 1920x1440
  output), adapted to the Linux driver: its 3280x2464 mode instead of Windows' 3280x2468 (Windows
  crops 2+2 lines in the pixel formatter), and the Linux firmware's vertical_padding_1_0 kernel on
  the main output, which Windows' settings leave out (Intel's ar0234 entries have it); plus key
  8046, Windows' still-pipe entry (3264x2448 + a 448x336 thumbnail output), adapted the same way.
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


def split_settings(path):
    """(head, [(key, id, text)], tail) of a graph settings file."""
    gs = open(path, encoding="latin1").read()
    blocks = list(re.finditer(r'<settings key="(\d+)" id="(\d+)".*?</settings>\s*', gs, re.S))
    if not blocks:
        sys.exit(f"no <settings> in {path}")
    return (gs[:blocks[0].start()], [(b.group(1), b.group(2), b.group(0)) for b in blocks],
            gs[blocks[-1].end():])


def sub1(pattern, repl, text, what):
    text, n = re.subn(pattern, repl, text, count=1, flags=re.S)
    if n != 1:
        sys.exit(f"OV8856 settings: {what} not found")
    return text


def rear_entry(entry):
    """Windows' key 8007 (graph 100000) for the Linux ov8856 driver's 3280x2464 mode."""
    e = entry
    # Pixel formatter: Windows reads 2468 lines and crops 2 + 2; Linux delivers 2464.
    e = sub1(r'(<pixelformatter>\s*<input width="3280" height=")2468(" top=")2(" left="0" bottom=")2(")',
             r'\g<1>2464\g<2>0\g<3>0\g<4>', e, "pixelformatter crop")
    e = e.replace('height="2468"', 'height="2464"').replace("3280X2468", "3280X2464")
    # Sensor port format as the Linux driver reports it (SGRBG10; Windows' entry says BG10 while its
    # own header and csi_be say GRBG).
    e = sub1(r'(<port_0 format=")BG10(")', r"\1GR10\2", e, "sensor port format")
    # The Linux descriptor's isa_lb_video feeds "main" through vertical_padding_1_0.
    m = re.search(r'<main format="YUV420_10_PL" width="(\d+)" height="(\d+)"', e)
    if not m:
        sys.exit("OV8856 settings: isa_lb_video main not found")
    w, h = m.groups()
    pad = (f'    <vertical_padding_1_0>\n'
           f'      <input width="{w}" height="{h}" top="0" left="0" bottom="0" right="0" />\n'
           f'      <output width="{w}" height="{h}" top="0" left="0" bottom="0" right="0" />\n'
           f'    </vertical_padding_1_0>\n    ')
    if "vertical_padding_1_0" not in e:
        e = sub1(r"(<b2i_ds_1_0_0>)", pad + r"\1", e, "b2i_ds_1_0_0")
    # Empty DVS terminal (DVS off); Intel's Linux 100000 entries have none.
    e = e.replace("<dvs_mv_l0 />\n", "").replace("<dvs_mv_l0 />", "")
    if "2468" in e:
        sys.exit("OV8856 settings: 2468 left after the adaptation")
    return e


def rear_still_entry(entry):
    """Windows' key 8046 (graph 100000 still pipe: 3264x2448 + 448x336) for the Linux 3280x2464 mode."""
    e = entry
    e = sub1(r'(<pixelformatter>\s*<input width="3280" height=")2468(" top=")2(" left="0" bottom=")2(")',
             r'\g<1>2464\g<2>0\g<3>0\g<4>', e, "still pixelformatter crop")
    e = e.replace('height="2468"', 'height="2464"').replace("3280X2468", "3280X2464")
    e = sub1(r'(<port_0 format=")BG10(")', r"\1GR10\2", e, "still sensor port format")
    # The Linux descriptor's isa_lb_stills has vertical_padding_1_0 on "main" too.
    m = re.search(r'<isa_lb_stills>\s*<main format="YUV420_10_PL" width="(\d+)" height="(\d+)"', e)
    if not m:
        sys.exit("OV8856 still settings: isa_lb_stills main not found")
    w, h = m.groups()
    pad = (f'    <vertical_padding_1_0>\n'
           f'      <input width="{w}" height="{h}" top="0" left="0" bottom="0" right="0" />\n'
           f'      <output width="{w}" height="{h}" top="0" left="0" bottom="0" right="0" />\n'
           f'    </vertical_padding_1_0>\n    ')
    if "vertical_padding_1_0" not in e:
        e = sub1(r"(<padder_bayer_a>)", pad + r"\1", e, "still padder_bayer_a")
    e = e.replace("<dvs_mv_l0 />\n", "").replace("<dvs_mv_l0 />", "")
    if "2468" in e:
        sys.exit("OV8856 still settings: 2468 left after the adaptation")
    return e


def main():
    cfg, store, out = sys.argv[1:4]
    if os.path.exists(out):
        shutil.rmtree(out)
    shutil.copytree(cfg, out)

    for f in ("ov5675-uf.xml", "ov8856-uf.xml"):
        shutil.copy(os.path.join(HERE, f), os.path.join(out, "sensors", f))
    prof = os.path.join(out, "libcamhal_profile.xml")
    t = open(prof, encoding="utf-8").read()
    t, n = re.subn(r'(<availableSensors value=")', r"\1ov5675-uf-6,ov8856-uf-1,", t, count=1)
    if n != 1:
        sys.exit("availableSensors not found in libcamhal_profile.xml")
    open(prof, "w", encoding="utf-8").write(t)

    # Front OV5678: graph 100204 with our settings, in Windows' header and sensor modes.
    drv = one(os.path.join(store, "ov5678.inf_amd64_*"))
    shutil.copy(os.path.join(drv, "OV5678_0BF501T3_TGL.aiqb"), os.path.join(out, "ov5675.aiqb"))
    head, _, tail = split_settings(os.path.join(drv, "graph_settings_OV5678_0BF501T3_TGL.xml"))
    body = open(os.path.join(HERE, "ov5678_bayer_settings.xml"), encoding="utf-8").read()
    open(os.path.join(out, "gcss", "graph_settings_ov5675.xml"), "w", encoding="latin1").write(
        head + body + tail)

    # Rear OV8856: Windows' graph 100000 key 8007, adapted.
    drv = one(os.path.join(store, "ov8856.inf_amd64_*"))
    shutil.copy(os.path.join(drv, "OV8856_0BA801T3_TGL.aiqb"), os.path.join(out, "ov8856.aiqb"))
    head, blocks, tail = split_settings(os.path.join(drv, "graph_settings_OV8856_0BA801T3_TGL.xml"))
    entry = [b for b in blocks if b[0] == "8007" and b[1] == "100000"]
    still = [b for b in blocks if b[0] == "8046" and b[1] == "100000"]
    if len(entry) != 1 or len(still) != 1:
        sys.exit("key 8007 or 8046 (graph 100000) not in the Windows OV8856 graph settings")
    head = head.replace('height="2468"', 'height="2464"').replace("3280X2468", "3280X2464")
    open(os.path.join(out, "gcss", "graph_settings_ov8856.xml"), "w", encoding="latin1").write(
        head + rear_entry(entry[0][2]) + rear_still_entry(still[0][2]) + tail)

    # Both graphs must be defined in the HAL's own descriptor and PSYS policy.
    gd = open(os.path.join(out, "gcss", "graph_descriptor.xml"), encoding="latin1").read()
    pol = open(os.path.join(out, "psys_policy_profiles.xml"), encoding="utf-8").read()
    for gid in ("100204", "100000"):
        if f'<graph id="{gid}"' not in gd or f'<graph id="{gid}">' not in pol:
            sys.exit(f"graph {gid} missing from the HAL's descriptor or PSYS policy")
    print(f"{out}: ov5675-uf-6 (graph 100204: 1920x1080, 1920x1440, 2560x1920 + 1920x1440) and "
          f"ov8856-uf-1 (graph 100000: key 8007 1920x1440 video, key 8046 3264x2448 + 448x336 still) added")


if __name__ == "__main__":
    main()
