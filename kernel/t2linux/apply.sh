#!/bin/sh
# Apple T2 Mac support (MacBookAir8,1 and other T2 Intel Macs): apply the 6.18 patchset from
# t2linux/linux-t2-patches to the kernel source root (default /build/src). Idempotent.
#
# Source: https://github.com/t2linux/linux-t2-patches (branch 6.18, commit
# cd1458d7a43ff99f27bb93ac0e8268ee17e4e1cc, 2026-12-29), GPL-2.0, authors as in each patch.
# 91xx are gbOS86's own patches (GPL-2.0), see the text at the top of each.
#
# Differences from upstream 6.18.x handled cleanly for AOSP android17-6.18 (6.18.21, commit 3938c8d9):
#  - drivers/staging/{Kconfig,Makefile}: AOSP adds android/, so integrate t2bce directly instead of 1002.
#  - left out, because the MacBookAir8,1 (the only Mac this was tested on) has no such part: 2008 and 2009 (MacBook Pros with a second
#    GPU), 5001 (Touch Bar); and 8001/8002 (APFS driver).
#  - applesmc.c: backport 6.18.x stable workqueue leak fix in applesmc_create_key_backlight() so 3001-3009 apply cleanly.
#  - hid-magicmouse.c: backport 6.18.x stable DOUBLE_REPORT_ID recursion guard (__magicmouse_raw_event) so 4001/4004 apply cleanly.
#  - 4001-asahi-trackpad.patch is a 20-commit mbox, so split via git mailsplit and apply sequentially.
#  - CVE-2026-161710: fix Apple 64-bit EFI properties get_all() UINTN stack corruption in x86-stub.c.
#  - patch_t2audio_pcm.py: software ring + S16_LE/S32_LE -> BridgeOS S24_LE converter for Android's dras HAL.
set -e
P=${P:-/host/kernel/t2linux}
PATCHDIR=${T2_PATCHDIR:-$P/patches}
SRC=${SRC:-/build/src}
[ -d "$PATCHDIR" ] || { echo "t2linux: missing patch directory $PATCHDIR" >&2; exit 1; }
cd "$SRC"

STAMP=.gbos-t2linux
mkdir -p "$STAMP"

apply_once() {
  f="$PATCHDIR/$1"
  [ -f "$f" ] || { echo "t2linux: missing patch $f" >&2; exit 1; }
  if [ -f "$STAMP/$1" ]; then
    echo "t2linux: already applied $1"
  else
    git apply -p1 "$f"
    : > "$STAMP/$1"
    echo "t2linux: applied $1"
  fi
}

apply_mbox_once() {
  f="$PATCHDIR/$1"
  [ -f "$f" ] || { echo "t2linux: missing patch $f" >&2; exit 1; }
  if [ -f "$STAMP/$1" ]; then
    echo "t2linux: already applied $1"
    return 0
  fi
  _tmp=$(mktemp -d)
  git mailsplit -o"$_tmp" "$f" > /dev/null
  for _part in "$_tmp"/*; do
    git apply -p1 "$_part" 2>/dev/null || git apply -C1 -p1 "$_part"
  done
  rm -rf "$_tmp"
  : > "$STAMP/$1"
  echo "t2linux: applied $1 (split mbox)"
}

# 1. t2bce driver stack (1001 + AOSP-compatible Kconfig/Makefile integration + 1003)
apply_once 1001-Add-t2bce-driver-stack.patch
if ! grep -q 'drivers/staging/t2bce/Kconfig' drivers/staging/Kconfig; then
  sed -i 's|^endif # STAGING$|source "drivers/staging/t2bce/Kconfig"\n\nendif # STAGING|' drivers/staging/Kconfig
  echo "t2linux: integrated t2bce into drivers/staging/Kconfig"
fi
if ! grep -q 'CONFIG_T2BCE_CORE' drivers/staging/Makefile; then
  printf 'obj-$(CONFIG_T2BCE_CORE)\t\t+= t2bce/\n' >> drivers/staging/Makefile
  echo "t2linux: integrated t2bce into drivers/staging/Makefile"
fi
apply_once 1003-Fix-for-6.18.patch

# 2. i915 BIOS framebuffer quirk, brcmfmac Wi-Fi fixes
for patch in \
  7001-drm-i915-fbdev-Discard-BIOS-framebuffers-exceeding-h.patch \
  9003-PATCH-wireless-next-v2-wifi-brcmfmac-Improve-D3-substate-entering-timeout-handling.patch \
  9006-wifi-brcmfmac-keep-ND-offload-off-on-the-BCM4355-and.patch
do
  apply_once "$patch"
done

# 3. Backport upstream 6.18.x applesmc_create_key_backlight workqueue-leak fix, then apply 3001-3009
if [ ! -f "$STAMP/0000-applesmc-618-backport" ]; then
  python3 - drivers/hwmon/applesmc.c <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
old = """static int applesmc_create_key_backlight(void)
{
\tif (!smcreg.has_key_backlight)
\t\treturn 0;
\tapplesmc_led_wq = create_singlethread_workqueue("applesmc-led");
\tif (!applesmc_led_wq)
\t\treturn -ENOMEM;
\treturn led_classdev_register(&pdev->dev, &applesmc_backlight);
}"""
new = """static int applesmc_create_key_backlight(void)
{
\tint ret;

\tif (!smcreg.has_key_backlight)
\t\treturn 0;
\tapplesmc_led_wq = create_singlethread_workqueue("applesmc-led");
\tif (!applesmc_led_wq)
\t\treturn -ENOMEM;
\tret = led_classdev_register(&pdev->dev, &applesmc_backlight);
\tif (ret)
\t\tdestroy_workqueue(applesmc_led_wq);
\treturn ret;
}"""
if new not in s:
    assert old in s, "applesmc_create_key_backlight anchor not found"
    s = s.replace(old, new, 1)
    open(p, "w").write(s)
PYEOF
  : > "$STAMP/0000-applesmc-618-backport"
  echo "t2linux: applied applesmc 6.18.x backport"
fi

for patch in \
  3001-applesmc-convert-static-structures-to-drvdata.patch \
  3002-applesmc-make-io-port-base-addr-dynamic.patch \
  3003-applesmc-switch-to-acpi_device-from-platform.patch \
  3004-applesmc-key-interface-wrappers.patch \
  3005-applesmc-basic-mmio-interface-implementation.patch \
  3006-applesmc-fan-support-on-T2-Macs.patch \
  3007-applesmc-Add-iMacPro-to-applesmc_whitelist.patch \
  3008-applesmc-make-applesmc_remove-void.patch \
  3009-applesmc-battery-charge-limiter.patch
do
  apply_once "$patch"
done

# 4. Backport upstream 6.18.x hid-magicmouse DOUBLE_REPORT_ID recursion guard, then apply 4001/4003/4004
if [ ! -f "$STAMP/0000-magicmouse-618-backport" ]; then
  python3 - drivers/hid/hid-magicmouse.c <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
if "__magicmouse_raw_event(" not in s:
    old_sig = """static int magicmouse_raw_event(struct hid_device *hdev,
\t\tstruct hid_report *report, u8 *data, int size)"""
    new_sig = """static int __magicmouse_raw_event(struct hid_device *hdev,
\t\tstruct hid_report *report, u8 *data, int size, bool nested)"""
    assert old_sig in s, "magicmouse_raw_event signature not found"
    s = s.replace(old_sig, new_sig, 1)

    old_dbl = """\tcase DOUBLE_REPORT_ID:
\t\t/* Sometimes the trackpad sends two touch reports in one
\t\t * packet.
\t\t */
\t\tmagicmouse_raw_event(hdev, report, data + 2, data[1]);
\t\tmagicmouse_raw_event(hdev, report, data + 2 + data[1],
\t\t\tsize - 2 - data[1]);
\t\treturn 0;"""
    new_dbl = """\tcase DOUBLE_REPORT_ID:
\t\t/* Sometimes the trackpad sends two touch reports in one
\t\t * packet.
\t\t */
\t\tif (nested) {
\t\t\thid_warn(hdev, "nested DOUBLE_REPORT_ID\\n");
\t\t\treturn 0;
\t\t}
\t\tif (size < 2 || data[1] > size - 2) {
\t\t\thid_warn(hdev, "invalid size value (%d) for DOUBLE_REPORT_ID\\n",
\t\t\t\t size);
\t\t\treturn 0;
\t\t}

\t\t__magicmouse_raw_event(hdev, report, data + 2, data[1], true);
\t\t__magicmouse_raw_event(hdev, report, data + 2 + data[1],
\t\t\tsize - 2 - data[1], true);
\t\treturn 0;"""
    assert old_dbl in s, "DOUBLE_REPORT_ID block not found"
    s = s.replace(old_dbl, new_dbl, 1)

    old_end = """\tinput_sync(input);
\treturn 1;
}

static int magicmouse_event("""
    new_end = """\tinput_sync(input);
\treturn 1;
}

static int magicmouse_raw_event(struct hid_device *hdev,
\t\tstruct hid_report *report, u8 *data, int size)
{
\treturn __magicmouse_raw_event(hdev, report, data, size, false);
}

static int magicmouse_event("""
    assert old_end in s, "magicmouse_raw_event end anchor not found"
    s = s.replace(old_end, new_end, 1)

    old_drv = """static struct hid_driver magicmouse_driver = {
\t.name = "magicmouse",
\t.id_table = magic_mice,
\t.probe = magicmouse_probe,
\t.remove = magicmouse_remove,
\t.report_fixup = magicmouse_report_fixup,
\t.raw_event = magicmouse_raw_event,
\t.event = magicmouse_event,
\t.input_mapping = magicmouse_input_mapping,
\t.input_configured = magicmouse_input_configured,
};"""
    new_drv = """#ifdef CONFIG_PM
static int magicmouse_reset_resume(struct hid_device *hdev)
{
\tstruct magicmouse_sc *msc = hid_get_drvdata(hdev);

\t/*
\t * After resume from suspend, the Magic Trackpad needs the multi-touch
\t * enable report.  Only the HID_TYPE_USBMOUSE interface accepts it, and
\t * it must be deferred. Sending it inline here is too early.
\t */
\tif (msc && hdev->type == HID_TYPE_USBMOUSE)
\t\tschedule_delayed_work(&msc->work, msecs_to_jiffies(500));

\treturn 0;
}
#endif

static struct hid_driver magicmouse_driver = {
\t.name = "magicmouse",
\t.id_table = magic_mice,
\t.probe = magicmouse_probe,
\t.remove = magicmouse_remove,
\t.report_fixup = magicmouse_report_fixup,
\t.raw_event = magicmouse_raw_event,
\t.event = magicmouse_event,
\t.input_mapping = magicmouse_input_mapping,
\t.input_configured = magicmouse_input_configured,
#ifdef CONFIG_PM
\t.reset_resume = magicmouse_reset_resume,
#endif
};"""
    assert old_drv in s, "magicmouse_driver anchor not found"
    s = s.replace(old_drv, new_drv, 1)
    open(p, "w").write(s)
PYEOF
  : > "$STAMP/0000-magicmouse-618-backport"
  echo "t2linux: applied hid-magicmouse 6.18.x backport"
fi

apply_mbox_once 4001-asahi-trackpad.patch
apply_once 4003-HID-apple-ignore-the-trackpad-on-T2-Macs.patch
apply_once 4004-HID-magicmouse-Add-support-for-trackpads-found-on-T2.patch

# 5. Fix CVE-2026-161710: Apple 64-bit EFI properties protocol get_all() writes UINTN (8 bytes)
# through the size pointer. In 6.18.21, x86-stub.c passed a u32 on the stack, which under Clang 22
# sat immediately before `apple_properties_protocol_t *p` and zeroed its low 32 bits -> instant hang.
if [ ! -f "$STAMP/0000-apple-props-uintn-fix" ]; then
  python3 - drivers/firmware/efi/libstub/efistub.h drivers/firmware/efi/libstub/x86-stub.c <<'PYEOF'
import sys

hdr_p, stub_p = sys.argv[1], sys.argv[2]

h = open(hdr_p).read()
old_h = """\t\tefi_status_t (__efiapi *get_all)(apple_properties_protocol_t *,
\t\t\t\t\t\t void *buffer, u32 *);"""
new_h = """\t\tefi_status_t (__efiapi *get_all)(apple_properties_protocol_t *,
\t\t\t\t\t\t void *buffer, unsigned long *);"""
if new_h not in h:
    assert old_h in h, "efistub.h apple_properties_protocol get_all anchor not found"
    open(hdr_p, "w").write(h.replace(old_h, new_h, 1))

s = open(stub_p).read()
old_s = """\tefi_status_t status;
\tu32 size = 0;
\tapple_properties_protocol_t *p;"""
new_s = """\tefi_status_t status;
\tunsigned long size = 0;
\tapple_properties_protocol_t *p;"""
if new_s not in s:
    assert old_s in s, "x86-stub.c retrieve_apple_device_properties size anchor not found"
    s = s.replace(old_s, new_s, 1)
    old_chk = """\tefi_call_proto(p, get_all, NULL, &size);
\tif (!size)
\t\treturn;"""
    new_chk = """\tefi_call_proto(p, get_all, NULL, &size);
\tif (!size || size > U32_MAX)
\t\treturn;"""
    assert old_chk in s, "x86-stub.c get_all check anchor not found"
    s = s.replace(old_chk, new_chk, 1)
    open(stub_p, "w").write(s)
PYEOF
  : > "$STAMP/0000-apple-props-uintn-fix"
  echo "t2linux: applied CVE-2026-161710 Apple EFI properties UINTN fix"
fi

# 6. Apple T2 Audio software PCM adapter: expose S32_LE/S16_LE and arbitrary period/buffer
# sizes (required by Android's dras/tinyalsa HAL; avoids dras's left-justified S24_LE mismatch).
python3 "$P/patch_t2audio_pcm.py" "$SRC"

# 7. Real S3 sleep: no 7.7 s Thunderbolt stall on wake, and KEY_WAKEUP only for a person's wake (off until button.user_wake_only=1).
# A sleep cancelled right before S3 costs neither the Wi-Fi card (9103) nor, if the card is lost anyway, the next sleep (9104). Nor does a
# timer cancel it that late any more (9105), because the laptop resets itself in the next sleep.
# Test: kernel/isa_emu_test/run_t2_s3_qemu.py
apply_once 9101-PCI-keep-the-Thunderbolt-controller-of-T2-Macs-in-D0-for-S3.patch
apply_once 9102-ACPI-tell-a-persons-S3-wake-from-a-clock-alarm.patch
apply_once 9103-ACPI-tell-Apples-firmware-at-once-that-S3-was-cancelled.patch
apply_once 9104-wifi-brcmfmac-do-not-crash-on-suspend-without-the-card.patch
apply_once 9105-ACPI-do-not-cancel-S3-on-Macs-once-the-devices-are-off.patch
