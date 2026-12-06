// SPDX-License-Identifier: GPL-2.0
/*
 * gbos-volkeys: the volume keys of a keyboard on their own input device.
 *
 * The Dell Latitude 7320 Detachable's EC sends its side volume buttons as i8042 scan codes, so they arrive on
 * "AT Translated Set 2 keyboard", the same device as the keyboard cover. Google's DesktopInputDeviceController
 * (desktop-services.jar) disables every internal full keyboard in the TABLET device state, and with it the volume
 * buttons, exactly when they are the only buttons left (HANDOFF.md 2026-12-02).
 *
 * This module attaches an input filter to the keyboard(s) named by "match": KEY_VOLUMEDOWN, KEY_VOLUMEUP and KEY_MUTE
 * are taken off that device (no handler sees them there) and sent again on "gbOS86 volume buttons", a device with
 * only those keys. Android classes it as a non-alphabetic internal keyboard, which the controller leaves enabled, and
 * which never counts as a hardware keyboard for the on-screen keyboard. With the cover attached, each press still
 * arrives once.
 *
 * Taps: the EC reports every click as a key held ~488 ms (make, then break or typematic after its repeat delay), and
 * Android's own key repeat starts after 400 ms, so each click moved the volume two steps (laptop, update 48). With
 * tap=1 (default) a press is sent as an instant press+release, the source's release is dropped, and while the key is
 * held every repeat_every-th source repeat (value 2, ~49 ms apart on the EC) is sent as another tap. Android never sees
 * a held key, so it never adds repeats of its own.
 *
 * The filter runs under the source device's event lock with interrupts off; the events are queued and sent from a
 * work item, so two input devices' event locks are never nested.
 */
#include <linux/input.h>
#include <linux/kfifo.h>
#include <linux/module.h>
#include <linux/slab.h>
#include <linux/spinlock.h>
#include <linux/string.h>
#include <linux/workqueue.h>

#define VK_NAME "gbOS86 volume buttons"

static char *match = "AT Translated Set 2 keyboard";
module_param(match, charp, 0444);
MODULE_PARM_DESC(match, "name of the input device whose volume keys are moved (exact match)");

static bool tap = true;
module_param(tap, bool, 0644);
MODULE_PARM_DESC(tap, "send presses as instant taps (default on); off = pass press, repeat and release through");

static unsigned int repeat_every = 3;
module_param(repeat_every, uint, 0644);
MODULE_PARM_DESC(repeat_every, "with tap: one tap per this many source repeats while a key is held (0 = none)");

static const unsigned int vk_keys[] = { KEY_MUTE, KEY_VOLUMEDOWN, KEY_VOLUMEUP };
static unsigned int vk_repeats[ARRAY_SIZE(vk_keys)]; /* source repeats since the press, per key */

static struct input_dev *vk_dev;
static DEFINE_SPINLOCK(vk_lock);
static DECLARE_KFIFO(vk_fifo, u32, 64); /* (code << 8) | value */

static void vk_work_fn(struct work_struct *work)
{
	u32 ev;

	while (kfifo_out_spinlocked(&vk_fifo, &ev, 1, &vk_lock)) {
		input_event(vk_dev, EV_KEY, ev >> 8, ev & 0xff);
		input_sync(vk_dev);
	}
}
static DECLARE_WORK(vk_work, vk_work_fn);

static int vk_index(unsigned int code)
{
	unsigned int i;

	for (i = 0; i < ARRAY_SIZE(vk_keys); i++)
		if (vk_keys[i] == code)
			return i;
	return -1;
}

static void vk_queue(unsigned int code, int value)
{
	u32 ev = (code << 8) | value;

	if (kfifo_in_spinlocked(&vk_fifo, &ev, 1, &vk_lock))
		schedule_work(&vk_work);
}

/* Runs under the source device's event lock: one source event at a time per device (vk_repeats is per key). */
static bool vk_filter(struct input_handle *handle, unsigned int type, unsigned int code, int value)
{
	int i;

	if (type != EV_KEY || value < 0 || value > 2)
		return false;
	i = vk_index(code);
	if (i < 0)
		return false;
	if (!tap) {
		vk_queue(code, value);
	} else if (value == 1) {
		vk_repeats[i] = 0;
		vk_queue(code, 1);
		vk_queue(code, 0);
	} else if (value == 2 && repeat_every && ++vk_repeats[i] % repeat_every == 0) {
		vk_queue(code, 1);
		vk_queue(code, 0);
	}
	return true; /* never delivered on the keyboard itself */
}

static bool vk_match(struct input_handler *handler, struct input_dev *dev)
{
	return dev != vk_dev && dev->name && !strcmp(dev->name, match) &&
	       test_bit(EV_KEY, dev->evbit) &&
	       (test_bit(KEY_VOLUMEUP, dev->keybit) || test_bit(KEY_VOLUMEDOWN, dev->keybit));
}

static int vk_connect(struct input_handler *handler, struct input_dev *dev, const struct input_device_id *id)
{
	struct input_handle *handle;
	int error;

	handle = kzalloc(sizeof(*handle), GFP_KERNEL);
	if (!handle)
		return -ENOMEM;
	handle->dev = dev;
	handle->handler = handler;
	handle->name = "gbos-volkeys";
	error = input_register_handle(handle);
	if (error)
		goto err_free;
	error = input_open_device(handle);
	if (error)
		goto err_unregister;
	dev_info(&dev->dev, "gbos-volkeys: volume keys of \"%s\" move to \"" VK_NAME "\"\n", dev->name);
	return 0;

err_unregister:
	input_unregister_handle(handle);
err_free:
	kfree(handle);
	return error;
}

static void vk_disconnect(struct input_handle *handle)
{
	input_close_device(handle);
	input_unregister_handle(handle);
	kfree(handle);
}

static const struct input_device_id vk_ids[] = {
	{ .flags = INPUT_DEVICE_ID_MATCH_EVBIT, .evbit = { BIT_MASK(EV_KEY) } },
	{ },
};

static struct input_handler vk_handler = {
	.filter = vk_filter,
	.match = vk_match,
	.connect = vk_connect,
	.disconnect = vk_disconnect,
	.name = "gbos-volkeys",
	.id_table = vk_ids,
};

static int __init vk_init(void)
{
	unsigned int i;
	int error;

	INIT_KFIFO(vk_fifo);
	vk_dev = input_allocate_device();
	if (!vk_dev)
		return -ENOMEM;
	vk_dev->name = VK_NAME;
	vk_dev->phys = "gbos-volkeys/input0";
	vk_dev->id.bustype = BUS_HOST;
	__set_bit(EV_KEY, vk_dev->evbit);
	for (i = 0; i < ARRAY_SIZE(vk_keys); i++)
		__set_bit(vk_keys[i], vk_dev->keybit);
	error = input_register_device(vk_dev);
	if (error) {
		input_free_device(vk_dev);
		return error;
	}
	error = input_register_handler(&vk_handler);
	if (error) {
		input_unregister_device(vk_dev);
		return error;
	}
	return 0;
}

static void __exit vk_exit(void)
{
	input_unregister_handler(&vk_handler); /* no new events after this */
	cancel_work_sync(&vk_work);
	input_unregister_device(vk_dev);
}

module_init(vk_init);
module_exit(vk_exit);
MODULE_DESCRIPTION("gbOS86: volume keys of a keyboard on their own input device");
MODULE_LICENSE("GPL");
