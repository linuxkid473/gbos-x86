//! Google's side: the logical partitions inside the recovery disk image, and the `super` image made from them.
//! The layout of `super` must match usb/make_super.py byte for byte: the laptop's updater rebuilds it.

use super::disk::{Source, SECTOR};
use super::fetch::{hex, Meter};
use sha2::{Digest, Sha256};
use std::fs::{self, File};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::Path;

pub const PARTS: [&str; 6] = ["system_a", "vendor_a", "product_a", "system_ext_a", "system_dlkm_a", "vendor_dlkm_a"];

/// A stream that can only be read onwards.
struct Forward<R> {
    inner: R,
    at: u64,
}

impl<R: Read> Forward<R> {
    fn skip_to(&mut self, offset: u64) -> io::Result<()> {
        let n = offset.checked_sub(self.at).ok_or_else(|| io::Error::other("disk image layout is not in the expected order"))?;
        if io::copy(&mut (&mut self.inner).take(n), &mut io::sink())? != n {
            return Err(io::Error::other("disk image ended early"));
        }
        self.at = offset;
        Ok(())
    }
    fn bytes(&mut self, offset: u64, n: usize) -> io::Result<Vec<u8>> {
        self.skip_to(offset)?;
        let mut out = vec![0; n];
        self.inner.read_exact(&mut out)?;
        self.at += n as u64;
        Ok(out)
    }
}

fn u32_at(b: &[u8], at: usize) -> u32 {
    u32::from_le_bytes(b[at..at + 4].try_into().unwrap())
}
fn u64_at(b: &[u8], at: usize) -> u64 {
    u64::from_le_bytes(b[at..at + 8].try_into().unwrap())
}

/// One run of a partition: where it is on the disk, where it goes in the partition's file, how long.
struct Run {
    disk: u64,
    part: usize,
    at: u64,
    len: u64,
}

fn super_start<R: Read>(f: &mut Forward<R>) -> io::Result<u64> {
    let header = f.bytes(SECTOR, 92)?;
    if &header[..8] != b"EFI PART" {
        return Err(io::Error::other("no partition table in Google's disk image"));
    }
    let (lba, count, size) = (u64_at(&header, 72), u32_at(&header, 80) as usize, u32_at(&header, 84) as usize);
    let table = f.bytes(lba * SECTOR, count * size)?;
    for e in table.chunks(size) {
        let name: Vec<u16> = e[56..128].chunks(2).map(|c| u16::from_le_bytes([c[0], c[1]])).take_while(|&c| c != 0).collect();
        let name = String::from_utf16_lossy(&name);
        if name == "super" || name == "super_a" {
            return Ok(u64_at(e, 32) * SECTOR);
        }
    }
    Err(io::Error::other("no super partition in Google's disk image"))
}

/// The runs and sizes of `PARTS`, from liblp's metadata at the start of super.
fn metadata<R: Read>(f: &mut Forward<R>, base: u64) -> io::Result<(Vec<Run>, Vec<u64>)> {
    let geometry = f.bytes(base + 4096, 4096)?;
    if u32_at(&geometry, 0) != 0x616C_4467 {
        return Err(io::Error::other("bad super geometry"));
    }
    let meta_max = u32_at(&geometry, 40) as usize;
    let head = f.bytes(base + 3 * 4096, meta_max)?;
    if u32_at(&head, 0) != 0x414C_5030 {
        return Err(io::Error::other("bad super metadata"));
    }
    let header_size = u32_at(&head, 8) as usize;
    let tables = &head[header_size..header_size + u32_at(&head, 44) as usize];
    let desc: Vec<usize> = (0..12).map(|i| u32_at(&head, 80 + i * 4) as usize).collect();
    let (p_off, p_n, p_size, e_off, e_size) = (desc[0], desc[1], desc[2], desc[3], desc[5]);
    let mut runs = Vec::new();
    let mut sizes = vec![0; PARTS.len()];
    let mut found = vec![false; PARTS.len()];
    for i in 0..p_n {
        let entry = &tables[p_off + i * p_size..p_off + (i + 1) * p_size];
        let name = String::from_utf8_lossy(entry[..36].split(|&b| b == 0).next().unwrap_or_default()).into_owned();
        let Some(part) = PARTS.iter().position(|p| *p == name) else { continue };
        found[part] = true;
        let (first, num) = (u32_at(entry, 40) as usize, u32_at(entry, 44) as usize);
        for x in first..first + num {
            let e = &tables[e_off + x * e_size..];
            let len = u64_at(e, 0) * SECTOR;
            if u32_at(e, 8) == 0 {
                runs.push(Run { disk: base + u64_at(e, 12) * SECTOR, part, at: sizes[part], len });
            }
            sizes[part] += len; // other extent types are zeros
        }
    }
    if let Some(i) = found.iter().position(|f| !f) {
        return Err(io::Error::other(format!("{} is missing from Google's image", PARTS[i])));
    }
    Ok((runs, sizes))
}

/// Reads the partitions out of Google's recovery.zip without unpacking its 19 GB disk image.
pub fn extract(zip: &Path, out: &Path) -> Result<(), String> {
    let text = |e: io::Error| e.to_string();
    let mut archive = zip::ZipArchive::new(File::open(zip).map_err(text)?).map_err(|e| e.to_string())?;
    let mut biggest = (0, 0);
    for i in 0..archive.len() {
        let size = archive.by_index_raw(i).map_err(|e| e.to_string())?.size();
        if size > biggest.1 {
            biggest = (i, size);
        }
    }
    let mut f = Forward { inner: archive.by_index(biggest.0).map_err(|e| e.to_string())?, at: 0 };
    let base = super_start(&mut f).map_err(text)?;
    let (mut runs, sizes) = metadata(&mut f, base).map_err(text)?;
    runs.sort_by_key(|r| r.disk);
    fs::create_dir_all(out).map_err(text)?;
    let mut files = Vec::new();
    for (name, size) in PARTS.iter().zip(&sizes) {
        let file = File::create(out.join(format!("{name}.img"))).map_err(text)?;
        file.set_len(*size).map_err(text)?;
        files.push(file);
    }
    let total: u64 = runs.iter().map(|r| r.len).sum();
    let (mut done, mut meter, mut buf) = (0, Meter::new(), vec![0u8; 4 << 20]);
    for r in &runs {
        f.skip_to(r.disk).map_err(text)?;
        files[r.part].seek(SeekFrom::Start(r.at)).map_err(text)?;
        let mut left = r.len;
        while left > 0 {
            let n = left.min(buf.len() as u64) as usize;
            f.inner.read_exact(&mut buf[..n]).map_err(text)?;
            files[r.part].write_all(&buf[..n]).map_err(text)?;
            f.at += n as u64;
            left -= n as u64;
            done += n as u64;
            meter.show(done, total);
        }
    }
    Ok(())
}

/// `lapis/parts.sha256`: (sha256, bytes, name without .img) per partition.
pub fn pins(text: &str) -> Vec<(String, u64, String)> {
    text.lines()
        .filter_map(|l| {
            let mut f = l.split_whitespace();
            let (sha, size, name) = (f.next()?, f.next()?.parse().ok()?, f.next()?);
            Some((sha.to_string(), size, name.strip_suffix(".img")?.to_string()))
        })
        .collect()
}

const ALIGN: u64 = 1 << 20;
const MAX_META: u64 = 65536;
const GROUP: &str = "google_dynamic_partitions_a";

fn up(n: u64, a: u64) -> u64 {
    n.div_ceil(a) * a
}

fn name36(name: &str) -> [u8; 36] {
    let mut out = [0; 36];
    out[..name.len()].copy_from_slice(name.as_bytes());
    out
}

fn sha(data: &[u8]) -> [u8; 32] {
    Sha256::digest(data).into()
}

/// super.img and super.layout for the partition files in `dir`.
pub fn super_image(dir: &Path) -> io::Result<(Source, Vec<u8>)> {
    let mut parts = Vec::new();
    for name in PARTS {
        parts.push((name, Source::file(&dir.join(format!("{name}.img")))?));
    }
    Ok(assemble(parts))
}

fn assemble(parts: Vec<(&str, Source)>) -> (Source, Vec<u8>) {
    let first = up(4096 + (4096 + MAX_META * 2) * 2, ALIGN);
    let mut cursor = first;
    let mut placed = Vec::new();
    for (name, source) in parts {
        let size = up(source.len(), 4096);
        placed.push((name, source, cursor, size));
        cursor = up(cursor + size, ALIGN);
    }
    let total = up(cursor + ALIGN, ALIGN);

    let (mut ptab, mut etab, mut gtab, mut btab) = (Vec::new(), Vec::new(), Vec::new(), Vec::new());
    for (i, (name, _, offset, size)) in placed.iter().enumerate() {
        ptab.extend(name36(name));
        for v in [1u32, i as u32, 1, 1] {
            ptab.extend(v.to_le_bytes());
        }
        etab.extend((size / SECTOR).to_le_bytes());
        etab.extend(0u32.to_le_bytes());
        etab.extend((offset / SECTOR).to_le_bytes());
        etab.extend(0u32.to_le_bytes());
    }
    for group in ["default", GROUP] {
        gtab.extend(name36(group));
        gtab.extend([0; 12]);
    }
    btab.extend((first / SECTOR).to_le_bytes());
    btab.extend((ALIGN as u32).to_le_bytes());
    btab.extend(0u32.to_le_bytes());
    btab.extend(total.to_le_bytes());
    btab.extend(name36("super"));
    btab.extend(0u32.to_le_bytes());

    let mut descriptors = Vec::new();
    let mut at = 0u32;
    for (table, entry) in [(&ptab, 52u32), (&etab, 24), (&gtab, 48), (&btab, 64)] {
        for v in [at, table.len() as u32 / entry, entry] {
            descriptors.extend(v.to_le_bytes());
        }
        at += table.len() as u32;
    }
    let tables = [ptab, etab, gtab, btab].concat();
    let header = |checksum: [u8; 32]| {
        let mut h = Vec::new();
        h.extend(0x414C_5030u32.to_le_bytes());
        h.extend(10u16.to_le_bytes());
        h.extend(0u16.to_le_bytes());
        h.extend(128u32.to_le_bytes());
        h.extend(checksum);
        h.extend((tables.len() as u32).to_le_bytes());
        h.extend(sha(&tables));
        h.extend(&descriptors);
        h
    };
    let meta = [header(sha(&header([0; 32]))), tables.clone()].concat();
    let geometry = |checksum: [u8; 32]| {
        let mut g = Vec::new();
        g.extend(0x616C_4467u32.to_le_bytes());
        g.extend(52u32.to_le_bytes());
        g.extend(checksum);
        for v in [MAX_META as u32, 2, 4096] {
            g.extend(v.to_le_bytes());
        }
        g
    };
    let geom = geometry(sha(&geometry([0; 32])));

    let mut pieces = vec![(4096, Source::Bytes(geom.clone())), (8192, Source::Bytes(geom))];
    for slot in 0..4 {
        pieces.push((12288 + slot * MAX_META, Source::Bytes(meta.clone())));
    }
    let mut layout = String::new();
    for (name, source, offset, size) in placed {
        layout += &format!("{name} {} {}\n", offset / SECTOR, size / SECTOR);
        pieces.push((offset, source));
    }
    (Source::Pieces(total, pieces), layout.into_bytes())
}

/// Extracted partitions must be exactly the ones this version of gbOS86 was made for.
pub fn check(dir: &Path, pins: &[(String, u64, String)]) -> Result<(), String> {
    for name in PARTS {
        let (want, size, _) = pins.iter().find(|p| p.2 == name).ok_or(format!("lapis/parts.sha256 has no {name}"))?;
        let path = dir.join(format!("{name}.img"));
        let mut h = Sha256::new();
        let n = File::open(&path).and_then(|mut f| io::copy(&mut f, &mut h)).map_err(|e| format!("{name}: {e}"))?;
        if n != *size || hex(&h.finalize()) != *want {
            return Err(format!("{name} is not the partition this version of gbOS86 was made for"));
        }
    }
    Ok(())
}
