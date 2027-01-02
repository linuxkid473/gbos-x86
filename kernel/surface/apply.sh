#!/bin/sh
# Surface Pro 5 (and the other gen4-6 Surfaces): the linux-surface kernel changes this kernel needs, applied to the kernel source
# root (default /build/src). Run inside gbos-kbuild, after the other patches. Idempotent.
#
#   0001, 0002  mwifiex: PCI bridge reset quirk and bridge_d3 off for Surface gen4+ (Marvell 88W8897 Wi-Fi). Both act only on
#               the Surface models in their DMI tables.
#   0003, 0004  hid: Intel Precise Touch and Stylus (IPTS) driver, drivers/hid/ipts (CONFIG_HID_IPTS): touchscreen and pen on the
#               Surface Pro 4-7 / Book 1-2 / Laptop 1-3; iptsd (usb/surface/iptsd-run.sh) turns its raw frames into input events.
#   iommu       identity mapping for the IPTS HECI function (00:16.4, 8086:9d3e / 8086:34e4). This kernel has
#               INTEL_IOMMU_DEFAULT_ON=y; without it IPTS fails with "DMAR: [DMA Read NO_PASID] ... PTE Read access is not set".
#               Ported from linux-surface's "iommu: Use IOMMU passthrough mode for IPTS" (its context no longer applies to
#               6.18.21) with one change: the quirk also requires DMI sys_vendor "Microsoft Corporation", so no other laptop's
#               DMA mapping changes.
#   mei         the Ice Lake iTouch HECI id 0x34E4 (MEI_DEV_ID_ICP_LP_3) in mei_me. Mainline has the iTouch ids up to Comet Lake but
#               not this one, so on the Surface Laptop 3 (Intel) 00:16.4 gets no driver and ipts never starts (HANDOFF 2026-11-27).
#               Ported from linux-surface's "mei: me: Add Icelake device ID for iTouch" (Dorian Stoll); its id names are newer
#               than this tree's.
#   0005, 0006  hid: Intel Touch Host Controller (ITHC) driver, drivers/hid/ithc (CONFIG_HID_ITHC): touchscreen and pen on the
#               Surface Pro 8 / 9 (and the other Tiger Lake to Raptor Lake Surfaces). The touch chip sits on the THC at 00:10.6
#               (8086:a0d0 Tiger Lake, 8086:51d0 Alder Lake-P); ithc drives it in legacy mode and registers it as a hidraw node
#               that iptsd reads, like IPTS. 0005 turns off MSI source-id checking for the Lakefield/Tiger Lake THC ids only
#               (their interrupts carry another requester id). Meteor Lake and newer THCs are not in ithc's table: they stay with
#               the kernel's own intel-thc-hid (INTEL_QUICKSPI/QUICKI2C, e.g. the Surface Laptop 7 touchpad).
#               Surface Pro 9 (i5-1235U): touch and pen work with it (issue 103, MrDanMak, boot-17: 045E:0C52).
#   sp8-ithc-hidraw  Surface Pro 8: ithc registers its HID device with HID_CONNECT_HIDRAW only (and only for HID devices whose
#               parent is ithc), so Android's InputReader never opens raw /dev/input/event* nodes with EPOLLWAKEUP and ithc's
#               suspend-time HID teardown no longer aborts s2idle. iptsd reads the hidraw node as before.
#
# Source: github.com/linux-surface/linux-surface patches/6.18/0003-mwifiex.patch, 0005-ipts.patch and 0006-ithc.patch at commit
# 4c057ebc8f38 (2026-11-23), GPL-2.0, authors as in each patch. The one commit of those series this tree does not need (btusb LE
# scan interval) is left out. 0006-ithc.patch is split into its two commits, unchanged.
set -e
P=${P:-/host/kernel/surface}
SRC=${SRC:-/build/src}
cd "$SRC"

# git apply, not patch: the gbos-kbuild image (kernel/docker/Dockerfile) has git but no patch(1). It works on a plain tree (no .git).
# Idempotent through a stamp per patch in .gbos-surface/ (a reverse check cannot tell: 0002 changes the files 0001 adds).
STAMP=.gbos-surface
mkdir -p $STAMP
apply_once() { # patch file
  n=$(basename "$1")
  if [ -f "$STAMP/$n" ]; then
    echo "surface: already applied $n"
  else
    git apply -p1 "$1"
    : > "$STAMP/$n"
    echo "surface: applied $n"
  fi
}
apply_once $P/0001-mwifiex-Add-quirk-resetting-the-PCI-bridge-on-MS-Sur.patch
apply_once $P/0002-mwifiex-pcie-disable-bridge_d3-for-Surface-gen4.patch
apply_once $P/0003-hid-Add-support-for-Intel-Precise-Touch-and-Stylus.patch
apply_once $P/0004-hid-ipts-Fix-size-of-synthesized-HID-data-report.patch
apply_once $P/0005-iommu-intel-Disable-source-id-verification-for-ITHC.patch
apply_once $P/0006-hid-Add-support-for-Intel-Touch-Host-Controller.patch
apply_once $P/sp8-ithc-hidraw.patch

python3 - drivers/iommu/intel/iommu.c <<'EOF'
import sys

path = sys.argv[1]
s = open(path).read()
if 'quirk_iommu_ipts' in s:
    print('surface: iommu IPTS quirk already present')
    sys.exit(0)


def after(anchor, text):
    global s
    if s.count(anchor) != 1:
        sys.exit('surface: iommu anchor not found exactly once: %r' % anchor)
    s = s.replace(anchor, anchor + text)


after('#define IS_AZALIA(pdev) ((pdev)->vendor == 0x8086 && (pdev)->device == 0x3a3e)\n', '''
/* gbos/linux-surface: the IPTS (Intel Precise Touch) HECI function of the Surface Pro 4-7, Book 1-2, Laptop 1-3 */
#define IS_IPTS(pdev) ( \\
		((pdev)->vendor == PCI_VENDOR_ID_INTEL && (pdev)->device == 0x9D3E) || \\
		((pdev)->vendor == PCI_VENDOR_ID_INTEL && (pdev)->device == 0x34E4) \\
	)
''')
after('static int disable_igfx_iommu;\n', 'static int dmar_map_ipts = 1;\n')
after('#define IDENTMAP_AZALIA\t\t4\n', '#define IDENTMAP_IPTS\t\t16\n')
after('''		if ((iommu_identity_mapping & IDENTMAP_AZALIA) && IS_AZALIA(pdev))
			return IOMMU_DOMAIN_IDENTITY;
''', '''
		if ((iommu_identity_mapping & IDENTMAP_IPTS) && IS_IPTS(pdev))
			return IOMMU_DOMAIN_IDENTITY;
''')
if s.count('\tcheck_tylersburg_isoch();\n') != 1:
    sys.exit('surface: iommu anchor check_tylersburg_isoch not found exactly once')
s = s.replace('\tcheck_tylersburg_isoch();\n', '''	if (!dmar_map_ipts)
		iommu_identity_mapping |= IDENTMAP_IPTS;

	check_tylersburg_isoch();
''')
anchor = 'static void quirk_iommu_rwbf(struct pci_dev *dev)\n'
if s.count(anchor) != 1:
    sys.exit('surface: iommu anchor quirk_iommu_rwbf not found exactly once')
s = s.replace(anchor, '''/*
 * IPTS DMA faults with DMA remapping on (linux-surface "iommu: Use IOMMU passthrough mode for IPTS"). gbos: Surfaces only, so the
 * mapping of any other machine that happens to expose 8086:9d3e is unchanged.
 */
static void quirk_iommu_ipts(struct pci_dev *dev)
{
	if (!IS_IPTS(dev))
		return;

	if (!dmi_match(DMI_SYS_VENDOR, "Microsoft Corporation"))
		return;

	if (risky_device(dev))
		return;

	pci_info(dev, "Disabling IOMMU for IPTS\\n");
	dmar_map_ipts = 0;
}
DECLARE_PCI_FIXUP_HEADER(PCI_VENDOR_ID_INTEL, 0x9D3E, quirk_iommu_ipts);
DECLARE_PCI_FIXUP_HEADER(PCI_VENDOR_ID_INTEL, 0x34E4, quirk_iommu_ipts);

''' + anchor)
open(path, 'w').write(s)
print('surface: iommu IPTS quirk added')
EOF

python3 - drivers/misc/mei/hw-me-regs.h drivers/misc/mei/pci-me.c <<'EOF'
import sys

regs, tbl = sys.argv[1], sys.argv[2]
r = open(regs).read()
t = open(tbl).read()
if 'MEI_DEV_ID_ICP_LP_3' in r and 'MEI_DEV_ID_ICP_LP_3' in t:
    print('surface: mei Ice Lake iTouch id already present')
    sys.exit(0)


def add(s, anchor, text, name):
    if s.count(anchor) != 1:
        sys.exit('surface: mei anchor not found exactly once in %s: %r' % (name, anchor))
    return s.replace(anchor, anchor + text)


r = add(r, '#define MEI_DEV_ID_ICP_LP     0x34E0  /* Ice Lake Point LP */\n',
        '#define MEI_DEV_ID_ICP_LP_3   0x34E4  /* Ice Lake Point LP 3 (iTouch) */\n', regs)
t = add(t, '\t{MEI_PCI_DEVICE(MEI_DEV_ID_ICP_LP, MEI_ME_PCH12_CFG)},\n',
        '\t{MEI_PCI_DEVICE(MEI_DEV_ID_ICP_LP_3, MEI_ME_PCH12_CFG)},\n', tbl)
open(regs, 'w').write(r)
open(tbl, 'w').write(t)
print('surface: mei Ice Lake iTouch id added')
EOF

python3 $P/surface_battery_android.py drivers/power/supply/surface_battery.c

# Surface Pro 9 IR camera (SMO55F0 / ST VD55G0, ported from linux-surface/kernel PR #169)
apply_once $P/05-ipu-bridge-smo55f0.patch
apply_once $P/06-int3472-dovdd-smo55f0.patch
apply_once $P/07-vd55g0-ir-camera.patch

# Surface Pro 9 lid GPE (0x52, from linux-surface patches/6.18/0012-surface-gpe.patch, DMI_MATCH for leading-space sys_vendor)
apply_once $P/08-surface-gpe-sp9.patch
