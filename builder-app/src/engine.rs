//! Everything that is not drawing: finding gbOS86, checking the computer and running ./build.sh.
//! On Windows every command runs inside WSL2; on macOS and Linux it runs in `sh`.
//! It builds standard and persistent images only: it never writes to a disk.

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

/// The choices as build.sh arguments. Only fixed words and a bounded number reach a command line.
pub fn build_args(o: Options) -> Vec<String> {
    let mut a = vec![match o.kind {
        Kind::Installer => "--standard",
        Kind::Portable => "--looper",
    }
    .to_string()];
    a.push("-y".into());
    if o.kind == Kind::Portable {
        a.push("--data-size".into());
        a.push(o.data_gb.clamp(8, 2000).to_string());
    }
    if !o.open_parts {
        a.push("--no-open-source-alpha".into());
    }
    a
}

/// The gbOS86 folder this app sits in, or "-": ~/gbos-x86, cloned on the first build (always so on Windows, inside WSL).
pub fn find_root() -> String {
    if cfg!(windows) {
        return "-".into();
    }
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
    d.join("build.sh").is_file() && d.join("lapis/BUILD").is_file()
}

/// `sh -c SCRIPT` with ARGS as $1.., in WSL on Windows. Arguments are never pasted into the script.
pub(crate) fn shell(script: &str, args: &[String]) -> Command {
    let mut c;
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        c = Command::new("wsl.exe");
        c.args(["-e", "sh"]);
        c.creation_flags(0x0800_0000); // no console window
    }
    #[cfg(not(windows))]
    {
        use std::os::unix::process::CommandExt;
        c = Command::new("sh");
        c.process_group(0); // so Cancel reaches curl and the other children
        // started from Finder or a desktop menu, PATH often lacks where docker lives
        let path = std::env::var("PATH").unwrap_or_default();
        c.env("PATH", format!("{path}:/usr/local/bin:/opt/homebrew/bin"));
    }
    c.arg("-c").arg(script).arg("gbos").args(args).stdin(Stdio::null());
    c
}

const DIR: &str = r#"d=$1; [ "$d" = - ] && d=$HOME/gbos-x86; shift; "#;

#[derive(Clone, Debug)]
pub struct Check {
    pub ok: bool,
    pub name: String,
    pub fix: String,
}

const CHECKS: &str = r#"
for c in git curl python3 tar xz; do command -v $c >/dev/null 2>&1 && echo "ok $c" || echo "no $c"; done
docker info >/dev/null 2>&1 && echo "ok docker" || echo "no docker"
p=$d; [ -d "$p" ] || p=$HOME; echo "free $(df -Pk "$p" | awk 'NR==2 { printf "%d", $4 / 1000000 }')"
"#;

pub fn parse_checks(out: &str) -> Vec<Check> {
    let mut v = Vec::new();
    let mut tools_missing = Vec::new();
    for line in out.lines() {
        let Some((state, what)) = line.trim().split_once(' ') else { continue };
        match (state, what) {
            ("free", n) => {
                let gb: u64 = n.parse().unwrap_or(0);
                v.push(Check { ok: gb >= 36, name: format!("{gb} GB free"), fix: "About 35 GB of free disk is needed.".into() });
            }
            (s, "docker") => {
                let fix = if cfg!(windows) {
                    "Open Docker Desktop, then turn on Settings > Resources > WSL integration."
                } else if cfg!(target_os = "macos") {
                    "Install Docker Desktop from docker.com and open it."
                } else {
                    "Install and start docker, and add yourself to the docker group."
                };
                v.push(Check { ok: s == "ok", name: "Docker running".into(), fix: fix.into() });
            }
            ("no", tool) => tools_missing.push(tool.to_string()),
            _ => {}
        }
    }
    let fix = if tools_missing.is_empty() { String::new() } else { format!("Install: {}", tools_missing.join(", ")) };
    v.insert(0, Check { ok: tools_missing.is_empty(), name: "Command-line tools".into(), fix });
    v
}

pub fn check(root: String) -> Receiver<Vec<Check>> {
    let (tx, rx) = channel();
    thread::spawn(move || {
        let out = shell(&format!("{DIR}{CHECKS}"), &[root]).output();
        let checks = match out {
            Ok(o) if o.status.success() => parse_checks(&String::from_utf8_lossy(&o.stdout)),
            _ => vec![Check {
                ok: false,
                name: if cfg!(windows) { "WSL2 with Ubuntu".into() } else { "A working shell".into() },
                fix: "In an administrator PowerShell run: wsl --install -d Ubuntu".into(),
            }],
        };
        let _ = tx.send(checks);
    });
    rx
}

/// The build prints GBOS_IMAGE=path and GBOS_SHA=hash after a successful run.
const BUILD: &str = r#"
exec 2>&1
[ -f "$d/build.sh" ] || git clone https://github.com/linuxkid473/gbos-x86 "$d" || exit 1
cd "$d" || exit 1
m=$(mktemp) || exit 1
sh build.sh "$@"; rc=$?
if [ $rc = 0 ]; then
  for i in $(find dist -maxdepth 1 -name '*.img' -newer "$m"); do
    echo "GBOS_IMAGE=$d/$i"; [ -f "$i.sha256" ] && echo "GBOS_SHA=$(cut -d' ' -f1 "$i.sha256")"
  done
fi
rm -f "$m"; exit $rc
"#;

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
        let mut args = vec![root.to_string()];
        args.extend(build_args(opts));
        let mut child = shell(&format!("{DIR}{BUILD}"), &args).stdout(Stdio::piped()).stderr(Stdio::null()).spawn()?;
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

/// Takes the complete lines out of `buf`; `\r` marks a redrawn progress meter (curl).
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

/// curl's table of numbers as a sentence; anything else is left as it is.
pub fn readable_meter(line: &str) -> String {
    let f: Vec<&str> = line.split_whitespace().collect();
    if f.len() == 12 && f[0].parse::<u8>().is_ok() {
        let left = if f[10].starts_with('-') { String::new() } else { format!(", {} left", f[10]) };
        return format!("{}% of {}B at {}B/s{left}", f[0], f[1], f[11]);
    }
    line.trim().to_string()
}

/// (how far along, what to say) for a line of build output.
pub fn step_of(line: &str) -> Option<(f32, &'static str)> {
    const STEPS: [(&str, f32, &str); 8] = [
        ("== 1/4", 0.03, "Getting Google's OS (7.7 GB, the long part)"),
        ("== 2/4", 0.62, "Getting busybox"),
        ("== 3/4", 0.65, "Getting drivers and firmware"),
        ("== 4/4", 0.78, "Building the image"),
        ("== super.img", 0.80, "Assembling Android"),
        ("== assembling files", 0.86, "Copying files"),
        ("== image assembly", 0.91, "Writing the image file"),
        ("Done. Flash", 1.0, "Done"),
    ];
    STEPS.iter().find(|s| line.starts_with(s.0)).map(|s| (s.1, s.2))
}

/// The newest built image and its size in bytes.
pub fn newest_image(root: &str) -> Option<(String, u64)> {
    let script = format!("{DIR}{}", r#"cd "$d/dist" 2>/dev/null || exit 0; f=$(ls -t gbOS86-*.img 2>/dev/null | head -n 1); [ -n "$f" ] && echo "$(wc -c < "$f" | tr -d ' ') $d/dist/$f""#);
    let out = shell(&script, &[root.to_string()]).output().ok()?;
    let out = String::from_utf8_lossy(&out.stdout).into_owned();
    let (size, path) = out.trim().split_once(' ')?;
    Some((path.to_string(), size.parse().ok()?))
}

pub fn open_folder(image: &str) {
    let dir = image.rsplit_once('/').map(|p| p.0).unwrap_or(".").to_string();
    let script = if cfg!(windows) {
        r#"explorer.exe "$(wslpath -w "$1")""#
    } else if cfg!(target_os = "macos") {
        r#"open "$1""#
    } else {
        r#"xdg-open "$1""#
    };
    let _ = shell(script, &[dir]).spawn();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn arguments_are_fixed_words_and_a_bounded_number() {
        let o = Options { kind: Kind::Installer, data_gb: 64, open_parts: true };
        assert_eq!(build_args(o), ["--standard", "-y"]);
        let o = Options { kind: Kind::Portable, data_gb: 1, open_parts: false };
        assert_eq!(build_args(o), ["--looper", "-y", "--data-size", "8", "--no-open-source-alpha"]);
    }

    #[test]
    fn progress_meters_and_colours() {
        let mut b = b"10%\r\x1b[1;33mhi\x1b[0m\nrest".to_vec();
        assert_eq!(split_lines(&mut b), [("10%".to_string(), false), ("hi".to_string(), true)]);
        assert_eq!(b, b"rest");
        assert_eq!(step_of("== 3/4 kernel modules: present").unwrap().0, 0.65);
    }

    #[test]
    fn curl_meter() {
        let l = " 42 7398M   42 3107M    0     0  9.8M      0  0:12:34  0:05:17  0:07:17 10.1M";
        assert_eq!(readable_meter(l), "42% of 7398MB at 10.1MB/s, 0:07:17 left");
        assert_eq!(readable_meter("  unpacking"), "unpacking");
    }

    #[test]
    fn checks_are_read() {
        let c = parse_checks("ok git\nno xz\nno docker\nfree 51\n");
        assert_eq!(c.iter().map(|c| c.ok).collect::<Vec<_>>(), [false, false, true]);
        assert_eq!(c[0].fix, "Install: xz");
    }

    #[cfg(unix)]
    #[test]
    fn a_build_reports_its_image() {
        let d = std::env::temp_dir().join(format!("gbos-builder-test-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join("build.sh"), "printf '== 4/4 x\\n'; sleep 1; mkdir -p dist; echo x > dist/t.img; echo 'abc  t.img' > dist/t.img.sha256\n").unwrap();
        let b = Build::start(d.to_str().unwrap(), Options { kind: Kind::Installer, data_gb: 8, open_parts: true }).unwrap();
        let mut lines = Vec::new();
        let ok = loop {
            match b.events.recv().unwrap() {
                Event::Line(l, _) => lines.push(l),
                Event::Exit(ok) => break ok,
            }
        };
        std::fs::remove_dir_all(&d).unwrap();
        assert!(ok, "{lines:?}");
        assert!(lines.iter().any(|l| l.ends_with("/dist/t.img")), "{lines:?}");
        assert!(lines.contains(&"GBOS_SHA=abc".to_string()), "{lines:?}");
    }
}
