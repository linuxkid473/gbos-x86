//! A sparse image file, the things that can be copied into it, and its GPT partition table.

use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

pub const SECTOR: u64 = 512;
pub const MIB: u64 = 1 << 20;

pub const ESP: &str = "C12A7328-F81F-11D2-BA4B-00A0C93EC93B";
pub const BASIC_DATA: &str = "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7";
pub const LINUX: &str = "0FC63DAF-8483-4772-8E79-3D69D8477DE4";

/// The contents of a file to be written: a file on this computer, bytes, or pieces at offsets with zeros between.
#[derive(Clone)]
pub enum Source {
    File(PathBuf, u64),
    Bytes(Vec<u8>),
    Pieces(u64, Vec<(u64, Source)>),
}

impl Source {
    pub fn file(path: &Path) -> io::Result<Source> {
        Ok(Source::File(path.to_path_buf(), std::fs::metadata(path)?.len()))
    }

    pub fn len(&self) -> u64 {
        match self {
            Source::File(_, n) | Source::Pieces(n, _) => *n,
            Source::Bytes(b) => b.len() as u64,
        }
    }

    /// Calls `out(offset, chunk)` for everything that is not a gap.
    pub fn each_chunk(&self, base: u64, out: &mut dyn FnMut(u64, &[u8]) -> io::Result<()>) -> io::Result<()> {
        match self {
            Source::Bytes(b) => out(base, b),
            Source::File(path, len) => {
                let mut f = File::open(path)?;
                let mut buf = vec![0u8; 4 * MIB as usize];
                let mut done = 0;
                while done < *len {
                    let want = (*len - done).min(buf.len() as u64) as usize;
                    f.read_exact(&mut buf[..want])?;
                    out(base + done, &buf[..want])?;
                    done += want as u64;
                }
                Ok(())
            }
            Source::Pieces(_, pieces) => pieces.iter().try_for_each(|(at, s)| s.each_chunk(base + at, out)),
        }
    }
}

/// The image file. Zero blocks are not written, so they stay holes where the file system supports that.
pub struct Disk {
    file: File,
    pub size: u64,
}

impl Disk {
    pub fn create(path: &Path, size: u64) -> io::Result<Disk> {
        File::create(path)?;
        #[cfg(windows)]
        {
            // NTFS only leaves holes in files marked sparse; without this the image just takes its full size.
            let _ = std::process::Command::new("fsutil").args(["sparse", "setflag"]).arg(path).output();
        }
        let file = std::fs::OpenOptions::new().write(true).open(path)?;
        file.set_len(size)?;
        Ok(Disk { file, size })
    }

    pub fn write_at(&mut self, offset: u64, data: &[u8]) -> io::Result<()> {
        if offset + data.len() as u64 > self.size {
            return Err(io::Error::other("write past the end of the image"));
        }
        const BLOCK: usize = 64 * 1024;
        for (i, block) in data.chunks(BLOCK).enumerate() {
            if block.iter().any(|&b| b != 0) {
                self.file.seek(SeekFrom::Start(offset + (i * BLOCK) as u64))?;
                self.file.write_all(block)?;
            }
        }
        Ok(())
    }

    pub fn finish(self) -> io::Result<()> {
        self.file.sync_all()
    }
}

pub struct Partition {
    pub name: &'static str,
    pub kind: &'static str,
    pub first_sector: u64,
    pub sectors: u64,
}

/// A GUID string in the mixed-endian order GPT stores it in.
fn guid(text: &str) -> [u8; 16] {
    let hex: Vec<u8> = text.bytes().filter(u8::is_ascii_hexdigit).collect();
    let mut b = [0u8; 16];
    for i in 0..16 {
        b[i] = u8::from_str_radix(std::str::from_utf8(&hex[i * 2..i * 2 + 2]).unwrap(), 16).unwrap();
    }
    b[0..4].reverse();
    b[4..6].reverse();
    b[6..8].reverse();
    b
}

pub fn write_gpt(disk: &mut Disk, parts: &[Partition]) -> io::Result<()> {
    let last = disk.size / SECTOR - 1;
    let mut entries = vec![0u8; 128 * 128];
    for (i, p) in parts.iter().enumerate() {
        let e = &mut entries[i * 128..(i + 1) * 128];
        e[..16].copy_from_slice(&guid(p.kind));
        e[16..32].copy_from_slice(&super::random::<16>());
        e[32..40].copy_from_slice(&p.first_sector.to_le_bytes());
        e[40..48].copy_from_slice(&(p.first_sector + p.sectors - 1).to_le_bytes());
        for (j, c) in p.name.encode_utf16().take(36).enumerate() {
            e[56 + j * 2..58 + j * 2].copy_from_slice(&c.to_le_bytes());
        }
    }
    let disk_guid = super::random::<16>();
    let header = |here: u64, other: u64, entries_at: u64| {
        let mut h = [0u8; 92];
        h[..8].copy_from_slice(b"EFI PART");
        h[8..12].copy_from_slice(&0x0001_0000u32.to_le_bytes());
        h[12..16].copy_from_slice(&92u32.to_le_bytes());
        h[24..32].copy_from_slice(&here.to_le_bytes());
        h[32..40].copy_from_slice(&other.to_le_bytes());
        h[40..48].copy_from_slice(&34u64.to_le_bytes());
        h[48..56].copy_from_slice(&(last - 33).to_le_bytes());
        h[56..72].copy_from_slice(&disk_guid);
        h[72..80].copy_from_slice(&entries_at.to_le_bytes());
        h[80..84].copy_from_slice(&128u32.to_le_bytes());
        h[84..88].copy_from_slice(&128u32.to_le_bytes());
        h[88..92].copy_from_slice(&crc32fast::hash(&entries).to_le_bytes());
        let crc = crc32fast::hash(&h);
        h[16..20].copy_from_slice(&crc.to_le_bytes());
        h
    };
    // protective MBR: one partition of type EE over the whole disk
    let mut mbr = [0u8; 512];
    mbr[446..454].copy_from_slice(&[0, 0, 2, 0, 0xEE, 0xFF, 0xFF, 0xFF]);
    mbr[454..458].copy_from_slice(&1u32.to_le_bytes());
    mbr[458..462].copy_from_slice(&(last.min(u32::MAX as u64) as u32).to_le_bytes());
    mbr[510..512].copy_from_slice(&[0x55, 0xAA]);
    disk.write_at(0, &mbr)?;
    disk.write_at(SECTOR, &header(1, last, 2))?;
    disk.write_at(2 * SECTOR, &entries)?;
    disk.write_at((last - 32) * SECTOR, &entries)?;
    disk.write_at(last * SECTOR, &header(last, 1, last - 32))
}
