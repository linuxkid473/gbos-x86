// SPDX-License-Identifier: GPL-2.0
/*
 * t2_s3_mod.c -- test helper for run_t2_s3_qemu.py, never shipped. It makes QEMU's PCIe switch look like the Thunderbolt
 * controller of a 2018 MacBook Air, and gives the card below root port 1d.0 a reset line like the one of that laptop's Wi-Fi card.
 *
 * QEMU cannot give its PCIe switch other PCI IDs, so they are changed in struct pci_dev once the drivers are bound: that is where the PCI
 * core looks up its suspend fixups. Same layout as the laptop: 8086:1578 upstream port, 8086:15ea downstream ports, 8086:15eb (the host
 * interface, NHI) behind downstream port 0. An NVMe controller stands in for the NHI: like the
 * thunderbolt driver, and unlike USB host drivers, its driver leaves the power state to the PCI core.
 *
 * The reset line is an I/O port that only stores a byte. The _PS3 and _PS0 methods of the test's ACPI table write it. While it is 1, the
 * card's config space reads as all ones, as with a card held in reset.
 *
 * In /sys/module/t2_s3_mod/parameters:
 *   lid	0 closes and 1 opens the lid of the test's ACPI table.
 *   nhi_kept	reads 1 if a runtime suspend would now leave the NHI powered. It runs the suspend fixups, as runtime suspend does.
 *   wifi_lost	writing 1 leaves the card with the driver brcmfmac, but without driver data: what that driver is left with when it cannot
 *		start its card again after a sleep.
 *   noirq_ms	how long one more device takes to go off in the last phase, where no device interrupts come any more.
 *   late_event	1: a wakeup event comes in that phase, like the one of Android's once-a-minute timer.
 *   alarm_ms	starts a wake alarm (CLOCK_BOOTTIME_ALARM) that is due after so many ms and is a wakeup event as well. 0 stops it.
 */
#include <linux/acpi.h>
#include <linux/alarmtimer.h>
#include <linux/delay.h>
#include <linux/io.h>
#include <linux/kprobes.h>
#include <linux/module.h>
#include <linux/pci.h>
#include <linux/platform_device.h>
#include <linux/pm_wakeup.h>

static bool lid = true;

static int lid_set(const char *val, const struct kernel_param *kp)
{
	int ret = param_set_bool(val, kp);

	if (ret)
		return ret;
	return ACPI_FAILURE(acpi_execute_simple_method(NULL, "\\_SB.LID0.SLID", lid)) ? -EIO : 0;
}

static const struct kernel_param_ops lid_ops = { .set = lid_set, .get = param_get_bool };
module_param_cb(lid, &lid_ops, &lid, 0644);

static struct pci_dev *nhi;

static int nhi_kept_get(char *buf, const struct kernel_param *kp)
{
	bool kept;

	nhi->state_saved = false;
	pci_fixup_device(pci_fixup_suspend, nhi);
	kept = nhi->state_saved;
	nhi->state_saved = false;
	return sysfs_emit(buf, "%d\n", kept);
}

static const struct kernel_param_ops nhi_kept_ops = { .get = nhi_kept_get };
module_param_cb(nhi_kept, &nhi_kept_ops, NULL, 0444);

static struct pci_dev *card;

static int wifi_lost_set(const char *val, const struct kernel_param *kp)
{
	struct device_driver *drv = driver_find("brcmfmac", &pci_bus_type);
	int ret;

	if (!drv)
		return -ENODEV;
	device_release_driver(&card->dev);
	device_lock(&card->dev);
	card->driver = to_pci_driver(drv);
	card->dev.driver = drv;
	ret = device_bind_driver(&card->dev);
	device_unlock(&card->dev);
	return ret;
}

static const struct kernel_param_ops wifi_lost_ops = { .set = wifi_lost_set };
module_param_cb(wifi_lost, &wifi_lost_ops, NULL, 0200);

static struct platform_device *last;
static struct alarm alarm;
static unsigned int noirq_ms;
static bool late_event;
module_param(noirq_ms, uint, 0644);
module_param(late_event, bool, 0644);

static int last_suspend_noirq(struct device *dev)
{
	if (late_event)
		pm_wakeup_event(dev, noirq_ms + 500);	/* still unhandled when the kernel looks for the last time */
	msleep(noirq_ms);
	return 0;
}

static const struct dev_pm_ops last_pm = { NOIRQ_SYSTEM_SLEEP_PM_OPS(last_suspend_noirq, NULL) };
static struct platform_driver last_driver = { .driver = { .name = "t2_s3_last", .pm = &last_pm } };

static void alarm_due(struct alarm *a, ktime_t now)
{
	pm_wakeup_event(&last->dev, 500);
}

static int alarm_ms_set(const char *val, const struct kernel_param *kp)
{
	unsigned int ms;
	int ret = kstrtouint(val, 0, &ms);

	if (ret)
		return ret;
	alarm_cancel(&alarm);
	if (ms)
		alarm_start_relative(&alarm, ms_to_ktime(ms));
	return 0;
}

static const struct kernel_param_ops alarm_ms_ops = { .set = alarm_ms_set };
module_param_cb(alarm_ms, &alarm_ms_ops, NULL, 0200);

#define RESET_LINE 0xb3		/* APMS, a storage byte of the ICH9 */
static struct pci_ops *card_ops, gated_ops;

static int gated_read(struct pci_bus *bus, unsigned int devfn, int where, int size, u32 *val)
{
	if (!inb(RESET_LINE))
		return card_ops->read(bus, devfn, where, size, val);
	*val = ~0;
	return PCIBIOS_DEVICE_NOT_FOUND;
}

static int gated_write(struct pci_bus *bus, unsigned int devfn, int where, int size, u32 val)
{
	return inb(RESET_LINE) ? PCIBIOS_DEVICE_NOT_FOUND : card_ops->write(bus, devfn, where, size, val);
}

/*
 * QEMU resets the chipset for S3 and its BIOS does not switch the ACPI registers on again, as a real firmware does: they read as all ones and
 * the next S3 never begins. Do it in front of the kernel's first access to them after S3, which is this function. After S3 the laptop's card
 * answers again although _PS0 does not release the reset line, so release it here as well. Without S3 nothing of this happens.
 */
static struct pci_dev *lpc;
static u32 pmbase, acpi_cntl;

static int acpi_registers_on(struct kprobe *p, struct pt_regs *regs)
{
	u32 now;

	pci_read_config_dword(lpc, 0x40, &now);
	if (now != pmbase) {
		pci_write_config_dword(lpc, 0x40, pmbase);
		pci_write_config_dword(lpc, 0x44, acpi_cntl);
		outb(0, RESET_LINE);
	}
	return 0;
}

static struct kprobe first_access = { .symbol_name = "acpi_write_bit_register", .pre_handler = acpi_registers_on };

static void set_id(struct pci_dev *dev, u16 device)
{
	pci_info(dev, "t2_s3_mod: %04x:%04x is now 8086:%04x, ACPI %s\n", dev->vendor, dev->device, device,
		 ACPI_HANDLE(&dev->dev) ? acpi_dev_name(ACPI_COMPANION(&dev->dev)) : "none");
	dev->vendor = PCI_VENDOR_ID_INTEL;
	dev->device = device;
}

/* The kernel lets the ports of a real Thunderbolt controller go to D3 (pci_bridge_d3_possible()); QEMU's need the same flags. */
static int allow_d3(struct pci_dev *dev, void *unused)
{
	if (pci_is_bridge(dev)) {
		dev->is_thunderbolt = 1;
		pci_walk_bus(dev->subordinate, allow_d3, NULL);
	}
	dev->d3cold_allowed = true;
	device_set_wakeup_enable(&dev->dev, false);	/* a wake source without PME from D3cold keeps the port above in D0 */
	pci_d3cold_disable(dev);
	pci_d3cold_enable(dev);		/* recomputes whether the port above may go to D3 */
	return 0;
}

static int __init t2_s3_init(void)
{
	struct pci_dev *dev = NULL, *up, *port = pci_get_domain_bus_and_slot(0, 0, PCI_DEVFN(0x1d, 0));
	int ret;

	lpc = pci_get_domain_bus_and_slot(0, 0, PCI_DEVFN(0x1f, 0));
	if (!lpc || !port || !port->subordinate)
		return -ENODEV;
	card = pci_get_slot(port->subordinate, 0);
	if (!card)
		return -ENODEV;
	outb(0, RESET_LINE);
	gated_ops = *port->subordinate->ops;
	gated_ops.read = gated_read;
	gated_ops.write = gated_write;
	card_ops = pci_bus_set_ops(port->subordinate, &gated_ops);
	pci_read_config_dword(lpc, 0x40, &pmbase);
	pci_read_config_dword(lpc, 0x44, &acpi_cntl);

	for_each_pci_dev(dev) {
		up = pci_upstream_bridge(dev);
		if (pci_pcie_type(dev) == PCI_EXP_TYPE_UPSTREAM)
			set_id(dev, 0x1578);
		else if (pci_pcie_type(dev) == PCI_EXP_TYPE_DOWNSTREAM)
			set_id(dev, 0x15ea);
		else if (up && pci_pcie_type(up) == PCI_EXP_TYPE_DOWNSTREAM && !PCI_SLOT(up->devfn)) {
			set_id(dev, 0x15eb);
			nhi = pci_dev_get(dev);
		}
	}
	if (!nhi)
		return -ENODEV;
	for_each_pci_dev(dev)
		if (pci_pcie_type(dev) == PCI_EXP_TYPE_UPSTREAM)
			allow_d3(dev, NULL);
	for_each_pci_dev(dev)
		if (pci_is_bridge(dev))
			pci_info(dev, "t2_s3_mod: bridge_d3=%d\n", dev->bridge_d3);
	ret = register_kprobe(&first_access);
	if (ret)
		return ret;
	last = platform_create_bundle(&last_driver, NULL, NULL, 0, NULL, 0);
	if (IS_ERR(last)) {
		unregister_kprobe(&first_access);
		return PTR_ERR(last);
	}
	device_init_wakeup(&last->dev, true);
	alarm_init(&alarm, ALARM_BOOTTIME, alarm_due);
	return 0;
}

module_init(t2_s3_init);	/* no exit: it stays loaded until the test machine is off */
MODULE_DESCRIPTION("gbOS86 S3 test helper: Thunderbolt IDs for QEMU's PCIe switch");
MODULE_LICENSE("GPL");
