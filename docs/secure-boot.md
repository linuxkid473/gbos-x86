# Secure Boot and the touch menu

**Status:** on since 2027-01-01 (`usb/secureboot/gbos86.cer`). Tested in a virtual machine (OVMF with Microsoft's keys), not on a laptop.

## Signing (maintainer)

1. `sh tools/secureboot_sign.sh` in a terminal. It makes the key in `~/.gbos86-signing/secureboot/` (you choose the passphrase),
   signs `usb/out/BOOTX64.EFI` and writes `usb/secureboot/gbos86.cer`.
2. Commit both. Images built from then on (USB maker and `./build.sh`) start this way:
   shim (signed by Microsoft) → GRUB (signed by Debian) → our kernel (signed by us) with the touch menu.
3. Sign again after every new kernel. Keep the key and passphrase: a new key means every user enrols again.

## First start with Secure Boot on (users)

The first time, the laptop says `bad shim signature` and opens a blue screen. Press a key within 10 seconds, then:
**Enroll key from disk** → `GBOS_EFI` or `EFI` → `gbos86.cer` → **Continue** → **Yes** → **Reboot**.
A missed blue screen can be opened again from the entry *Set up Secure Boot*.

## Installed systems

A clean install from a Secure Boot stick puts the same chain on the internal disk (without `menu.cpio`: the installed
system uses the startup script in its kernel). A stick update adds or refreshes it on an install with its own EFI
partition. System updates replace only `EFI/gbos/vmlinuz.efi`, and refuse an unsigned kernel, so **every released kernel
must be signed** once a key exists. The same key enrolment covers the stick and the installed system.

## What it does not do

It lets gbOS86 start with Secure Boot on. It does not make the system verified: the startup overlay (`menu.cpio`), the scripts
on the gbOS86 volume and Android itself are not checked. A computer that has enrolled the key will start the gbOS86 kernel, which
runs whatever is on that volume, so anyone who can write to a gbOS86 stick or disk can run their own code with Secure Boot on.

## Limits

- **Dual-boot installs still need Secure Boot off.** The EFI partition is shared with the other system; the installer says so.
- On a Secure Boot stick the kernel is `EFI/gbos/vmlinuz.efi`, not `EFI/BOOT/BOOTX64.EFI` (that is shim).

## The touch menu

`boot-menu/` (build: `sh boot-menu/build.sh`, result `usb/secureboot/gbos-menu`). It works by touch, arrows and Enter, or the
number keys; the text menu is printed underneath first, so the screen reader still speaks it. It reaches a laptop through
`menu.cpio` in the chain above, or built into the next kernel (`usb/make_initramfs.py` includes it). Whether a particular
touchscreen responds that early depends on its driver being built into the kernel; this has not been tried on real panels.
