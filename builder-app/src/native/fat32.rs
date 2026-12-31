//! Writes a finished FAT32 file system in one pass: every file and directory is one run of clusters.

use super::disk::{Disk, Source, SECTOR};
use std::collections::{BTreeMap, HashSet};
use std::io;

#[derive(Clone)]
pub enum Node {
    Dir(BTreeMap<String, Node>),
    File(Source),
}

const RESERVED: u64 = 32;
const EOC: u32 = 0x0FFF_FFFF;
/// 2026-01-01 00:00, as a FAT date. Files carry no real times.
const DATE: u16 = ((2026 - 1980) << 9) | (1 << 5) | 1;

fn sectors_per_cluster(bytes: u64) -> u64 {
    match bytes >> 20 {
        0..=260 => 1,
        261..=8192 => 8,
        8193..=16384 => 16,
        16385..=32768 => 32,
        _ => 64,
    }
}

fn is_short(name: &str) -> bool {
    let ok = |s: &str, max: usize| s.len() <= max && s.bytes().all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b"_-~".contains(&b));
    match name.split_once('.') {
        Some((base, ext)) => !base.is_empty() && !ext.is_empty() && ok(base, 8) && ok(ext, 3),
        None => !name.is_empty() && ok(name, 8),
    }
}

fn short_field(base: &str, ext: &str) -> [u8; 11] {
    let mut f = [b' '; 11];
    f[..base.len()].copy_from_slice(base.as_bytes());
    f[8..8 + ext.len()].copy_from_slice(ext.as_bytes());
    f
}

/// The 8.3 name of a long name, unique among `used`.
fn alias(name: &str, used: &mut HashSet<[u8; 11]>) -> [u8; 11] {
    if is_short(name) {
        let (b, e) = name.split_once('.').unwrap_or((name, ""));
        let f = short_field(b, e);
        used.insert(f);
        return f;
    }
    let clean = |s: &str, max: usize| -> String {
        s.chars().filter(|c| c.is_ascii_alphanumeric() || "_-".contains(*c)).take(max).collect::<String>().to_ascii_uppercase()
    };
    let (base, ext) = match name.rsplit_once('.') {
        Some((b, e)) if !b.is_empty() => (b, e),
        _ => (name, ""),
    };
    let ext = clean(ext, 3);
    let base = clean(base, 8);
    for n in 1u32.. {
        let tail = format!("~{n}");
        let keep = base.len().min(8 - tail.len());
        let f = short_field(&format!("{}{tail}", &base[..keep]), &ext);
        if used.insert(f) {
            return f;
        }
    }
    unreachable!()
}

fn short_entry(name: &[u8; 11], attr: u8, cluster: u32, size: u32) -> [u8; 32] {
    let mut e = [0u8; 32];
    e[..11].copy_from_slice(name);
    e[11] = attr;
    for at in [16, 18, 24] {
        e[at..at + 2].copy_from_slice(&DATE.to_le_bytes());
    }
    e[20..22].copy_from_slice(&((cluster >> 16) as u16).to_le_bytes());
    e[26..28].copy_from_slice(&(cluster as u16).to_le_bytes());
    e[28..32].copy_from_slice(&size.to_le_bytes());
    e
}

/// Long-name entries (stored last part first) that go before the short entry.
fn long_entries(name: &str, short: &[u8; 11]) -> Vec<[u8; 32]> {
    if is_short(name) {
        return Vec::new();
    }
    let sum = short.iter().fold(0u8, |s, &c| s.rotate_right(1).wrapping_add(c));
    let mut units: Vec<u16> = name.encode_utf16().collect();
    let parts = units.len().div_ceil(13);
    if units.len() % 13 != 0 {
        units.push(0);
        units.resize(parts * 13, 0xFFFF);
    }
    (0..parts)
        .rev()
        .map(|i| {
            let mut e = [0u8; 32];
            e[0] = (i + 1) as u8 | if i + 1 == parts { 0x40 } else { 0 };
            e[11] = 0x0F;
            e[13] = sum;
            let slots = [1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30];
            for (slot, unit) in slots.iter().zip(&units[i * 13..(i + 1) * 13]) {
                e[*slot..*slot + 2].copy_from_slice(&unit.to_le_bytes());
            }
            e
        })
        .collect()
}

struct Volume<'a> {
    disk: &'a mut Disk,
    fat: Vec<u32>,
    next: u32,
    cluster_bytes: u64,
    data_at: u64,
}

impl Volume<'_> {
    fn allocate(&mut self, bytes: u64) -> io::Result<u32> {
        let count = bytes.div_ceil(self.cluster_bytes);
        if count == 0 {
            return Ok(0);
        }
        let first = self.next;
        if first as u64 + count > self.fat.len() as u64 {
            return Err(io::Error::other("the files do not fit in the partition"));
        }
        for c in first..first + count as u32 {
            self.fat[c as usize] = if c + 1 == first + count as u32 { EOC } else { c + 1 };
        }
        self.next += count as u32;
        Ok(first)
    }

    fn at(&self, cluster: u32) -> u64 {
        self.data_at + (cluster as u64 - 2) * self.cluster_bytes
    }

    fn write_dir(&mut self, entries: &BTreeMap<String, Node>, own: u32, parent: u32, label: Option<&[u8; 11]>) -> io::Result<()> {
        let mut table: Vec<[u8; 32]> = Vec::new();
        if let Some(label) = label {
            table.push(short_entry(label, 0x08, 0, 0));
        } else {
            table.push(short_entry(b".          ", 0x10, own, 0));
            table.push(short_entry(b"..         ", 0x10, parent, 0));
        }
        let mut used = HashSet::new();
        // real 8.3 names first, so no alias can take one of them
        for name in entries.keys().filter(|n| is_short(n)) {
            let (b, e) = name.split_once('.').unwrap_or((name, ""));
            used.insert(short_field(b, e));
        }
        let mut later = Vec::new();
        for (name, node) in entries {
            if name.encode_utf16().count() > 255 {
                return Err(io::Error::other(format!("name too long: {name}")));
            }
            let short = alias(name, &mut used);
            table.extend(long_entries(name, &short));
            let (attr, cluster, size) = match node {
                Node::Dir(children) => {
                    let c = self.allocate(dir_bytes(children, false))?;
                    later.push((children, c));
                    (0x10, c, 0)
                }
                Node::File(source) => {
                    if source.len() > u32::MAX as u64 {
                        return Err(io::Error::other(format!("{name} is too big for FAT32")));
                    }
                    let c = self.allocate(source.len())?;
                    if c != 0 {
                        let at = self.at(c);
                        let disk = &mut *self.disk;
                        source.each_chunk(at, &mut |o, d| disk.write_at(o, d))?;
                    }
                    (0x20, c, source.len() as u32)
                }
            };
            table.push(short_entry(&short, attr, cluster, size));
        }
        let at = self.at(own);
        self.disk.write_at(at, &table.concat())?;
        // ".." of a directory inside the root says cluster 0
        let as_parent = if label.is_some() { 0 } else { own };
        for (children, cluster) in later {
            self.write_dir(children, cluster, as_parent, None)?;
        }
        Ok(())
    }
}

/// The size of a directory's table.
fn dir_bytes(entries: &BTreeMap<String, Node>, root: bool) -> u64 {
    let n: usize = entries
        .keys()
        .map(|name| 1 + if is_short(name) { 0 } else { name.encode_utf16().count().div_ceil(13) })
        .sum();
    ((n + if root { 1 } else { 2 }) * 32) as u64
}

/// `offset` and `bytes`: where the partition is in the image.
pub fn write(disk: &mut Disk, offset: u64, bytes: u64, label: &str, tree: &BTreeMap<String, Node>) -> io::Result<()> {
    let total = bytes / SECTOR;
    let spc = sectors_per_cluster(bytes);
    let mut fat_sectors = 1;
    loop {
        let clusters = (total - RESERVED - 2 * fat_sectors) / spc;
        let need = ((clusters + 2) * 4).div_ceil(SECTOR);
        if need <= fat_sectors {
            break;
        }
        fat_sectors = need;
    }
    let clusters = (total - RESERVED - 2 * fat_sectors) / spc;
    if clusters < 65525 {
        return Err(io::Error::other("partition too small for FAT32"));
    }
    let mut label11 = [b' '; 11];
    for (d, s) in label11.iter_mut().zip(label.bytes()) {
        *d = s;
    }
    let mut v = Volume {
        disk,
        fat: vec![0; clusters as usize + 2],
        next: 2,
        cluster_bytes: spc * SECTOR,
        data_at: offset + (RESERVED + 2 * fat_sectors) * SECTOR,
    };
    v.fat[0] = 0x0FFF_FFF8;
    v.fat[1] = EOC;
    let root = v.allocate(dir_bytes(tree, true))?;
    v.write_dir(tree, root, 0, Some(&label11))?;

    let mut boot = [0u8; 512];
    boot[..3].copy_from_slice(&[0xEB, 0x58, 0x90]);
    boot[3..11].copy_from_slice(b"GBOS86  ");
    boot[11..13].copy_from_slice(&512u16.to_le_bytes());
    boot[13] = spc as u8;
    boot[14..16].copy_from_slice(&(RESERVED as u16).to_le_bytes());
    boot[16] = 2; // FAT copies
    boot[21] = 0xF8;
    boot[24..26].copy_from_slice(&63u16.to_le_bytes());
    boot[26..28].copy_from_slice(&255u16.to_le_bytes());
    boot[28..32].copy_from_slice(&((offset / SECTOR) as u32).to_le_bytes());
    boot[32..36].copy_from_slice(&(total as u32).to_le_bytes());
    boot[36..40].copy_from_slice(&(fat_sectors as u32).to_le_bytes());
    boot[44..48].copy_from_slice(&root.to_le_bytes());
    boot[48..50].copy_from_slice(&1u16.to_le_bytes()); // FSInfo sector
    boot[50..52].copy_from_slice(&6u16.to_le_bytes()); // backup boot sector
    boot[64] = 0x80;
    boot[66] = 0x29;
    boot[67..71].copy_from_slice(&super::random::<4>());
    boot[71..82].copy_from_slice(&label11);
    boot[82..90].copy_from_slice(b"FAT32   ");
    boot[510..512].copy_from_slice(&[0x55, 0xAA]);
    let mut info = [0u8; 512];
    info[..4].copy_from_slice(b"RRaA");
    info[484..488].copy_from_slice(b"rrAa");
    info[488..492].copy_from_slice(&(clusters as u32 + 2 - v.next).to_le_bytes());
    info[492..496].copy_from_slice(&v.next.to_le_bytes());
    info[510..512].copy_from_slice(&[0x55, 0xAA]);
    for copy in [0, 6] {
        v.disk.write_at(offset + copy * SECTOR, &boot)?;
        v.disk.write_at(offset + (copy + 1) * SECTOR, &info)?;
    }
    let table: Vec<u8> = v.fat.iter().flat_map(|e| e.to_le_bytes()).collect();
    for copy in 0..2 {
        v.disk.write_at(offset + (RESERVED + copy * fat_sectors) * SECTOR, &table)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn short_and_long_names() {
        assert!(is_short("BOOTX64.EFI"));
        assert!(!is_short("hook.sh"));
        let mut used = HashSet::new();
        assert_eq!(&alias("firmware-one.bin", &mut used), b"FIRMWA~1BIN");
        assert_eq!(&alias("firmware-two.bin", &mut used), b"FIRMWA~2BIN");
        assert_eq!(long_entries("gbos.cfg.default", b"GBOSCF~1DEF").len(), 2);
    }
}
