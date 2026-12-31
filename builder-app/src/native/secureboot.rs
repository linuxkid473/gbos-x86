//! The EFI partition for Secure Boot, as tools/secureboot_esp.py lays it out: shim (signed by Microsoft) starts GRUB
//! (signed by Debian), which starts our kernel (signed with the gbOS86 key) with the touch menu's startup overlay.

use super::{debian_file, debian_index, disk::Source, fat32::Node, file, subdir, Result, Tree};
use std::fs;
use std::path::Path;

/// A newc cpio archive, which the kernel unpacks over its built-in one.
fn cpio(files: &[(&str, u32, &[u8])]) -> Vec<u8> {
    let mut out = Vec::new();
    for (ino, (name, mode, data)) in files.iter().chain(&[("TRAILER!!!", 0, &[][..])]).enumerate() {
        out.extend(b"070701");
        for v in [ino as u32 + 1, *mode, 0, 0, 1, 0, data.len() as u32, 0, 0, 0, 0, name.len() as u32 + 1, 0] {
            out.extend(format!("{v:08X}").bytes());
        }
        out.extend(name.bytes());
        out.push(0);
        out.resize(out.len().next_multiple_of(4), 0);
        out.extend(*data);
        out.resize(out.len().next_multiple_of(4), 0);
    }
    out
}

/// Whether a PE file carries a signature (its certificate table is not empty).
fn signed(image: &[u8]) -> bool {
    let word = |at: usize| image.get(at..at + 4).map(|b| u32::from_le_bytes(b.try_into().unwrap()));
    word(0x3c).and_then(|pe| word(pe as usize + 24 + 112 + 4 * 8 + 4)).is_some_and(|size| size > 0)
}

pub fn add(efi: &mut Tree, repo: &Path, work: &Path) -> Result<()> {
    let read = |path: &str| fs::read(repo.join(path)).map_err(|e| format!("{path}: {e}"));
    let kernel = read("usb/out/BOOTX64.EFI")?;
    if !signed(&kernel) {
        return Err("usb/out/BOOTX64.EFI is not signed, though there is a Secure Boot certificate".into());
    }
    println!("   Secure Boot: Debian's signed loaders");
    let index = debian_index()?;
    let loader = |package: &str, suffix: &str| debian_file(&index, work, package, suffix).map(file);
    let shim = loader("shim-signed", "shimx64.efi.signed")?;
    let grub = loader("grub-efi-amd64-signed", "x86_64-efi-signed/grubx64.efi.signed")?;
    let key_tool = loader("shim-helpers-amd64-signed", "mmx64.efi.signed")?;
    let boot = subdir(efi, "EFI/BOOT");
    boot.insert("BOOTX64.EFI".into(), shim);
    boot.insert("grubx64.efi".into(), grub);
    boot.insert("mmx64.efi".into(), key_tool);
    let (menu, init) = (read("usb/secureboot/gbos-menu")?, read("usb/stage0_init.sh")?);
    let ours = subdir(efi, "EFI/gbos");
    ours.insert("vmlinuz.efi".into(), Node::File(Source::Bytes(kernel)));
    ours.insert("menu.cpio".into(), file(cpio(&[("bin", 0o40755, &[]), ("bin/gbos-menu", 0o100755, &menu), ("init", 0o100755, &init)])));
    // GRUB's signed build looks for its settings here
    subdir(efi, "EFI/debian").insert("grub.cfg".into(), file(read("usb/secureboot/grub.cfg")?));
    efi.insert("gbos86.cer".into(), file(read("usb/secureboot/gbos86.cer")?));
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cpio_entries_are_aligned_and_end_with_the_trailer() {
        let a = cpio(&[("init", 0o100755, b"#!/bin/sh\n")]);
        assert!(a.starts_with(b"070701") && a.len() % 4 == 0);
        assert!(a.windows(10).any(|w| w == b"TRAILER!!!"));
        assert!(!signed(b"MZ"));
    }
}
