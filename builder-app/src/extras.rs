//! Windows preflight (will the laptop boot it?) and the bug report bundle from a stick's logs.

use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use crate::engine::Check;

/// Warnings about this PC, for people who install next to the Windows they are building on. Empty elsewhere.
pub fn windows_preflight() -> Vec<Check> {
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        let out = std::process::Command::new("powershell.exe")
            .args([
                "-NoProfile",
                "-NonInteractive",
                "-Command",
                r#"Get-CimInstance Win32_SCSIController, Win32_IDEController | ForEach-Object { 'ctl ' + $_.Name }
$v = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -ErrorAction SilentlyContinue).UEFISecureBootEnabled
'sb ' + $v"#,
            ])
            .creation_flags(0x0800_0000)
            .output();
        return out.map(|o| parse_preflight(&String::from_utf8_lossy(&o.stdout))).unwrap_or_default();
    }
    #[allow(unreachable_code)]
    Vec::new()
}

#[cfg_attr(not(windows), allow(dead_code))]
pub fn parse_preflight(out: &str) -> Vec<Check> {
    let raid = out.lines().filter_map(|l| l.trim().strip_prefix("ctl ")).any(|n| {
        let n = n.to_ascii_uppercase();
        n.contains("RAID") || n.contains("RST") || n.contains("VMD")
    });
    let secure = out.lines().any(|l| l.trim() == "sb 1");
    vec![
        Check {
            ok: !raid,
            name: if raid { "Disk mode: RAID/RST".into() } else { "Disk mode: AHCI".into() },
            fix: "To install on this PC the firmware must use AHCI. Switching can stop Windows booting: search \"switch to AHCI without reinstalling Windows\" first.".into(),
        },
        Check {
            ok: !secure,
            name: if secure { "Secure Boot is on".into() } else { "Secure Boot is off".into() },
            fix: "gbOS86 needs it off. Get your BitLocker recovery key first. Next to Windows, run Setup-Boot-Menu.bat from the stick after installing.".into(),
        },
    ]
}

/// The newest gbos/logs/boot-N of any stick that is plugged in.
pub fn newest_boot() -> Option<PathBuf> {
    let mut mounts: Vec<PathBuf> = Vec::new();
    if cfg!(windows) {
        mounts.extend(('D'..='Z').map(|c| PathBuf::from(format!("{c}:\\"))));
    } else {
        for base in ["/Volumes", "/media", "/run/media", "/mnt"] {
            for d in fs::read_dir(base).into_iter().flatten().flatten() {
                mounts.push(d.path());
                mounts.extend(fs::read_dir(d.path()).into_iter().flatten().flatten().map(|e| e.path()));
            }
        }
    }
    mounts.iter().filter_map(|m| newest_in(&m.join("gbos/logs"))).max_by_key(|b| b.1).map(|b| b.0)
}

fn newest_in(logs: &Path) -> Option<(PathBuf, std::time::SystemTime)> {
    let boots = fs::read_dir(logs).ok()?.flatten().filter(|e| e.file_name().to_string_lossy().starts_with("boot-"));
    boots.filter_map(|e| Some((e.path(), e.path().join("hwdetect.txt").metadata().ok()?.modified().ok()?))).max_by_key(|b| b.1)
}

fn crc32(data: &[u8]) -> u32 {
    !data.iter().fold(!0u32, |mut c, &b| {
        c ^= b as u32;
        for _ in 0..8 {
            c = if c & 1 == 1 { c >> 1 ^ 0xedb8_8320 } else { c >> 1 };
        }
        c
    })
}

/// A plain (uncompressed) zip, so no archive library or tool is needed.
pub fn zip(out: &mut impl Write, files: &[(String, Vec<u8>)]) -> io::Result<()> {
    let (mut offset, mut central) = (0u32, Vec::new());
    for (name, data) in files {
        let (crc, len, n) = (crc32(data), data.len() as u32, name.len() as u16);
        let mut common = Vec::new();
        for v in [20u16, 0, 0, 0, 0x21] {
            common.extend(v.to_le_bytes());
        }
        for v in [crc, len, len] {
            common.extend(v.to_le_bytes());
        }
        common.extend(n.to_le_bytes());
        common.extend(0u16.to_le_bytes());

        out.write_all(&0x0403_4b50u32.to_le_bytes())?;
        out.write_all(&common)?;
        out.write_all(name.as_bytes())?;
        out.write_all(data)?;

        central.extend(0x0201_4b50u32.to_le_bytes());
        central.extend(20u16.to_le_bytes());
        central.extend(&common);
        central.extend([0u8; 10]); // comment length, disk, attributes
        central.extend(offset.to_le_bytes());
        central.extend(name.as_bytes());
        offset += 30 + n as u32 + len;
    }
    out.write_all(&central)?;
    out.write_all(&0x0605_4b50u32.to_le_bytes())?;
    let count = files.len() as u16;
    for v in [0, 0, count, count] {
        out.write_all(&v.to_le_bytes())?;
    }
    out.write_all(&(central.len() as u32).to_le_bytes())?;
    out.write_all(&offset.to_le_bytes())?;
    out.write_all(&0u16.to_le_bytes())
}

/// Zips hwdetect.txt (or, if asked, every file of that boot) to the home folder. Nothing is uploaded.
pub fn bundle(boot: &Path, everything: bool) -> io::Result<PathBuf> {
    let mut files = Vec::new();
    for e in fs::read_dir(boot)?.flatten() {
        let name = e.file_name().to_string_lossy().into_owned();
        let meta = e.metadata()?;
        if meta.is_file() && meta.len() < 20_000_000 && (everything || name == "hwdetect.txt") {
            files.push((name, fs::read(e.path())?));
        }
    }
    let home = std::env::var_os(if cfg!(windows) { "USERPROFILE" } else { "HOME" }).map(PathBuf::from).unwrap_or_default();
    let path = home.join("gbos86-report.zip");
    zip(&mut fs::File::create(&path)?, &files)?;
    Ok(path)
}

pub const ISSUE_URL: &str = "https://github.com/linuxkid473/gbos-x86/issues/new?title=Laptop%20report%3A%20&body=Laptop%20model%3A%0AWhat%20happened%3A%0A%0A%28Attach%20gbos86-report.zip%20from%20your%20home%20folder.%29";

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preflight_flags_raid_and_secure_boot() {
        let c = parse_preflight("ctl Intel(R) RST VROC\nsb 1\n");
        assert!(!c[0].ok && !c[1].ok);
        let c = parse_preflight("ctl Standard NVM Express Controller\nsb 0\n");
        assert!(c[0].ok && c[1].ok);
    }

    #[test]
    fn zip_is_well_formed() {
        assert_eq!(crc32(b"123456789"), 0xcbf4_3926);
        let dir = std::env::temp_dir().join(format!("gbos-zip-{}.zip", std::process::id()));
        zip(&mut fs::File::create(&dir).unwrap(), &[("a.txt".into(), b"hello".to_vec())]).unwrap();
        #[cfg(unix)]
        assert!(std::process::Command::new("unzip").arg("-tqq").arg(&dir).status().unwrap().success());
        fs::remove_file(dir).unwrap();
    }
}
