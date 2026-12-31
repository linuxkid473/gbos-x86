//! Everything that is not drawing: checking the computer and running the build (this program again, with --build,
//! see native/). It never writes to a disk.

use crate::native;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{channel, Receiver, Sender};
use std::thread;

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Kind {
    Installer,
    Portable,
}

#[derive(Clone, Copy, Debug)]
pub struct Options {
    pub kind: Kind,
    pub data_gb: u32,
    pub open_parts: bool,
}

/// The choices as `--build` arguments.
pub fn build_args(o: Options, root: &str) -> Vec<String> {
    let mut a = vec!["--build".to_string()];
    a.push(match o.kind {
        Kind::Installer => "--standard".into(),
        Kind::Portable => "--looper".into(),
    });
    if o.kind == Kind::Portable {
        a.push("--data-size".into());
        a.push(o.data_gb.clamp(8, 2000).to_string());
    }
    if !o.open_parts {
        a.push("--no-open-source-alpha".into());
    }
    if root != "-" {
        a.extend(["--repo".into(), root.into()]);
    }
    a
}

/// The gbOS86 checkout this app sits in, or "-": the build downloads the current files itself.
pub fn find_root() -> String {
    let mut starts: Vec<PathBuf> = Vec::new();
    if let Some(p) = std::env::var_os("GBOS_ROOT") {
        starts.push(p.into());
    }
    starts.extend(std::env::current_exe().ok());
    starts.extend(std::env::current_dir().ok());
    for s in starts {
        if let Some(d) = s.ancestors().find(|d| is_gbos(d)) {
            return d.to_string_lossy().into_owned();
        }
    }
    "-".into()
}

fn is_gbos(d: &Path) -> bool {
    d.join("usb/hook.sh").is_file() && d.join("lapis/BUILD").is_file()
}

#[derive(Clone, Debug)]
pub struct Check {
    pub ok: bool,
    pub name: String,
    pub fix: String,
}

/// Google's download, the partitions taken out of it and the image are on disk at the same time.
const NEEDED_GB: u64 = 25;

fn disk_check(free_bytes: u64) -> Check {
    let gb = free_bytes / 1_000_000_000;
    Check { ok: gb >= NEEDED_GB, name: format!("{gb} GB free"), fix: format!("About {NEEDED_GB} GB of free disk is needed.") }
}

pub fn check() -> Vec<Check> {
    let work = native::work_dir();
    if let Err(e) = std::fs::create_dir_all(&work) {
        return vec![Check { ok: false, name: "A folder to work in".into(), fix: format!("{}: {e}", work.display()) }];
    }
    vec![disk_check(fs4::available_space(&work).unwrap_or(0))]
}

pub enum Event {
    /// A finished line, or (false) a progress meter that will be redrawn.
    Line(String, bool),
    Exit(bool),
}

pub struct Build {
    child_id: u32,
    pub events: Receiver<Event>,
}

impl Build {
    pub fn start(root: &str, opts: Options) -> std::io::Result<Build> {
        let mut command = Command::new(std::env::current_exe()?);
        command.args(build_args(opts, root)).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            command.creation_flags(0x0800_0000); // no console window
        }
        #[cfg(unix)]
        {
            use std::os::unix::process::CommandExt;
            command.process_group(0); // so Cancel reaches anything it started
        }
        let mut child = command.spawn()?;
        let child_id = child.id();
        let (tx, rx) = channel();
        thread::spawn(move || pump(&mut child, tx));
        Ok(Build { child_id, events: rx })
    }

    pub fn cancel(&self) {
        let (program, args) = if cfg!(windows) {
            ("taskkill", vec!["/T".to_string(), "/F".into(), "/PID".into(), self.child_id.to_string()])
        } else {
            ("kill", vec!["-TERM".to_string(), "--".into(), format!("-{}", self.child_id)])
        };
        let _ = Command::new(program).args(args).status();
    }
}

fn pump(child: &mut Child, tx: Sender<Event>) {
    let mut out = child.stdout.take().expect("piped");
    let mut buf = Vec::new();
    let mut chunk = [0u8; 4096];
    while let Ok(n) = out.read(&mut chunk) {
        if n == 0 {
            break;
        }
        buf.extend_from_slice(&chunk[..n]);
        for (line, done) in split_lines(&mut buf) {
            let _ = tx.send(Event::Line(line, done));
        }
    }
    if !buf.is_empty() {
        let _ = tx.send(Event::Line(clean(&buf), true));
    }
    let ok = child.wait().map(|s| s.success()).unwrap_or(false);
    let _ = tx.send(Event::Exit(ok));
}

/// Takes the complete lines out of `buf`; `\r` marks a redrawn progress meter.
pub fn split_lines(buf: &mut Vec<u8>) -> Vec<(String, bool)> {
    let mut out = Vec::new();
    while let Some(i) = buf.iter().position(|&b| b == b'\n' || b == b'\r') {
        let line: Vec<u8> = buf.drain(..=i).collect();
        out.push((clean(&line[..i]), line[i] == b'\n'));
    }
    out
}

fn clean(bytes: &[u8]) -> String {
    let mut out = String::new();
    let mut chars = std::str::from_utf8(bytes).map(str::to_string).unwrap_or_else(|_| String::from_utf8_lossy(bytes).into_owned()).chars().collect::<Vec<_>>().into_iter();
    while let Some(c) = chars.next() {
        if c == '\u{1b}' {
            for d in chars.by_ref() {
                if d.is_ascii_alphabetic() {
                    break;
                }
            }
        } else {
            out.push(c);
        }
    }
    out.trim_end().to_string()
}

/// (how far along, what to say) for a line of build output.
pub fn step_of(line: &str) -> Option<(f32, &'static str)> {
    const STEPS: [(&str, f32, &str); 9] = [
        ("== getting gbOS86", 0.02, "Getting gbOS86"),
        ("== 1/4", 0.03, "Getting Google's OS (7.7 GB, the long part)"),
        ("== 2/4", 0.62, "Getting busybox"),
        ("== 3/4", 0.65, "Getting drivers and firmware"),
        ("== 4/4", 0.78, "Building the image"),
        ("== assembling files", 0.80, "Collecting the files"),
        ("== image assembly", 0.84, "Writing the image file"),
        ("== checksum", 0.95, "Checking the image"),
        ("Done. Flash", 1.0, "Done"),
    ];
    STEPS.iter().find(|s| line.starts_with(s.0)).map(|s| (s.1, s.2))
}

/// The newest built image and its size in bytes.
pub fn newest_image() -> Option<(String, u64)> {
    std::fs::read_dir(native::work_dir().join("dist"))
        .ok()?
        .filter_map(Result::ok)
        .filter(|e| e.path().extension().is_some_and(|x| x == "img"))
        .filter_map(|e| Some((e.metadata().ok()?, e.path())))
        .max_by_key(|(m, _)| m.modified().ok())
        .map(|(m, p)| (p.to_string_lossy().into_owned(), m.len()))
}

pub fn open_folder(image: &str) {
    let Some(dir) = Path::new(image).parent() else { return };
    let program = if cfg!(windows) {
        "explorer.exe"
    } else if cfg!(target_os = "macos") {
        "open"
    } else {
        "xdg-open"
    };
    let _ = Command::new(program).arg(dir).spawn();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_build_accepts_what_the_window_passes() {
        let o = Options { kind: Kind::Portable, data_gb: 1, open_parts: false };
        let a = build_args(o, "/x/y");
        assert_eq!(a, ["--build", "--looper", "--data-size", "8", "--no-open-source-alpha", "--repo", "/x/y"]);
        let r = native::Request::parse(&a[1..]).unwrap();
        assert!(r.portable && !r.open_parts && r.data_gb == 8 && r.repo.is_some());
        let o = Options { kind: Kind::Installer, data_gb: 64, open_parts: true };
        assert_eq!(build_args(o, "-"), ["--build", "--standard"]);
    }

    #[test]
    fn progress_meters_and_colours() {
        let mut b = b"10%\r\x1b[1;33mhi\x1b[0m\nrest".to_vec();
        assert_eq!(split_lines(&mut b), [("10%".to_string(), false), ("hi".to_string(), true)]);
        assert_eq!(b, b"rest");
        assert_eq!(step_of("== 3/4 kernel modules and firmware").unwrap().0, 0.65);
    }

    #[test]
    fn disk_space() {
        assert!(!disk_check(20_000_000_000).ok);
        assert!(disk_check(30_000_000_000).ok);
    }
}
