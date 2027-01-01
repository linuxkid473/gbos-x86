// SPDX-License-Identifier: GPL-2.0
/*
 * t2_s3_mod.c -- test helper for run_t2_s3_qemu.py, never shipped. It makes QEMU's PCIe switch look like the Thunderbolt
 * controller of a 2018 MacBook Air.
 *
 * QEMU cannot give its PCIe switch other PCI IDs, so they are changed in struct pci_dev once the drivers are bound: that is where the PCI
 * core looks up its suspend fixups. Same layout as the laptop: 8086:1578 upstream port, 8086:15ea downstream ports, 8086:15eb (the host
 * interface, NHI) behind downstream port 0. An NVMe controller stands in for the NHI: like the
 * thunderbolt driver, and unlike USB host drivers, its driver leaves the power state to the PCI core.
 *
 * In /sys/module/t2_s3_mod/parameters:
 *   lid	0 closes and 1 opens the lid of the test's ACPI table.
 *   nhi_kept	reads 1 if a runtime suspend would now leave the NHI powered. It runs the suspend fixups, as runtime suspend does.
 */
#include <linux/acpi.h>
#include <linux/kprobes.h>
#include <linux/module.h>
#include <linux/pci.h>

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

/*
 * QEMU resets the chipset for S3 and its BIOS does not switch the ACPI registers on again, as a real firmware does: they read as all ones and
 * the next S3 never begins. Do it in front of the kernel's first access to them after S3, which is this function.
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
	struct pci_dev *dev = NULL, *up;

	lpc = pci_get_domain_bus_and_slot(0, 0, PCI_DEVFN(0x1f, 0));
	if (!lpc)
		return -ENODEV;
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
	return register_kprobe(&first_access);
}

module_init(t2_s3_init);	/* no exit: it stays loaded until the test machine is off */
MODULE_DESCRIPTION("gbOS86 S3 test helper: Thunderbolt IDs for QEMU's PCIe switch");
MODULE_LICENSE("GPL");
