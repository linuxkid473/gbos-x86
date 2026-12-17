#!/bin/sh
# Build a GRUB standalone bootloader and an ACPI override initrd for the
# HONOR MagicBook 14 2026 (BCC-N).
# Requires: grub-mkstandalone (Debian/Ubuntu: grub-efi-amd64-bin; Fedora: grub2-tools-efi), cpio
# Output: bootx64.efi and acpi_override.cpio in this directory.
set -eu
cd "$(dirname "$0")"

command -v grub-mkstandalone >/dev/null 2>&1 || {
  echo "missing grub-mkstandalone (Debian/Ubuntu: apt install grub-efi-amd64-bin; Fedora: dnf install grub2-tools-efi)" >&2
  exit 1
}
command -v cpio >/dev/null 2>&1 || { echo "missing cpio" >&2; exit 1; }
[ -s SSDT29.aml ] || { echo "missing SSDT29.aml" >&2; exit 1; }

W=$(mktemp -d "${TMPDIR:-/tmp}/magicbook14-bootfix.XXXXXX")
trap 'rm -rf "$W"' EXIT HUP INT TERM

# The kernel's ACPI override looks for kernel/firmware/acpi/*.aml in the initrd
mkdir -p "$W/acpi/kernel/firmware/acpi"
cp SSDT29.aml "$W/acpi/kernel/firmware/acpi/SSDT29.aml"
( cd "$W/acpi" && find . | cpio -o -H newc ) > acpi_override.cpio

grub-mkstandalone -O x86_64-efi -o bootx64.efi \
  --modules="part_gpt fat linux normal chain search search_fs_file configfile" \
  --locales="" --themes="" --fonts="" \
  "boot/grub/grub.cfg=grub.cfg"

ls -l bootx64.efi acpi_override.cpio
