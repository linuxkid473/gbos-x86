# HONOR MagicBook 14 2026 (BCC-N) touchpad and keyboard fix

Applies to: HONOR MagicBook 14 2026 (BCC-N, DMI version M1070), Intel Core Ultra X7 358H (Panther Lake), BIOS 1.04.
This page documents how to get the **ELAN9048 touchpad** and the **keyboard** working on gbOS86 for this laptop; the fingerprint sensor (Goodix 27c6:6f94) is covered by a separate PR.

## Symptoms

- The touchpad does not work at all; `hwdetect.txt` lists no `Touchpad` input device.
- Early boot logs (`stage0-dmesg.txt`) show an ACPI table load failure:

```
ACPI Error: AE_AML_INTERNAL, While resolving operands for [Index]
ACPI Error: Aborting method \_SB.GINF due to previous error
ACPI Error: AE_AML_INTERNAL, (SSDT:I2C_DEVT) while loading table
```

- The keyboard is unresponsive (or keys misbehave) in the stage0 menu / Android.

## Root cause

1. **Touchpad**: the OEM SSDT29 (OEM ID `HONOR`, table ID `I2C_DEVT`, rev `0x1000`) executes a module-level statement while the table is being loaded (`GNUM()` inside `Device (LNFC)`) that depends on data not yet initialised. ACPICA aborts the whole table, so the ELAN9048 behind `\_SB.PC00.I2C0.TPD0` (I2C HID, address `0x10`) is never enumerated.
2. **Keyboard**: needs the kernel parameter `i8042.dumbkbd=1` (key repeat / response delay / dead keys).

The fixed SSDT29 (`SSDT29.aml`, from [bexino/magicbook14_fixed](https://github.com/bexino/magicbook14_fixed), Apache-2.0) makes two changes:

- moves the module-level `CreateWordField`/`INT1 = GNUM(...)` from `Device (LNFC)` into its `_INI` method;
- changes `TPTD[0]` from `0x00` to `0x03` so the ELAN9048 is identified correctly.

## gbOS86 kernel constraints

The gbOS86 kernel is a single EFI stub `BOOTX64.EFI` with the initramfs built in. The embedded config (read with `tools/extract_ikconfig.py usb/out/BOOTX64.EFI`) shows:

- `CONFIG_ACPI_TABLE_UPGRADE=y` — ACPI override tables are supported;
- `CONFIG_CMDLINE_BOOL=y` with `CONFIG_CMDLINE_OVERRIDE` unset — arguments passed by the bootloader are **appended** to the built-in cmdline, so `i8042.dumbkbd=1` works;
- `CONFIG_ACPI_TABLE_OVERRIDE_VIA_BUILTIN_INITRD` is not enabled — the override table can only be supplied through an **external initrd** (at `kernel/firmware/acpi/SSDT29.aml`).

So a bootloader that can pass an initrd is needed: replace `EFI/BOOT/BOOTX64.EFI` on the stick's EFI partition with a GRUB standalone, rename the original kernel to `GBOSKRN.EFI`, and let GRUB pass `i8042.dumbkbd=1` and load `acpi_override.cpio`.

## Steps

### 1. Build the boot files

Requires `grub-mkstandalone` (Debian/Ubuntu: `grub-efi-amd64-bin`; Fedora: `grub2-tools-efi`) and `cpio`:

```sh
sh docs/honor-magicbook14-2026/build-bootfix.sh
# produces docs/honor-magicbook14-2026/bootx64.efi and acpi_override.cpio
```

`grub.cfg` has three entries: the default one (5 s timeout, `i8042.dumbkbd=1` + initrd), a verbose-log variant, and a chainload entry for the original kernel (no fix).

### 2. Write them to the stick's EFI partition

On partition 1 of the stick (256 MB FAT, label `GBOS_EFI`):

- save the original `EFI/BOOT/BOOTX64.EFI` as `EFI/BOOT/GBOSKRN.EFI` (**do not overwrite the original kernel**);
- copy `bootx64.efi` to `EFI/BOOT/BOOTX64.EFI`;
- copy `acpi_override.cpio` to `EFI/BOOT/acpi_override.cpio`.

With mtools (`-i /dev/sdX1` for a mounted partition, or `@@offset` for an image file):

```sh
mcopy -n -i /dev/sdX1 ::/EFI/BOOT/BOOTX64.EFI GBOSKRN.EFI
mcopy -o -i /dev/sdX1 bootx64.efi ::/EFI/BOOT/BOOTX64.EFI
mcopy -o -i /dev/sdX1 acpi_override.cpio ::/EFI/BOOT/acpi_override.cpio
```

> Do not only touch `GBOS/EFI/BOOT/`: the firmware boots `EFI/BOOT/BOOTX64.EFI` on the EFI partition.
> Nothing on the GBOSSYS partition (`hook.sh`, `gbos_fp`, etc.) needs to change.

### 3. Reboot and verify

After rebooting, GRUB enters the fix entry after 5 s and the usual gbOS86 menu appears (press `1`+Enter or wait 15 s). Verification points (all confirmed on the laptop in boot-2/boot-3):

- `gbos/logs/boot-N/hw.txt` cmdline ends with `BOOT_IMAGE=/EFI/BOOT/GBOSKRN.EFI i8042.dumbkbd=1`;
- `gbos/logs/boot-N/stage0-dmesg.txt` contains `ACPI: Table Upgrade: override [SSDT- HONOR-I2C_DEVT]`;
- `gbos/logs/boot-N/hwdetect.txt` contains `N: Name="CST3340:00 36B6:C001 Touchpad"`, and `kmsg.log` contains `input: CST3340:00 36B6:C001 Touchpad as ...` (driver `i2c_hid_acpi`).

## Note: system updates overwrite GRUB

When `usb/sysupdate.sh` installs an update that carries a kernel (the `k` line of the manifest), it writes the new kernel to `EFI/BOOT/BOOTX64.EFI` on the EFI partition (`su_kernel_put`; kernel location prefers `EFI/gbos86/BOOTX64.EFI`, otherwise `EFI/BOOT/BOOTX64.EFI` on our `GBOS_EFI` partition). That **overwrites the GRUB wrapper**.

After such an update, redo step 2 and save the **new** kernel as `GBOSKRN.EFI` (not the old one); otherwise GRUB keeps booting the old kernel. Alternatively put GRUB at `EFI/gbos86/BOOTX64.EFI` and the new kernel at `EFI/BOOT/BOOTX64.EFI` so the updater's probe hits `EFI/gbos86` first (adjust the paths in `grub.cfg` accordingly).

## Files

| File | Description |
|------|-------------|
| `SSDT29.aml` | Fixed ACPI table (OEM `HONOR` / `I2C_DEVT` / rev `0x2000`), from bexino/magicbook14_fixed (Apache-2.0) |
| `grub.cfg` | GRUB standalone built-in menu |
| `build-bootfix.sh` | Builds `bootx64.efi` and `acpi_override.cpio` |

## References

- bexino/magicbook14_fixed (touchpad/keyboard/fingerprint fixes, Apache-2.0)
- Linux ACPI table override: `drivers/acpi/tables.c` `acpi_table_upgrade()`, tables go under `kernel/firmware/acpi/` in the initrd
