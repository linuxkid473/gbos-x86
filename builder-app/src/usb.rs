//! Writing the image to a USB stick. This erases a disk, so:
//! only disks the system reports as external USB (never the boot disk) are listed, the page makes you confirm the exact one,
//! and the privileged script checks bus and size again right before writing, in case the disk numbers moved.

use std::process::{Command, Stdio};


/// Bigger than this is a backup drive, not a stick: not offered.
const LARGEST: u64 = 1_100_000_000_000;

#[derive(Clone, Debug, PartialEq)]
pub struct Disk {
    /// "disk4" (macOS), "sdb" (Linux) or "2" (Windows).
    pub id: String,
    pub name: String,
    pub bytes: u64,
}

fn usable(d: &Disk) -> bool {
    let id_ok = !d.id.is_empty() && d.id.len() <= 12 && d.id.chars().all(|c| c.is_ascii_alphanumeric());
    id_ok && d.bytes > 0 && d.bytes <= LARGEST
}

#[cfg(windows)]
fn powershell(script: &str) -> Command {
    use std::os::windows::process::CommandExt;
    let mut c = Command::new("powershell.exe");
    c.args(["-NoProfile", "-NonInteractive", "-Command", script]).creation_flags(0x0800_0000).stdin(Stdio::null());
    c
}

fn output(mut c: Command) -> String {
    c.stdin(Stdio::null()).output().map(|o| String::from_utf8_lossy(&o.stdout).into_owned()).unwrap_or_default()
}

/// One `diskutil info` text to a disk, if it is an external, removable USB disk.
pub fn parse_diskutil(id: &str, info: &str) -> Option<Disk> {
    let field = |k: &str| info.lines().find_map(|l| l.trim().strip_prefix(k).map(str::trim));
    // "Fixed" media are external hard drives and SSDs: somebody's data, not a stick
    if field("Protocol:") != Some("USB") || field("Device Location:") != Some("External") || field("Virtual:") == Some("Yes") || field("Removable Media:") != Some("Removable") {
        return None;
    }
    let bytes = field("Disk Size:")?.split_once('(')?.1.split_whitespace().next()?.parse().ok()?;
    let name = field("Device / Media Name:").unwrap_or("USB disk").to_string();
    Some(Disk { id: id.into(), name, bytes })
}

/// `lsblk -dnbP -o NAME,TRAN,RM,SIZE,MODEL` output to the USB disks.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn parse_lsblk(out: &str) -> Vec<Disk> {
    out.lines()
        .filter_map(|l| {
            let field = |k: &str| l.split_once(&format!("{k}=\""))?.1.split_once('"').map(|p| p.0.trim().to_string());
            if field("TRAN")? != "usb" || field("RM")? != "1" {
                return None;
            }
            let name = field("MODEL").filter(|m| !m.is_empty()).unwrap_or_else(|| "USB disk".into());
            Some(Disk { id: field("NAME")?, name, bytes: field("SIZE")?.parse().ok()? })
        })
        .collect()
}

pub fn list() -> Vec<Disk> {
    let mut disks: Vec<Disk> = Vec::new();
    #[cfg(target_os = "macos")]
    {
        let mut c = Command::new("diskutil");
        c.args(["list", "external", "physical"]);
        for line in output(c).lines() {
            let Some(id) = line.strip_prefix("/dev/").and_then(|l| l.split_whitespace().next()) else { continue };
            let mut c = Command::new("diskutil");
            c.arg("info").arg(format!("/dev/{id}"));
            disks.extend(parse_diskutil(id, &output(c)));
        }
    }
    #[cfg(target_os = "linux")]
    {
        let mut c = Command::new("lsblk");
        c.args(["-dnbP", "-o", "NAME,TRAN,RM,SIZE,MODEL"]);
        for d in parse_lsblk(&output(c)) {
            let mut c = Command::new("lsblk");
            c.args(["-nro", "MOUNTPOINT"]).arg(format!("/dev/{}", d.id));
            // a system running from a USB disk must not offer to erase itself
            if !output(c).lines().any(|m| m == "/" || m.starts_with("/boot") || m == "/home") {
                disks.push(d);
            }
        }
    }
    #[cfg(windows)]
    {
        let out = output(powershell(
            "Get-Disk | Where-Object { $_.BusType -eq 'USB' -and -not $_.IsBoot -and -not $_.IsSystem } | ForEach-Object { '{0}|{1}|{2}' -f $_.Number, $_.Size, $_.FriendlyName }",
        ));
        disks.extend(out.lines().filter_map(|l| {
            let mut f = l.trim().splitn(3, '|');
            let id = f.next()?.to_string();
            let bytes = f.next()?.parse().ok()?;
            Some(Disk { id, bytes, name: f.next()?.to_string() })
        }));
    }
    disks.retain(usable);
    // Windows does not say which USB disks are removable sticks, so large ones are left out
    if cfg!(windows) {
        disks.retain(|d| d.bytes <= 260_000_000_000);
    }
    disks
}

#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
const MAC: &str = r#"
set -e
i=$(diskutil info "/dev/$1")
echo "$i" | grep -Eq 'Protocol: +USB$'
echo "$i" | grep -Eq 'Device Location: +External$'
echo "$i" | grep -Eq 'Removable Media: +Removable$'
echo "$i" | grep -Fq "($2 Bytes)"
diskutil unmountDisk "/dev/$1"
dd if="$3" of="/dev/r$1" bs=4m
sync
# The stick is written from here on. macOS mounts the new volumes at once and can then refuse to eject while something
# reads them, so try again, and never report a failed eject as a failed write.
for t in 1 2 3 4 5; do
  if diskutil eject "/dev/$1" >/dev/null 2>&1; then exit 0; fi
  sleep 3
  diskutil unmountDisk force "/dev/$1" >/dev/null 2>&1 || true
done
echo NOT-EJECTED
"#;

#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
const LINUX: &str = r#"
set -e
[ "$(lsblk -dno TRAN "/dev/$1" | tr -d ' ')" = usb ]
[ "$(lsblk -dnbo SIZE "/dev/$1" | tr -d ' ')" = "$2" ]
for p in $(lsblk -nro NAME "/dev/$1"); do umount "/dev/$p" 2>/dev/null || true; done
! lsblk -nro MOUNTPOINT "/dev/$1" | grep -q .
dd if="$3" of="/dev/$1" bs=4M conv=fsync
sync
"#;

/// Windows: an elevated PowerShell that clears the disk and copies the image to \\.\PhysicalDriveN.
pub fn windows_script(number: u32, bytes: u64, image: &str) -> String {
    let image = image.replace('\'', "''");
    format!(
        r#"$ErrorActionPreference = 'Stop'
try {{
  $d = Get-Disk -Number {number}
  if ($d.BusType -ne 'USB' -or $d.IsBoot -or $d.IsSystem -or $d.Size -ne {bytes}) {{ exit 3 }}
  $src = [IO.File]::OpenRead('{image}')
  if ($src.Length -gt $d.Size) {{ exit 4 }}
  if ($d.PartitionStyle -ne 'RAW') {{ Clear-Disk -Number {number} -RemoveData -RemoveOEM -Confirm:$false }}
  Add-Type -Name N -Namespace W -MemberDefinition '[DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)] public static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFile(string n, uint a, uint s, IntPtr p, uint c, uint f, IntPtr t);'
  $h = [W.N]::CreateFile('\\.\PhysicalDrive{number}', 0x40000000, 3, [IntPtr]::Zero, 3, 0, [IntPtr]::Zero)
  if ($h.IsInvalid) {{ exit 5 }}
  $dst = New-Object IO.FileStream($h, [IO.FileAccess]::Write)
  $buf = New-Object byte[] 4194304
  while (($n = $src.Read($buf, 0, $buf.Length)) -gt 0) {{
    $pad = [int]([math]::Ceiling($n / 512) * 512)
    $dst.Write($buf, 0, $pad)
  }}
  $dst.Flush(); $dst.Close(); $src.Close()
  Update-HostStorageCache
  exit 0
}} catch {{ exit 1 }}
"#
    )
}

#[cfg_attr(not(windows), allow(dead_code))]
pub fn base64_utf16(s: &str) -> String {
    const T: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let data: Vec<u8> = s.encode_utf16().flat_map(u16::to_le_bytes).collect();
    let mut out = String::new();
    for c in data.chunks(3) {
        let n = (c[0] as u32) << 16 | (*c.get(1).unwrap_or(&0) as u32) << 8 | *c.get(2).unwrap_or(&0) as u32;
        for i in 0..4 {
            out.push(if i <= c.len() { T[(n >> (18 - 6 * i) & 63) as usize] as char } else { '=' });
        }
    }
    out
}

/// Blocks until written; Ok(false) when the stick is written but could not be ejected. The system asks for the administrator password itself; the app never sees it.
pub fn write(disk: &Disk, image: &str) -> Result<bool, String> {
    if !usable(disk) {
        return Err("That disk cannot be written.".into());
    }
    let size = disk.bytes.to_string();
    let mut c;
    if cfg!(target_os = "macos") {
        c = Command::new("osascript");
        c.args(["-e", "on run a"]).args([
            "-e",
            r#"do shell script "/bin/sh -c " & quoted form of item 1 of a & " w " & quoted form of item 2 of a & " " & quoted form of item 3 of a & " " & quoted form of item 4 of a with administrator privileges"#,
        ]);
        c.args(["-e", "end run", "--", MAC, &disk.id, &size, image]);
    } else if cfg!(windows) {
        let number: u32 = disk.id.parse().map_err(|_| "bad disk number")?;
        let inner = base64_utf16(&windows_script(number, disk.bytes, image));
        let outer = format!(
            "$p = Start-Process powershell.exe -Verb RunAs -WindowStyle Hidden -Wait -PassThru -ArgumentList '-NoProfile','-EncodedCommand','{inner}'; exit $p.ExitCode"
        );
        c = Command::new("powershell.exe");
        c.args(["-NoProfile", "-NonInteractive", "-Command", &outer]);
    } else {
        c = Command::new("pkexec");
        c.args(["sh", "-c", LINUX, "w", &disk.id, &size, image]);
    }
    let out = c.stdin(Stdio::null()).output().map_err(|e| e.to_string())?;
    if out.status.success() {
        return Ok(!String::from_utf8_lossy(&out.stdout).contains("NOT-EJECTED"));
    }
    let why = String::from_utf8_lossy(&out.stderr);
    let why = why.trim().lines().last().unwrap_or("").chars().take(160).collect::<String>();
    Err(if why.is_empty() {
        format!("Writing failed (code {}). The disk may have changed, or permission was refused.", out.status.code().unwrap_or(-1))
    } else {
        why
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const STICK: &str = "   Device / Media Name:      SanDisk 3.2Gen1\n   Protocol:                 USB\n   Disk Size:                30.8 GB (30784094208 Bytes) (exactly ...)\n   Device Location:          External\n   Virtual:                  No\n   Removable Media:          Removable\n";

    #[test]
    fn only_external_usb_disks() {
        assert_eq!(parse_diskutil("disk4", STICK).unwrap().bytes, 30784094208);
        assert!(parse_diskutil("disk0", &STICK.replace("External", "Internal")).is_none());
        assert!(parse_diskutil("disk5", &STICK.replace("Removable\n", "Fixed\n")).is_none());
        assert!(parse_diskutil("disk5", &STICK.replace("Protocol:                 USB", "Protocol: Apple Fabric")).is_none());
        let l = "NAME=\"nvme0n1\" TRAN=\"nvme\" RM=\"0\" SIZE=\"512\" MODEL=\"ssd\"\nNAME=\"sdb\" TRAN=\"usb\" RM=\"1\" SIZE=\"64\" MODEL=\"Stick \"\n";
        assert_eq!(parse_lsblk(l), [Disk { id: "sdb".into(), name: "Stick".into(), bytes: 64 }]);
    }

    #[test]
    fn strange_disks_are_refused() {
        let d = |id: &str, bytes| Disk { id: id.into(), name: String::new(), bytes };
        assert!(!usable(&d("sda; rm", 1)));
        assert!(!usable(&d("sdb", 4_000_000_000_000)));
        assert!(write(&d("../x", 1), "i.img").is_err());
    }

    #[test]
    fn encoded_command() {
        assert_eq!(base64_utf16("hi"), "aABpAA==");
        assert!(windows_script(2, 5, "a'b").contains("'a''b'"));
    }

    /// Runs the Mac script with stand-ins for diskutil, dd and friends.
    #[cfg(unix)]
    fn mac_script(eject: &str) -> std::process::Output {
        let stubs = format!(
            "diskutil() {{ case $1 in info) printf 'Protocol: USB\\nDevice Location: External\\nRemovable Media: Removable\\n(5 Bytes)\\n';; eject) {eject};; esac; }}; dd() {{ :; }}; sync() {{ :; }}; sleep() {{ :; }}"
        );
        Command::new("sh").args(["-c", &format!("{stubs}\n{MAC}"), "w", "disk9", "5", "i.img"]).output().unwrap()
    }

    #[cfg(unix)]
    #[test]
    fn a_failed_eject_is_not_a_failed_write() {
        let ejected = mac_script("true");
        assert!(ejected.status.success() && ejected.stdout.is_empty());
        let stuck = mac_script("false");
        assert!(stuck.status.success());
        assert_eq!(stuck.stdout, b"NOT-EJECTED\n");
    }

    #[test]
    fn scripts_are_valid_shell() {
        for s in [MAC, LINUX] {
            #[cfg(unix)]
            assert!(Command::new("sh").args(["-n", "-c", s]).status().unwrap().success());
        }
    }
}
