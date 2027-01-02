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

/// Unpacks a tar stream into `dest`. Links are written as copies of their targets (FAT has none, and Windows
/// does not let ordinary users create them).
pub fn untar(stream: impl Read, dest: &Path, strip: usize) -> Result<(), String> {
    let mut archive = tar::Archive::new(stream);
    let mut links = Vec::new();
    for entry in archive.entries().map_err(|e| e.to_string())? {
        let mut entry = entry.map_err(|e| e.to_string())?;
        let sparse = sparse_entry(&mut entry)?;
        let path = match &sparse {
            Some((name, _)) => name.clone(),
            None => entry.path().map_err(|e| e.to_string())?.into_owned(),
        };
        let Some(rel) = inside(&path, strip) else { continue };
        let target = dest.join(&rel);
        let kind = entry.header().entry_type();
        if let Some((_, size)) = sparse {
            fs::create_dir_all(target.parent().unwrap()).map_err(|e| e.to_string())?;
            unpack_sparse(&mut entry, &target, size).map_err(|e| format!("{}: {e}", target.display()))?;
        } else if kind.is_dir() {
            fs::create_dir_all(&target).map_err(|e| e.to_string())?;
        } else if kind.is_file() {
            fs::create_dir_all(target.parent().unwrap()).map_err(|e| e.to_string())?;
            let mut out = File::create(&target).map_err(|e| format!("{}: {e}", target.display()))?;
            io::copy(&mut entry, &mut out).map_err(|e| e.to_string())?;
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

/// GNU tar's sparse files in PAX archives (format 1.0): the entry is stored as `.../GNUSparseFile.N/name`, its real
/// name and size are PAX records, and its data starts with a map of the stretches that are not zero. The `tar`
/// crate does not know them. Returns the real name and size.
fn sparse_entry<R: Read>(entry: &mut tar::Entry<R>) -> Result<Option<(PathBuf, u64)>, String> {
    let Some(records) = entry.pax_extensions().map_err(|e| e.to_string())? else { return Ok(None) };
    let (mut name, mut size, mut major, mut old) = (None, None, None, false);
    for record in records {
        let record = record.map_err(|e| e.to_string())?;
        let value = String::from_utf8_lossy(record.value_bytes()).into_owned();
        match record.key_bytes() {
            b"GNU.sparse.name" => name = Some(PathBuf::from(value)),
            b"GNU.sparse.realsize" => size = value.parse::<u64>().ok(),
            b"GNU.sparse.major" => major = Some(value),
            b"GNU.sparse.size" => old = true,
            _ => {}
        }
    }
    match (major.as_deref(), name, size) {
        (Some("1"), Some(name), Some(size)) => Ok(Some((name, size))),
        (None, ..) if !old => Ok(None),
        _ => Err("unsupported sparse file in the archive".into()),
    }
}

/// Writes a sparse 1.0 entry: decimal lines (the number of stretches, then offset and length of each), padding to
/// 512 bytes, then the stretches themselves.
fn unpack_sparse(data: &mut impl Read, target: &Path, size: u64) -> io::Result<()> {
    let bad = || io::Error::new(io::ErrorKind::InvalidData, "bad sparse map");
    let mut used = 0u64;
    let mut number = |data: &mut dyn Read| -> io::Result<u64> {
        let mut value: Option<u64> = None;
        loop {
            let mut byte = [0u8];
            data.read_exact(&mut byte)?;
            used += 1;
            match byte[0] {
                b'\n' => return value.ok_or_else(bad),
                d @ b'0'..=b'9' => {
                    let next = value.unwrap_or(0).checked_mul(10).and_then(|v| v.checked_add((d - b'0') as u64));
                    value = Some(next.ok_or_else(bad)?);
                }
                _ => return Err(bad()),
            }
        }
    };
    let count = number(data)?;
    if count > 1_000_000 {
        return Err(bad());
    }
    let mut map = Vec::new();
    for _ in 0..count {
        let offset = number(data)?;
        let length = number(data)?;
        if offset.checked_add(length).is_none_or(|end| end > size) {
            return Err(bad());
        }
        map.push((offset, length));
    }
    io::copy(&mut data.by_ref().take((512 - used % 512) % 512), &mut io::sink())?;
    let mut out = File::create(target)?;
    out.set_len(size)?;
    for (offset, length) in map {
        out.seek(SeekFrom::Start(offset))?;
        if io::copy(&mut data.by_ref().take(length), &mut out)? != length {
            return Err(bad());
        }
    }
    Ok(())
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

    /// A PAX sparse 1.0 entry, as GNU tar writes one: 2000 bytes with "abc" at 1000, the rest zero.
    #[test]
    fn sparse_files_land_at_their_real_name() {
        let mut builder = tar::Builder::new(Vec::new());
        builder
            .append_pax_extensions([
                ("GNU.sparse.major", b"1".as_slice()),
                ("GNU.sparse.minor", b"0".as_slice()),
                ("GNU.sparse.name", b"top/fw/blob.bin".as_slice()),
                ("GNU.sparse.realsize", b"2000".as_slice()),
            ])
            .unwrap();
        let mut data = b"1\n1000\n3\n".to_vec();
        data.resize(512, 0);
        data.extend_from_slice(b"abc");
        let mut header = tar::Header::new_ustar();
        header.set_size(data.len() as u64);
        header.set_mode(0o644);
        builder.append_data(&mut header, "top/GNUSparseFile.0/blob.bin", data.as_slice()).unwrap();
        let archive = builder.into_inner().unwrap();

        let dir = std::env::temp_dir().join(format!("gbos-sparse-test-{}", std::process::id()));
        untar(archive.as_slice(), &dir, 1).unwrap();
        let out = fs::read(dir.join("fw/blob.bin")).unwrap();
        assert!(!dir.join("GNUSparseFile.0").exists());
        fs::remove_dir_all(&dir).unwrap();
        let mut want = vec![0u8; 2000];
        want[1000..1003].copy_from_slice(b"abc");
        assert_eq!(out, want);
    }
}
