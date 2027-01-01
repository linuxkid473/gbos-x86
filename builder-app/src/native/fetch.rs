//! Downloads (resumed and checked against a pinned SHA-256) and unpacking.

use sha2::{Digest, Sha256};
use std::fs::{self, File};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::{Component, Path, PathBuf};
use std::time::{Duration, Instant};

fn agent() -> ureq::Agent {
    ureq::AgentBuilder::new().timeout_connect(Duration::from_secs(30)).timeout_read(Duration::from_secs(60)).build()
}

pub fn sha256_file(path: &Path) -> io::Result<String> {
    let mut h = Sha256::new();
    io::copy(&mut File::open(path)?, &mut h)?;
    Ok(hex(&h.finalize()))
}

pub fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// Prints a redrawn meter (`\r`) at most twice a second.
pub struct Meter {
    last: Instant,
}

impl Meter {
    pub fn new() -> Meter {
        Meter { last: Instant::now() }
    }
    pub fn show(&mut self, done: u64, total: u64) {
        if self.last.elapsed() >= Duration::from_millis(500) {
            self.last = Instant::now();
            let percent = if total > 0 { format!("{}% of ", done * 100 / total) } else { String::new() };
            print!("   {percent}{} MB\r", if total > 0 { total / 1_000_000 } else { done / 1_000_000 });
            let _ = io::stdout().flush();
        }
    }
}

/// Downloads `url` to `dest`, continuing a partial file. `sha`: what it must hash to; None when the contents
/// are checked afterwards (Google's recovery image).
pub fn download(url: &str, dest: &Path, sha: Option<&str>) -> Result<(), String> {
    let name = dest.file_name().unwrap_or_default().to_string_lossy().into_owned();
    if let Some(want) = sha {
        if dest.is_file() && sha256_file(dest).map_err(|e| e.to_string())? == want {
            println!("   {name}: already downloaded");
            return Ok(());
        }
    }
    fs::create_dir_all(dest.parent().unwrap()).map_err(|e| e.to_string())?;
    let part = dest.with_file_name(format!("{name}.part"));
    println!("   downloading {url}");
    let mut last_error = String::new();
    let mut attempts = 0;
    while attempts < 8 {
        let have = fs::metadata(&part).map(|m| m.len()).unwrap_or(0);
        match fetch_from(url, &part, have) {
            Ok(()) => {
                if let Some(want) = sha {
                    let got = sha256_file(&part).map_err(|e| e.to_string())?;
                    if got != want {
                        let _ = fs::remove_file(&part);
                        return Err(format!("checksum mismatch for {url} (file deleted, try again)"));
                    }
                }
                return fs::rename(&part, dest).map_err(|e| e.to_string());
            }
            Err(e) => {
                last_error = e;
                // only attempts that got nowhere count against the limit
                if fs::metadata(&part).map(|m| m.len()).unwrap_or(0) <= have {
                    attempts += 1;
                    std::thread::sleep(Duration::from_secs(5));
                }
            }
        }
    }
    Err(format!("download failed: {url}: {last_error} (run again to resume)"))
}

fn fetch_from(url: &str, part: &Path, have: u64) -> Result<(), String> {
    let mut request = agent().get(url);
    if have > 0 {
        request = request.set("Range", &format!("bytes={have}-"));
    }
    let response = match request.call() {
        Ok(r) => r,
        Err(ureq::Error::Status(416, _)) => return Ok(()), // nothing left to get; the checksum decides
        Err(e) => return Err(e.to_string()),
    };
    let resumed = response.status() == 206;
    let start = if resumed { have } else { 0 };
    let length: Option<u64> = response.header("Content-Length").and_then(|v| v.parse().ok());
    let total = length.map(|l| l + start).unwrap_or(0);
    let mut out = fs::OpenOptions::new().create(true).write(true).append(resumed).truncate(!resumed).open(part).map_err(|e| e.to_string())?;
    let mut body = response.into_reader();
    let mut buf = vec![0u8; 1 << 16];
    let mut done = start;
    let mut meter = Meter::new();
    loop {
        let n = body.read(&mut buf).map_err(|e| e.to_string())?;
        if n == 0 {
            break;
        }
        out.write_all(&buf[..n]).map_err(|e| e.to_string())?;
        done += n as u64;
        meter.show(done, total);
    }
    if total > 0 && done < total {
        return Err("connection closed early".into());
    }
    Ok(())
}

pub fn get_bytes(url: &str) -> Result<Vec<u8>, String> {
    let mut out = Vec::new();
    agent().get(url).call().map_err(|e| format!("{url}: {e}"))?.into_reader().read_to_end(&mut out).map_err(|e| e.to_string())?;
    Ok(out)
}

/// A path from an archive, kept inside the destination.
fn inside(path: &Path, strip: usize) -> Option<PathBuf> {
    let mut out = PathBuf::new();
    for c in path.components().skip(strip) {
        match c {
            Component::Normal(n) => out.push(n),
            Component::CurDir => {}
            _ => return None,
        }
    }
    (!out.as_os_str().is_empty()).then_some(out)
}

enum GnuSparse {
    /// Format 1.0: decimal sparse map lives in leading 512-byte block(s) of the entry body.
    V1 { real_name: Option<PathBuf>, real_size: u64 },
    /// Formats 0.0 and 0.1: sparse map lives in the PAX extended header.
    V0 { real_name: Option<PathBuf>, real_size: u64, map: Vec<(u64, u64)> },
}

fn parse_sparse_map_csv(s: &str) -> Result<Vec<(u64, u64)>, String> {
    if s.is_empty() {
        return Ok(Vec::new());
    }
    let nums: Vec<u64> = s
        .split(',')
        .map(|part| part.parse::<u64>().map_err(|e| format!("bad GNU sparse map number '{part}': {e}")))
        .collect::<Result<_, _>>()?;
    if nums.len() % 2 != 0 {
        return Err("odd number of entries in GNU.sparse.map".into());
    }
    Ok(nums.chunks_exact(2).map(|c| (c[0], c[1])).collect())
}

fn parse_gnu_sparse<R: Read>(entry: &mut tar::Entry<'_, R>) -> Result<Option<GnuSparse>, String> {
    let Some(exts) = entry.pax_extensions().map_err(|e| e.to_string())? else {
        return Ok(None);
    };
    let mut saw_sparse = false;
    let mut major: Option<String> = None;
    let mut minor: Option<String> = None;
    let mut real_name: Option<PathBuf> = None;
    let mut real_size: Option<u64> = None;
    let mut map_str: Option<String> = None;
    let mut pending_offset: Option<u64> = None;
    let mut map = Vec::new();
    for ext in exts {
        let ext = ext.map_err(|e| e.to_string())?;
        let key = ext.key().map_err(|e| e.to_string())?;
        if !key.starts_with("GNU.sparse.") {
            continue;
        }
        saw_sparse = true;
        let val = ext.value().map_err(|e| e.to_string())?;
        match key {
            "GNU.sparse.major" => major = Some(val.to_owned()),
            "GNU.sparse.minor" => minor = Some(val.to_owned()),
            "GNU.sparse.name" => real_name = Some(PathBuf::from(val)),
            "GNU.sparse.realsize" | "GNU.sparse.size" => {
                real_size = Some(val.parse::<u64>().map_err(|e| format!("bad {key} '{val}': {e}"))?);
            }
            "GNU.sparse.map" => map_str = Some(val.to_owned()),
            "GNU.sparse.offset" => {
                if pending_offset.is_some() {
                    return Err("GNU.sparse.offset without matching GNU.sparse.numbytes".into());
                }
                pending_offset = Some(val.parse::<u64>().map_err(|e| format!("bad {key} '{val}': {e}"))?);
            }
            "GNU.sparse.numbytes" => {
                let off = pending_offset.take().ok_or("GNU.sparse.numbytes without preceding GNU.sparse.offset")?;
                let len = val.parse::<u64>().map_err(|e| format!("bad {key} '{val}': {e}"))?;
                map.push((off, len));
            }
            _ => {}
        }
    }
    if !saw_sparse {
        return Ok(None);
    }
    if pending_offset.is_some() {
        return Err("GNU.sparse.offset without matching GNU.sparse.numbytes".into());
    }
    match (major.as_deref(), minor.as_deref()) {
        (Some("1"), Some("0")) => {
            let real_size = real_size.ok_or("GNU sparse 1.0 entry missing GNU.sparse.realsize")?;
            Ok(Some(GnuSparse::V1 { real_name, real_size }))
        }
        (Some("0"), Some("0")) | (Some("0"), Some("1")) | (None, None) => {
            let real_size = real_size.ok_or("GNU sparse entry missing GNU.sparse.size")?;
            let map = match map_str {
                Some(s) => parse_sparse_map_csv(&s)?,
                None => map,
            };
            Ok(Some(GnuSparse::V0 { real_name, real_size, map }))
        }
        (maj, min) => Err(format!("unsupported GNU sparse format {}.{}", maj.unwrap_or("?"), min.unwrap_or("?"))),
    }
}

fn read_sparse_v1_map(r: &mut impl Read) -> Result<Vec<(u64, u64)>, String> {
    let mut block = [0u8; 512];
    let mut raw = Vec::new();
    let mut count: Option<usize> = None;
    loop {
        r.read_exact(&mut block).map_err(|e| format!("short GNU sparse map: {e}"))?;
        raw.extend_from_slice(&block);
        let text = match raw.iter().position(|&b| b == 0) {
            Some(pos) => &raw[..pos],
            None => &raw[..],
        };
        let complete = text.iter().filter(|&&b| b == b'\n').count();
        if complete == 0 {
            continue;
        }
        if count.is_none() {
            let first = text.split(|&b| b == b'\n').next().unwrap();
            let s = std::str::from_utf8(first).map_err(|e| e.to_string())?;
            count = Some(s.parse::<usize>().map_err(|e| format!("bad GNU sparse block count '{s}': {e}"))?);
        }
        let n = count.unwrap();
        let need = 1usize.checked_add(n.checked_mul(2).ok_or("GNU sparse map too large")?).ok_or("GNU sparse map too large")?;
        if complete >= need {
            let mut vals = text.split(|&b| b == b'\n').take(need).skip(1).map(|tok| {
                let s = std::str::from_utf8(tok).map_err(|e| e.to_string())?;
                s.parse::<u64>().map_err(|e| format!("bad GNU sparse map number '{s}': {e}"))
            });
            let mut map = Vec::with_capacity(n);
            for _ in 0..n {
                let off = vals.next().ok_or("truncated GNU sparse map")??;
                let len = vals.next().ok_or("truncated GNU sparse map")??;
                map.push((off, len));
            }
            return Ok(map);
        }
    }
}

fn write_sparse_file(r: &mut impl Read, out: &mut File, real_size: u64, map: &[(u64, u64)]) -> Result<(), String> {
    let mut last_end = 0u64;
    for &(offset, len) in map {
        if offset < last_end {
            return Err("overlapping or unsorted GNU sparse map".into());
        }
        let end = offset.checked_add(len).ok_or("GNU sparse chunk overflow")?;
        if end > real_size {
            return Err("GNU sparse chunk exceeds declared file size".into());
        }
        if len > 0 {
            out.seek(SeekFrom::Start(offset)).map_err(|e| e.to_string())?;
            let copied = io::copy(&mut r.by_ref().take(len), out).map_err(|e| e.to_string())?;
            if copied != len {
                return Err(format!("short GNU sparse data (expected {len} bytes, got {copied})"));
            }
        }
        last_end = end;
    }
    out.set_len(real_size).map_err(|e| e.to_string())
}

/// Unpacks a tar stream into `dest`. Links are written as copies of their targets (FAT has none, and Windows
/// does not let ordinary users create them).
pub fn untar(stream: impl Read, dest: &Path, strip: usize) -> Result<(), String> {
    let mut archive = tar::Archive::new(stream);
    let mut links = Vec::new();
    for entry in archive.entries().map_err(|e| e.to_string())? {
        let mut entry = entry.map_err(|e| e.to_string())?;
        let kind = entry.header().entry_type();
        if kind == tar::EntryType::GNUSparse {
            let path = entry.path().map_err(|e| e.to_string())?;
            return Err(format!("unsupported legacy GNU sparse entry: {}", path.display()));
        }
        let sparse = if kind.is_file() { parse_gnu_sparse(&mut entry)? } else { None };
        let path = match &sparse {
            Some(GnuSparse::V1 { real_name: Some(name), .. }) | Some(GnuSparse::V0 { real_name: Some(name), .. }) => name.clone(),
            _ => entry.path().map_err(|e| e.to_string())?.into_owned(),
        };
        let Some(rel) = inside(&path, strip) else { continue };
        let target = dest.join(&rel);
        if kind.is_dir() {
            fs::create_dir_all(&target).map_err(|e| e.to_string())?;
        } else if kind.is_file() {
            fs::create_dir_all(target.parent().unwrap()).map_err(|e| e.to_string())?;
            let mut out = File::create(&target).map_err(|e| format!("{}: {e}", target.display()))?;
            match sparse {
                Some(GnuSparse::V1 { real_size, .. }) => {
                    let map = read_sparse_v1_map(&mut entry)?;
                    write_sparse_file(&mut entry, &mut out, real_size, &map)?;
                }
                Some(GnuSparse::V0 { real_size, map, .. }) => {
                    write_sparse_file(&mut entry, &mut out, real_size, &map)?;
                }
                None => {
                    io::copy(&mut entry, &mut out).map_err(|e| e.to_string())?;
                }
            }
        } else if kind.is_symlink() || kind.is_hard_link() {
            let Some(to) = entry.link_name().map_err(|e| e.to_string())? else { continue };
            let base = if kind.is_hard_link() {
                inside(&to, strip).map(|p| dest.join(p))
            } else {
                resolve(rel.parent().unwrap_or(Path::new("")), &to).map(|p| dest.join(p))
            };
            if let Some(source) = base {
                links.push((source, target));
            }
        }
    }
    // a link may point at another link, so go round until nothing more resolves
    loop {
        let before = links.len();
        links.retain(|(source, target)| {
            if !source.exists() {
                return true;
            }
            let _ = fs::create_dir_all(target.parent().unwrap());
            copy_any(source, target).is_err()
        });
        if links.is_empty() || links.len() == before {
            return Ok(());
        }
    }
}

/// `to` seen from `dir`, or None when it leaves the archive's root.
fn resolve(dir: &Path, to: &Path) -> Option<PathBuf> {
    let mut out: Vec<_> = dir.components().map(|c| c.as_os_str().to_owned()).collect();
    for c in to.components() {
        match c {
            Component::Normal(n) => out.push(n.to_owned()),
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop()?;
            }
            _ => return None,
        }
    }
    Some(out.iter().collect())
}

fn copy_any(from: &Path, to: &Path) -> io::Result<()> {
    if from.is_dir() {
        if to.starts_with(from) {
            return Ok(());
        }
        fs::create_dir_all(to)?;
        for e in fs::read_dir(from)? {
            let e = e?;
            copy_any(&e.path(), &to.join(e.file_name()))?;
        }
        Ok(())
    } else {
        fs::copy(from, to).map(|_| ())
    }
}

/// The file ending in `suffix` out of a .deb: an `ar` archive holding data.tar.xz.
pub fn from_deb(deb: &[u8], suffix: &str) -> Result<Vec<u8>, String> {
    if !deb.starts_with(b"!<arch>\n") {
        return Err("not a .deb".into());
    }
    let mut at = 8;
    while at + 60 <= deb.len() {
        let header = &deb[at..at + 60];
        let name = String::from_utf8_lossy(&header[..16]).trim_end().trim_end_matches('/').to_string();
        let size: usize = std::str::from_utf8(&header[48..58]).ok().and_then(|s| s.trim().parse().ok()).ok_or("bad .deb")?;
        let body = deb.get(at + 60..at + 60 + size).ok_or("short .deb")?;
        if name == "data.tar.xz" {
            let mut archive = tar::Archive::new(xz2::read::XzDecoder::new(body));
            for entry in archive.entries().map_err(|e| e.to_string())? {
                let mut entry = entry.map_err(|e| e.to_string())?;
                let path = entry.path().map_err(|e| e.to_string())?.to_string_lossy().into_owned();
                if entry.header().entry_type().is_file() && path.ends_with(suffix) {
                    let mut out = Vec::new();
                    entry.read_to_end(&mut out).map_err(|e| e.to_string())?;
                    return Ok(out);
                }
            }
        }
        at += 60 + size + size % 2;
    }
    Err(format!("no {suffix} in the package"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("gbos-fetch-test-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn pad512(out: &mut Vec<u8>) {
        let rem = out.len() % 512;
        if rem != 0 {
            out.resize(out.len() + (512 - rem), 0);
        }
    }

    fn pax_record(key: &str, val: &str) -> Vec<u8> {
        let rest = format!(" {key}={val}\n");
        let mut total = rest.len() + 1;
        loop {
            let rec = format!("{total}{rest}");
            if rec.len() == total {
                return rec.into_bytes();
            }
            total = rec.len();
        }
    }

    fn push_entry(out: &mut Vec<u8>, path: &str, kind: tar::EntryType, body: &[u8]) {
        let mut h = if kind == tar::EntryType::GNUSparse {
            let mut h = tar::Header::new_gnu();
            let gnu = h.as_gnu_mut().unwrap();
            gnu.set_real_size(body.len() as u64);
            gnu.sparse[0].offset = *b"00000000000\0";
            gnu.sparse[0].numbytes.copy_from_slice(format!("{:011o}\0", body.len()).as_bytes());
            h
        } else {
            tar::Header::new_ustar()
        };
        h.set_path(path).unwrap();
        h.set_entry_type(kind);
        h.set_size(body.len() as u64);
        h.set_mode(0o644);
        h.set_cksum();
        out.extend_from_slice(h.as_bytes());
        out.extend_from_slice(body);
        pad512(out);
    }

    fn finish_tar(out: &mut Vec<u8>) {
        out.resize(out.len() + 1024, 0);
    }

    fn expected_sparse() -> (Vec<u8>, Vec<(u64, Vec<u8>)>) {
        let mut full = vec![0u8; 163840];
        let chunks = vec![
            (0u64, b"HEAD".to_vec()),
            (65536u64, b"MID".to_vec()),
            (131072u64, b"TAIL".to_vec()),
        ];
        for (off, bytes) in &chunks {
            let start = *off as usize;
            full[start..start + bytes.len()].copy_from_slice(bytes);
        }
        (full, chunks)
    }

    #[test]
    fn untar_expands_gnu_sparse_v1() {
        let (want, chunks) = expected_sparse();
        let mut pax = Vec::new();
        for (k, v) in [
            ("GNU.sparse.major", "1"),
            ("GNU.sparse.minor", "0"),
            ("GNU.sparse.name", "i915/fw.bin"),
            ("GNU.sparse.realsize", "163840"),
        ] {
            pax.extend_from_slice(&pax_record(k, v));
        }
        let mut body = format!("{}\n0\n4096\n65536\n4096\n131072\n4096\n163840\n0\n", chunks.len() + 1).into_bytes();
        pad512(&mut body);
        for (_, bytes) in &chunks {
            let mut blk = vec![0u8; 4096];
            blk[..bytes.len()].copy_from_slice(bytes);
            body.extend_from_slice(&blk);
        }
        let mut tar_bytes = Vec::new();
        push_entry(&mut tar_bytes, "i915/PaxHeaders/fw.bin", tar::EntryType::XHeader, &pax);
        push_entry(&mut tar_bytes, "i915/GNUSparseFile.0/fw.bin", tar::EntryType::Regular, &body);
        finish_tar(&mut tar_bytes);

        let dir = temp_dir("sparse-v1");
        untar(&tar_bytes[..], &dir, 0).unwrap();
        assert!(!dir.join("i915/GNUSparseFile.0").exists());
        assert_eq!(fs::read(dir.join("i915/fw.bin")).unwrap(), want);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn untar_expands_gnu_sparse_v1_multiblock_map() {
        let count = 100usize;
        let stride = 2048usize;
        let real_size = count * stride;
        let mut want = vec![0u8; real_size];
        let mut map_text = format!("{count}\n");
        let mut data = Vec::new();
        for i in 0..count {
            let off = i * stride;
            let chunk = [(i & 0xff) as u8; 16];
            want[off..off + chunk.len()].copy_from_slice(&chunk);
            map_text.push_str(&format!("{off}\n{}\n", chunk.len()));
            data.extend_from_slice(&chunk);
        }
        let mut body = map_text.into_bytes();
        assert!(body.len() > 512, "map should span multiple 512-byte blocks");
        pad512(&mut body);
        body.extend_from_slice(&data);

        let realsize = real_size.to_string();
        let mut pax = Vec::new();
        for (k, v) in [
            ("GNU.sparse.major", "1"),
            ("GNU.sparse.minor", "0"),
            ("GNU.sparse.name", "i915/multi.bin"),
            ("GNU.sparse.realsize", realsize.as_str()),
        ] {
            pax.extend_from_slice(&pax_record(k, v));
        }
        let mut tar_bytes = Vec::new();
        push_entry(&mut tar_bytes, "i915/PaxHeaders/multi.bin", tar::EntryType::XHeader, &pax);
        push_entry(&mut tar_bytes, "i915/GNUSparseFile.0/multi.bin", tar::EntryType::Regular, &body);
        finish_tar(&mut tar_bytes);

        let dir = temp_dir("sparse-v1-multi");
        untar(&tar_bytes[..], &dir, 0).unwrap();
        assert_eq!(fs::read(dir.join("i915/multi.bin")).unwrap(), want);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn untar_expands_gnu_sparse_v01() {
        let (want, chunks) = expected_sparse();
        let mut pax = Vec::new();
        for (k, v) in [
            ("GNU.sparse.size", "163840"),
            ("GNU.sparse.numblocks", "4"),
            ("GNU.sparse.name", "i915/fw.bin"),
            ("GNU.sparse.map", "0,4096,65536,4096,131072,4096,163840,0"),
        ] {
            pax.extend_from_slice(&pax_record(k, v));
        }
        let mut body = Vec::new();
        for (_, bytes) in &chunks {
            let mut blk = vec![0u8; 4096];
            blk[..bytes.len()].copy_from_slice(bytes);
            body.extend_from_slice(&blk);
        }
        let mut tar_bytes = Vec::new();
        push_entry(&mut tar_bytes, "i915/PaxHeaders/fw.bin", tar::EntryType::XHeader, &pax);
        push_entry(&mut tar_bytes, "i915/GNUSparseFile.0/fw.bin", tar::EntryType::Regular, &body);
        finish_tar(&mut tar_bytes);

        let dir = temp_dir("sparse-v01");
        untar(&tar_bytes[..], &dir, 0).unwrap();
        assert!(!dir.join("i915/GNUSparseFile.0").exists());
        assert_eq!(fs::read(dir.join("i915/fw.bin")).unwrap(), want);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn untar_expands_gnu_sparse_v00() {
        let (want, chunks) = expected_sparse();
        let mut pax = Vec::new();
        for (k, v) in [
            ("GNU.sparse.size", "163840"),
            ("GNU.sparse.numblocks", "4"),
            ("GNU.sparse.offset", "0"),
            ("GNU.sparse.numbytes", "4096"),
            ("GNU.sparse.offset", "65536"),
            ("GNU.sparse.numbytes", "4096"),
            ("GNU.sparse.offset", "131072"),
            ("GNU.sparse.numbytes", "4096"),
            ("GNU.sparse.offset", "163840"),
            ("GNU.sparse.numbytes", "0"),
        ] {
            pax.extend_from_slice(&pax_record(k, v));
        }
        let mut body = Vec::new();
        for (_, bytes) in &chunks {
            let mut blk = vec![0u8; 4096];
            blk[..bytes.len()].copy_from_slice(bytes);
            body.extend_from_slice(&blk);
        }
        let mut tar_bytes = Vec::new();
        push_entry(&mut tar_bytes, "i915/PaxHeaders/fw.bin", tar::EntryType::XHeader, &pax);
        push_entry(&mut tar_bytes, "i915/fw.bin", tar::EntryType::Regular, &body);
        finish_tar(&mut tar_bytes);

        let dir = temp_dir("sparse-v00");
        untar(&tar_bytes[..], &dir, 0).unwrap();
        assert_eq!(fs::read(dir.join("i915/fw.bin")).unwrap(), want);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn untar_rejects_legacy_gnu_sparse_type() {
        let mut tar_bytes = Vec::new();
        push_entry(&mut tar_bytes, "i915/old.bin", tar::EntryType::GNUSparse, b"data");
        finish_tar(&mut tar_bytes);

        let dir = temp_dir("sparse-legacy");
        let err = untar(&tar_bytes[..], &dir, 0).unwrap_err();
        assert!(err.contains("legacy GNU sparse"), "unexpected error: {err}");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn untar_skips_sparse_path_traversal() {
        let mut pax = Vec::new();
        for (k, v) in [
            ("GNU.sparse.major", "1"),
            ("GNU.sparse.minor", "0"),
            ("GNU.sparse.name", "../escape.bin"),
            ("GNU.sparse.realsize", "4"),
        ] {
            pax.extend_from_slice(&pax_record(k, v));
        }
        let mut body = b"1\n0\n4\n".to_vec();
        pad512(&mut body);
        body.extend_from_slice(b"NOPE");
        let mut tar_bytes = Vec::new();
        push_entry(&mut tar_bytes, "PaxHeaders/escape.bin", tar::EntryType::XHeader, &pax);
        push_entry(&mut tar_bytes, "GNUSparseFile.0/escape.bin", tar::EntryType::Regular, &body);
        finish_tar(&mut tar_bytes);

        let parent = temp_dir("sparse-traversal");
        let dest = parent.join("dest");
        fs::create_dir_all(&dest).unwrap();
        untar(&tar_bytes[..], &dest, 0).unwrap();
        assert!(!parent.join("escape.bin").exists());
        assert!(!dest.join("GNUSparseFile.0").exists());
        let _ = fs::remove_dir_all(&parent);
    }
}
