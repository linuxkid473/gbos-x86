#!/usr/bin/env python3
"""Two small upstream fixes our 6.18.21 tree lacks. Run in gbos-kbuild:
    python3 kernel/isa_emu_patch/upstream_fixes.py [KERNEL_SRC]        (default /build/src)
Only btrtl.ko and intel-hid.ko change (no kernel image change). Idempotent; an anchor that is not found exactly once aborts
without touching that file.

1. btrtl: a failed read of the RTL_SEC_PROJ register jumps to err_free with ret still 0, so btrtl_initialize() returns
   ERR_PTR(0) = NULL, IS_ERR() is false and btrtl_setup_realtek() hands NULL to btrtl_download_firmware(): a NULL pointer
   Oops while Bluetooth starts on a Realtek chip whose register read fails. Fix as in fukayatti/gbos-x86-port
   (kernel/patches/0002-btrtl-fix-null-return-on-read-failure.patch): return the read's error. Not upstream yet.
2. intel-hid: upstream c085d82613d5 "platform/x86: intel-hid: Protect ACPI notify handler against recursion" (Cc stable, in
   v7.2): ACPI notify handlers may run on several CPUs at once, so two tablet-mode events can both register the lazily
   created "Intel HID switches" input device (duplicate sysfs entry, then a NULL dereference). A mutex serialises
   notify_handler(). The Latitude 7320 creates the switches at probe (enable_sw_tablet_mode=2), so this protects the other
   convertibles that rely on the lazy path."""
import sys

root = (sys.argv[1] if len(sys.argv) > 1 else '/build/src').rstrip('/')


def edit(path, old, new, label):
    p = root + '/' + path
    s = open(p).read()
    if new in s:
        print('already applied: ' + label)
        return
    if s.count(old) != 1:
        sys.exit('ANCHOR NOT FOUND exactly once for: ' + label + ' in ' + path)
    open(p, 'w').write(s.replace(old, new))
    print('applied: ' + label)


BTRTL = 'drivers/bluetooth/btrtl.c'
edit(BTRTL,
     '\trc = btrtl_vendor_read_reg16(hdev, RTL_SEC_PROJ, reg_val);\n\tif (rc < 0)\n\t\tgoto err_free;\n',
     '\trc = btrtl_vendor_read_reg16(hdev, RTL_SEC_PROJ, reg_val);\n\tif (rc < 0) {\n'
     '\t\t/* gbos: err_free returns ERR_PTR(ret) and ret is 0 here: the caller would use NULL */\n'
     '\t\tret = rc;\n\t\tgoto err_free;\n\t}\n',
     'btrtl: return the RTL_SEC_PROJ read error, not NULL')

HID = 'drivers/platform/x86/intel/hid.c'
edit(HID, '#include <linux/acpi.h>\n#include <linux/dmi.h>\n',
     '#include <linux/acpi.h>\n#include <linux/cleanup.h>\n#include <linux/dmi.h>\n', 'intel-hid: cleanup.h')
edit(HID, '#include <linux/module.h>\n#include <linux/platform_device.h>\n',
     '#include <linux/module.h>\n#include <linux/mutex.h>\n#include <linux/platform_device.h>\n', 'intel-hid: mutex.h')
edit(HID, 'struct intel_hid_priv {\n\tstruct input_dev *input_dev;\n',
     'struct intel_hid_priv {\n\tstruct mutex mutex; /* Avoid notify_handler() racing with itself */\n\tstruct input_dev *input_dev;\n',
     'intel-hid: priv->mutex')
edit(HID, '\tstruct key_entry *ke;\n\tint err;\n\n\t/*\n\t * Some convertible have unreliable VGBS',
     '\tstruct key_entry *ke;\n\tint err;\n\n\tguard(mutex)(&priv->mutex);\n\n\t/*\n\t * Some convertible have unreliable VGBS',
     'intel-hid: notify_handler takes the mutex')
edit(HID, '\tdev_set_drvdata(&device->dev, priv);\n\n',
     '\tdev_set_drvdata(&device->dev, priv);\n\n\terr = devm_mutex_init(&device->dev, &priv->mutex);\n\tif (err)\n\t\treturn err;\n\n',
     'intel-hid: devm_mutex_init in probe')
