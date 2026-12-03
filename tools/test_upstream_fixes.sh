#!/bin/sh
# kernel/isa_emu_patch/upstream_fixes.py on the 6.18.21 anchors (btrtl NULL return, intel-hid notify mutex): applies,
# is idempotent, aborts unchanged on a missing anchor, and build_kernel.sh runs it.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/upfix.XXXXXX"); trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$T/src/drivers/bluetooth" "$T/src/drivers/platform/x86/intel"
printf '%s\n' '	if (!btrtl_dev->ic_info->fw_name) {' '		ret = -ENOMEM;' '		goto err_free;' '	}' '' \
  '	rc = btrtl_vendor_read_reg16(hdev, RTL_SEC_PROJ, reg_val);' '	if (rc < 0)' '		goto err_free;' '' \
  '	key_id = reg_val[0];' > "$T/src/drivers/bluetooth/btrtl.c"
printf '%s\n' '#include <linux/acpi.h>' '#include <linux/dmi.h>' '#include <linux/input.h>' '#include <linux/kernel.h>' \
  '#include <linux/module.h>' '#include <linux/platform_device.h>' '' 'struct intel_hid_priv {' '	struct input_dev *input_dev;' \
  '	struct input_dev *array;' '};' '' 'static void notify_handler(acpi_handle handle, u32 event, void *context)' '{' \
  '	struct key_entry *ke;' '	int err;' '' '	/*' '	 * Some convertible have unreliable VGBS return' '	 */' '}' '' \
  'static int intel_hid_probe(struct platform_device *device)' '{' '	priv = devm_kzalloc(&device->dev, sizeof(*priv), GFP_KERNEL);' \
  '	if (!priv)' '		return -ENOMEM;' '	dev_set_drvdata(&device->dev, priv);' '' '	/* See dual_accel_detect.h */' '}' \
  > "$T/src/drivers/platform/x86/intel/hid.c"
python3 "$ROOT/kernel/isa_emu_patch/upstream_fixes.py" "$T/src" > "$T/p1"
[ "$(grep -c '^applied' "$T/p1")" = 6 ] || fail "expected 6 edits: $(cat "$T/p1")"
B="$T/src/drivers/bluetooth/btrtl.c"; H="$T/src/drivers/platform/x86/intel/hid.c"
grep -A3 'RTL_SEC_PROJ' "$B" | grep -q 'ret = rc;' || fail "btrtl: ret must take the read error"
grep -q 'struct mutex mutex;' "$H" && grep -q 'guard(mutex)(&priv->mutex);' "$H" && grep -q 'devm_mutex_init(&device->dev, &priv->mutex)' "$H" \
  && grep -q '#include <linux/cleanup.h>' "$H" && grep -q '#include <linux/mutex.h>' "$H" || fail "intel-hid: mutex edits missing"
# the mutex is initialised before anything else in probe uses priv, right after drvdata
awk '/dev_set_drvdata/{d=NR} /devm_mutex_init/{m=NR} END{exit !(d && m==d+2)}' "$H" || fail "intel-hid: devm_mutex_init must follow dev_set_drvdata"
cp "$B" "$T/b1"; cp "$H" "$T/h1"
python3 "$ROOT/kernel/isa_emu_patch/upstream_fixes.py" "$T/src" > "$T/p2"
[ "$(grep -c '^already applied' "$T/p2")" = 6 ] && cmp -s "$B" "$T/b1" && cmp -s "$H" "$T/h1" || fail "second run must change nothing"
printf 'nothing here\n' > "$B"; cp "$B" "$T/b2"
if python3 "$ROOT/kernel/isa_emu_patch/upstream_fixes.py" "$T/src" > "$T/p3" 2>&1; then fail "missing anchor did not abort"; fi
cmp -s "$B" "$T/b2" || fail "an aborted run must leave the file unchanged"
grep -q 'upstream_fixes.py /build/src' "$ROOT/kernel/build_kernel.sh" || fail "build_kernel.sh does not apply upstream_fixes.py"
echo UPSTREAM_FIXES_TEST_PASS
