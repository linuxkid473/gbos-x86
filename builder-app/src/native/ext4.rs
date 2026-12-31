//! Writes an empty ext4 file system (journal, extents, lost+found) for Android's /metadata and /data.
//! No metadata checksums, 64-bit or flexible block groups: the kernel, e2fsck and resize2fs all accept that.

use super::disk::{Disk, MIB};
use std::io;

const BLOCK: u64 = 4096;
const PER_GROUP: u64 = 32768; // blocks in a group: what one bitmap block covers
const INODE: u64 = 256;
const FIRST_INO: u64 = 11; // lost+found

fn put16(b: &mut [u8], at: usize, v: u16) {
    b[at..at + 2].copy_from_slice(&v.to_le_bytes());
}
fn put32(b: &mut [u8], at: usize, v: u32) {
    b[at..at + 4].copy_from_slice(&v.to_le_bytes());
}

/// Groups that keep a copy of the superblock: 0, 1 and powers of 3, 5 and 7.
fn has_super(g: u64) -> bool {
    g <= 1 || [3u64, 5, 7].iter().any(|&p| {
        let mut n = p;
        while n < g {
            n *= p;
        }
        n == g
    })
}

fn journal_blocks(blocks: u64) -> u64 {
    match blocks {
        0..=32767 => 1024,
        32768..=262143 => 4096,
        262144..=524287 => 8192,
        524288..=4194303 => 16384,
        _ => 32768,
    }
}

/// Where everything is in one block group.
struct Group {
    start: u64,
    blocks: u64,
    overhead: u64, // superblock copy, descriptors, bitmaps, inode table: the first blocks of the group
    used: u64,     // data blocks in use, right after the overhead
    dirs: u16,
}

fn extent_inode(mode: u16, links: u16, size: u64, runs: &[(u64, u64)]) -> [u8; INODE as usize] {
    let mut i = [0u8; INODE as usize];
    let blocks: u64 = runs.iter().map(|r| r.1).sum();
    put16(&mut i, 0, mode);
    put32(&mut i, 4, size as u32);
    put16(&mut i, 26, links);
    put32(&mut i, 28, (blocks * BLOCK / 512) as u32);
    put32(&mut i, 32, 0x80000); // uses extents
    put32(&mut i, 108, (size >> 32) as u32);
    put16(&mut i, 128, 32); // extra inode size
    let tree = &mut i[40..100];
    put16(tree, 0, 0xF30A);
    put16(tree, 2, runs.len() as u16);
    put16(tree, 4, 4);
    let mut logical = 0;
    for (n, &(block, len)) in runs.iter().enumerate() {
        let e = 12 + n * 12;
        put32(tree, e, logical);
        put16(tree, e + 4, len as u16);
        put32(tree, e + 8, block as u32);
        logical += len as u32;
    }
    i
}

fn dir_block(entries: &[(u32, &str)]) -> Vec<u8> {
    let mut b = vec![0u8; BLOCK as usize];
    let mut at = 0;
    for (n, &(inode, name)) in entries.iter().enumerate() {
        let len = if n + 1 == entries.len() { BLOCK as usize - at } else { (8 + name.len()).div_ceil(4) * 4 };
        put32(&mut b, at, inode);
        put16(&mut b, at + 4, len as u16);
        b[at + 6] = name.len() as u8;
        b[at + 7] = if inode == 0 { 0 } else { 2 }; // directory
        b[at + 8..at + 8 + name.len()].copy_from_slice(name.as_bytes());
        at += len;
    }
    b
}

pub struct Options<'a> {
    pub label: &'a str,
    pub reserved_percent: u64,
    pub verity: bool,
}

pub fn write(disk: &mut Disk, offset: u64, bytes: u64, o: Options) -> io::Result<()> {
    if bytes < 16 * MIB || bytes / BLOCK > u32::MAX as u64 {
        return Err(io::Error::other("unsupported ext4 size"));
    }
    let mut blocks = bytes / BLOCK;
    let mut groups = blocks.div_ceil(PER_GROUP);
    // one inode per 16 KiB, whole inode-table blocks per group
    let per_group = (bytes / 16384).div_ceil(groups).div_ceil(16) * 16;
    let per_group = per_group.min(PER_GROUP);
    let table_blocks = per_group * INODE / BLOCK;
    let overhead = |g: u64, gdt: u64| if has_super(g) { 1 + gdt } else { 0 } + 2 + table_blocks;
    let mut gdt = (groups * 32).div_ceil(BLOCK);
    // a last group too small to hold its own tables is left out
    if blocks - (groups - 1) * PER_GROUP < overhead(groups - 1, gdt) + 50 {
        groups -= 1;
        blocks = groups * PER_GROUP;
        gdt = (groups * 32).div_ceil(BLOCK);
    }
    let mut g: Vec<Group> = (0..groups)
        .map(|n| Group { start: n * PER_GROUP, blocks: (blocks - n * PER_GROUP).min(PER_GROUP), overhead: overhead(n, gdt), used: 0, dirs: 0 })
        .collect();
    // data: root (1 block), lost+found (4), then the journal, in as few runs as the groups allow
    fn take(g: &mut [Group], mut want: u64) -> io::Result<Vec<(u64, u64)>> {
        let mut runs = Vec::new();
        for group in g.iter_mut() {
            let free = group.blocks - group.overhead - group.used;
            let n = free.min(want).min(32768);
            if n > 0 {
                runs.push((group.start + group.overhead + group.used, n));
                group.used += n;
                want -= n;
            }
            if want == 0 {
                break;
            }
        }
        if want != 0 || runs.len() > 4 {
            return Err(io::Error::other("no room for the file system's own blocks"));
        }
        Ok(runs)
    }
    let root = take(&mut g, 1)?;
    let lost = take(&mut g, 4)?;
    let journal_len = journal_blocks(blocks);
    let journal = take(&mut g, journal_len)?;
    g[0].dirs = 2;

    let at = |block: u64| offset + block * BLOCK;
    let uuid = super::random::<16>();
    let free_blocks: u64 = g.iter().map(|x| x.blocks - x.overhead - x.used).sum();
    let inodes = per_group * groups;

    let mut table = vec![0u8; (gdt * BLOCK) as usize];
    for (n, group) in g.iter().enumerate() {
        let first = group.start + if has_super(n as u64) { 1 + gdt } else { 0 };
        let e = &mut table[n * 32..n * 32 + 32];
        put32(e, 0, first as u32);
        put32(e, 4, first as u32 + 1);
        put32(e, 8, first as u32 + 2);
        put16(e, 12, (group.blocks - group.overhead - group.used) as u16);
        put16(e, 14, (per_group - if n == 0 { FIRST_INO } else { 0 }) as u16);
        put16(e, 16, group.dirs);

        let mut block_map = vec![0u8; BLOCK as usize];
        let mut inode_map = vec![0u8; BLOCK as usize];
        let set = |map: &mut [u8], from: u64, to: u64| (from..to).for_each(|i| map[(i / 8) as usize] |= 1 << (i % 8));
        set(&mut block_map, 0, group.overhead + group.used);
        set(&mut block_map, group.blocks, PER_GROUP); // past the end of the disk
        if n == 0 {
            set(&mut inode_map, 0, FIRST_INO);
        }
        set(&mut inode_map, per_group, PER_GROUP);
        disk.write_at(at(first), &block_map)?;
        disk.write_at(at(first + 1), &inode_map)?;
    }

    let mut sb = [0u8; 1024];
    put32(&mut sb, 0, inodes as u32);
    put32(&mut sb, 4, blocks as u32);
    put32(&mut sb, 8, (blocks * o.reserved_percent / 100) as u32);
    put32(&mut sb, 12, free_blocks as u32);
    put32(&mut sb, 16, (inodes - FIRST_INO) as u32);
    put32(&mut sb, 24, 2); // 4096-byte blocks
    put32(&mut sb, 28, 2);
    put32(&mut sb, 32, PER_GROUP as u32);
    put32(&mut sb, 36, PER_GROUP as u32);
    put32(&mut sb, 40, per_group as u32);
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as u32).unwrap_or(0);
    put32(&mut sb, 48, now);
    put16(&mut sb, 54, 0xFFFF); // no forced check by mount count
    put16(&mut sb, 56, 0xEF53);
    put16(&mut sb, 58, 1); // clean
    put16(&mut sb, 60, 1); // on errors: continue
    put32(&mut sb, 64, now);
    put32(&mut sb, 76, 1); // dynamic inode sizes
    put32(&mut sb, 84, FIRST_INO as u32);
    put16(&mut sb, 88, INODE as u16);
    put32(&mut sb, 92, 0x4 | 0x8 | 0x20); // journal, extended attributes, directory index
    put32(&mut sb, 96, 0x2 | 0x40); // file types, extents
    put32(&mut sb, 100, 0x1 | 0x2 | 0x20 | 0x40 | if o.verity { 0x8000 } else { 0 });
    sb[104..120].copy_from_slice(&uuid);
    for (d, s) in sb[120..136].iter_mut().zip(o.label.bytes()) {
        *d = s;
    }
    put32(&mut sb, 224, 8); // journal inode
    sb[236..252].copy_from_slice(&super::random::<16>()); // directory hash seed
    sb[252] = 1; // half MD4
    put32(&mut sb, 256, 0xC); // mount options: user_xattr, acl
    put32(&mut sb, 264, now);
    put16(&mut sb, 348, 32);
    put16(&mut sb, 350, 32);
    put32(&mut sb, 352, 1); // signed directory hash
    for (n, group) in g.iter().enumerate().filter(|(n, _)| has_super(*n as u64)) {
        let mut copy = sb;
        put16(&mut copy, 90, n as u16);
        // the first superblock sits 1024 bytes into the disk, the copies at the start of their group
        disk.write_at(at(group.start) + if n == 0 { 1024 } else { 0 }, &copy)?;
        disk.write_at(at(group.start + 1), &table)?;
    }

    let inode_table = at(1 + gdt + 2);
    let mut put_inode = |n: u64, i: [u8; INODE as usize]| disk.write_at(inode_table + (n - 1) * INODE, &i);
    put_inode(2, extent_inode(0o040755, 3, BLOCK, &root))?;
    put_inode(8, extent_inode(0o100600, 1, journal_len * BLOCK, &journal))?;
    put_inode(FIRST_INO, extent_inode(0o040700, 2, 4 * BLOCK, &lost))?;
    let ino = FIRST_INO as u32;
    disk.write_at(at(root[0].0), &dir_block(&[(2, "."), (2, ".."), (ino, "lost+found")]))?;
    let lost_blocks: Vec<u64> = lost.iter().flat_map(|&(b, n)| b..b + n).collect();
    disk.write_at(at(lost_blocks[0]), &dir_block(&[(ino, "."), (2, "..")]))?;
    for &b in &lost_blocks[1..] {
        disk.write_at(at(b), &dir_block(&[(0, "")]))?;
    }

    // the journal's own superblock (big-endian): version 2, empty
    let mut j = vec![0u8; BLOCK as usize];
    for (n, v) in [0xC03B_3998u32, 4, 0, BLOCK as u32, journal_len as u32, 1, 1, 0].into_iter().enumerate() {
        j[n * 4..n * 4 + 4].copy_from_slice(&v.to_be_bytes());
    }
    j[48..64].copy_from_slice(&uuid);
    j[64..68].copy_from_slice(&1u32.to_be_bytes()); // one user
    disk.write_at(at(journal[0].0), &j)
}
