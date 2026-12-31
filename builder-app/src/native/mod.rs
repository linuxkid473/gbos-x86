//! Builds the flashable image with nothing but this program: no Docker, shell, Python, git or WSL.
//! It does what ./build.sh and tools/make_gbos86_image.sh do, and reads the download pins and the list of files
//! from those scripts, so there is one place to change them. Run in a process of its own (`--build`).

mod android;
mod disk;
mod ext4;
mod fat32;
mod fetch;
mod secureboot;

use disk::{Disk, Partition, Source, MIB};
use fat32::Node;
use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::path::{Path, PathBuf};

const SOURCE_URL: &str = "https://github.com/linuxkid473/gbos-x86/archive/refs/heads/main.tar.gz";
const DEBIAN: &str = "https://deb.debian.org/debian";

type Tree = BTreeMap<String, Node>;
type Result<T> = std::result::Result<T, String>;

/// Bytes that differ on every run, for disk and file system identifiers.
fn random<const N: usize>() -> [u8; N] {
    let mut out = [0; N];
    getrandom::getrandom(&mut out).expect("the system has no random numbers");
    out
}

pub fn work_dir() -> PathBuf {
    let home = std::env::var_os(if cfg!(windows) { "USERPROFILE" } else { "HOME" }).map(PathBuf::from).unwrap_or_else(|| ".".into());
    std::env::var_os("GBOS_WORK").map(PathBuf::from).unwrap_or_else(|| home.join("gbos86-builder"))
}

pub struct Request {
    pub portable: bool,
    pub data_gb: u32,
    pub open_parts: bool,
    /// A gbOS86 checkout to build from; None downloads the current one.
    pub repo: Option<PathBuf>,
    pub work: PathBuf,
}

impl Request {
    pub fn parse(args: &[String]) -> Result<Request> {
        let mut r = Request { portable: false, data_gb: 64, open_parts: true, repo: None, work: work_dir() };
        let mut it = args.iter();
        while let Some(a) = it.next() {
            let mut value = || it.next().cloned().ok_or(format!("{a} needs a value"));
            match a.as_str() {
                "--standard" => r.portable = false,
                "--looper" => r.portable = true,
                "--data-size" => r.data_gb = value()?.parse().map_err(|_| "--data-size needs a number")?,
                "--no-open-source-alpha" => r.open_parts = false,
                "--repo" => r.repo = Some(value()?.into()),
                "--work" => r.work = value()?.into(),
                "-y" => {}
                _ => return Err(format!("unknown option {a}")),
            }
        }
        r.data_gb = r.data_gb.clamp(1, 2000);
        Ok(r)
    }
}

/// `NAME=value` assignments of build.sh (several per line, `$OTHER` expanded).
fn shell_vars(text: &str) -> HashMap<String, String> {
    let mut vars: HashMap<String, String> = HashMap::new();
    for line in text.lines() {
        let line = line.split(" #").next().unwrap_or("").trim_end();
        for part in line.split(';') {
            let Some((name, value)) = part.trim().split_once('=') else { continue };
            if name.is_empty() || !name.bytes().all(|b| b.is_ascii_uppercase() || b == b'_') || value.contains(char::is_whitespace) && !value.starts_with('"') {
                continue;
            }
            let mut value = value.trim_matches('"').to_string();
            if let Some(rest) = value.strip_prefix('$') {
                value = vars.get(rest).cloned().unwrap_or(value);
            }
            vars.entry(name.to_string()).or_insert(value);
        }
    }
    vars
}

/// The words of a `for x in a b c; do` line of the image script.
fn loop_words(script: &str, start: &str) -> Result<Vec<String>> {
    let line = script.lines().find_map(|l| l.strip_prefix(start)).ok_or(format!("make_gbos86_image.sh has no '{start}' line"))?;
    Ok(line.split(';').next().unwrap_or("").split_whitespace().map(str::to_string).collect())
}

/// A folder on this computer as a tree. Links are followed.
fn tree_of(dir: &Path) -> std::io::Result<Tree> {
    let mut out = Tree::new();
    for entry in fs::read_dir(dir)? {
        let path = entry?.path();
        let name = path.file_name().unwrap().to_string_lossy().into_owned();
        if name == "__pycache__" || name == ".DS_Store" {
            continue;
        }
        let Ok(meta) = fs::metadata(&path) else { continue }; // a link to nothing
        let node = if meta.is_dir() { Node::Dir(tree_of(&path)?) } else { Node::File(Source::File(path, meta.len())) };
        out.insert(name, node);
    }
    Ok(out)
}

fn merge(into: &mut Tree, from: Tree) {
    for (name, node) in from {
        match (into.get_mut(&name), node) {
            (Some(Node::Dir(a)), Node::Dir(b)) => merge(a, b),
            (_, node) => {
                into.insert(name, node);
            }
        }
    }
}

fn subdir<'a>(tree: &'a mut Tree, path: &str) -> &'a mut Tree {
    path.split('/').fold(tree, |t, name| match t.entry(name.to_string()).or_insert_with(|| Node::Dir(Tree::new())) {
        Node::Dir(d) => d,
        Node::File(_) => unreachable!("{name} is a file"),
    })
}

fn file(bytes: impl Into<Vec<u8>>) -> Node {
    Node::File(Source::Bytes(bytes.into()))
}

/// Sets `KEY=value` in gbos.cfg text, adding it when it is not there.
fn set_cfg(cfg: &str, key: &str, value: &str) -> String {
    let prefix = format!("{key}=");
    let new = format!("{key}={value}");
    if cfg.lines().any(|l| l.starts_with(&prefix)) {
        cfg.lines().map(|l| if l.starts_with(&prefix) { new.as_str() } else { l }).map(|l| format!("{l}\n")).collect()
    } else {
        format!("{cfg}\n# Set for this image\n{new}\n")
    }
}

/// The kernel's release, which the module folder is named after.
fn kernel_release(kernel: &[u8]) -> Option<String> {
    const TAG: &[u8] = b"-gbos-whl";
    for i in kernel.windows(TAG.len()).enumerate().filter(|(_, w)| *w == TAG).map(|(i, _)| i) {
        let mut start = i;
        while start > 0 && (kernel[start - 1].is_ascii_digit() || kernel[start - 1] == b'.') {
            start -= 1;
        }
        let mut end = i + TAG.len();
        if kernel.get(end) == Some(&b'+') {
            end += 1;
        }
        if start < i && kernel.get(end..end + 2) == Some(b" (") {
            return Some(String::from_utf8_lossy(&kernel[start..end]).into_owned());
        }
    }
    None
}

fn say(step: &str) {
    println!("\n== {step}");
}

fn read(path: &Path) -> Result<String> {
    fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))
}

/// The gbOS86 files: the folder asked for, or a fresh download of main.
fn source(r: &Request) -> Result<PathBuf> {
    if let Some(repo) = &r.repo {
        return Ok(repo.clone());
    }
    say("getting gbOS86");
    let dir = r.work.join("source");
    let new = r.work.join("source.new");
    let _ = fs::remove_dir_all(&new);
    let tar = r.work.join("source.tar.gz");
    let _ = fs::remove_file(&tar);
    fetch::download(SOURCE_URL, &tar, None)?;
    fetch::untar(flate2::read::GzDecoder::new(fs::File::open(&tar).map_err(|e| e.to_string())?), &new, 1)?;
    let _ = fs::remove_dir_all(&dir);
    fs::rename(&new, &dir).map_err(|e| e.to_string())?;
    let _ = fs::remove_file(&tar);
    Ok(dir)
}

fn partitions(repo: &Path, work: &Path) -> Result<PathBuf> {
    let build = shell_vars(&read(&repo.join("lapis/BUILD"))?);
    let url = build.get("URL").ok_or("lapis/BUILD has no URL")?;
    let pins = android::pins(&read(&repo.join("lapis/parts.sha256"))?);
    let present = |dir: &Path| android::PARTS.iter().all(|n| {
        let size = fs::metadata(dir.join(format!("{n}.img"))).map(|m| m.len()).ok();
        size.is_some() && size == pins.iter().find(|p| p.2 == *n).map(|p| p.1)
    });
    for dir in [repo.join("lapis/parts"), work.join("parts")] {
        if present(&dir) {
            say("1/4 Google's OS image: already here, checking it");
            android::check(&dir, &pins)?;
            return Ok(dir);
        }
    }
    say("1/4 Google's OS image (7.7 GB from dl.google.com)");
    let zip = work.join("recovery.zip");
    if !zip.is_file() {
        fetch::download(url, &zip, None)?;
    }
    say("    taking out the six partitions");
    let dir = work.join("parts");
    let done = android::extract(&zip, &dir).and_then(|()| android::check(&dir, &pins));
    let _ = fs::remove_file(&zip); // used up, or wrong: either way not worth 7.7 GB
    done.map(|()| dir)
}

fn busybox(repo: &Path, work: &Path) -> Result<Vec<u8>> {
    if let Ok(b) = fs::read(repo.join("kernel/out/busybox")) {
        say("2/4 busybox: already in this checkout");
        return Ok(b);
    }
    let cache = work.join("downloads/busybox");
    if let Ok(b) = fs::read(&cache) {
        say("2/4 busybox: already here");
        return Ok(b);
    }
    say("2/4 busybox (Debian's busybox-static)");
    let program = debian_file(&debian_index()?, work, "busybox-static", "bin/busybox")?;
    if !program.starts_with(b"\x7fELF") {
        return Err("busybox-static: not a program".into());
    }
    fs::write(&cache, &program).map_err(|e| e.to_string())?;
    Ok(program)
}

/// The list of Debian's packages, with where each is and what it must hash to.
pub(crate) fn debian_index() -> Result<String> {
    let packed = fetch::get_bytes(&format!("{DEBIAN}/dists/trixie/main/binary-amd64/Packages.xz"))?;
    let mut index = String::new();
    std::io::Read::read_to_string(&mut xz2::read::XzDecoder::new(&packed[..]), &mut index).map_err(|e| e.to_string())?;
    Ok(index)
}

/// One file out of a Debian package, checked against the index.
pub(crate) fn debian_file(index: &str, work: &Path, package: &str, suffix: &str) -> Result<Vec<u8>> {
    let head = format!("Package: {package}\n");
    let stanza = index.split("\n\n").find(|s| s.starts_with(&head)).ok_or(format!("{package} is not in Debian's index"))?;
    let field = |name: &str| stanza.lines().find_map(|l| l.strip_prefix(name)).map(str::trim).ok_or(format!("Debian's index has no {name}"));
    let deb = work.join(format!("downloads/{package}.deb"));
    fetch::download(&format!("{DEBIAN}/{}", field("Filename:")?), &deb, Some(field("SHA256:")?))?;
    let file = fetch::from_deb(&fs::read(&deb).map_err(|e| e.to_string())?, suffix)?;
    let _ = fs::remove_file(&deb);
    Ok(file)
}

/// The downloads that go over usb/: modules, firmware, GPU drivers, KernelSU, the Updater app, the thermal HAL.
fn extras(r: &Request, repo: &Path, build: &HashMap<String, String>) -> Result<PathBuf> {
    say("3/4 kernel modules and firmware");
    let downloads = r.work.join("downloads");
    let usb = r.work.join("usb-extra");
    let _ = fs::remove_dir_all(&usb);
    fs::create_dir_all(&usb).map_err(|e| e.to_string())?;
    let var = |n: &str| build.get(n).cloned().ok_or(format!("build.sh has no {n}"));
    // (release variable, file variable, checksum variable, where it goes under usb/, needed for any laptop)
    let wanted: [(&str, &str, &str, &str, bool); 8] = [
        ("REL", "MODS", "MODS_SHA", "", true),
        ("REL_FW", "FW", "FW_SHA", "", true),
        ("REL_SWR", "SWR", "SWR_SHA", "", false),
        ("REL_RADV", "RADV", "RADV_SHA", "", false),
        ("REL_KSU", "KSU_APK", "KSU_APK_SHA", "ksu/manager.apk", true),
        ("REL_KSU", "KSUD", "KSUD_SHA", "ksu/ksud", true),
        ("REL_UPD", "UPD", "UPD_SHA", "gbos86-updater.apk", false),
        ("REL_THM", "THM", "THM_SHA", "gbos_thermal_hal", true),
    ];
    for (release, name, sha, to, needed) in wanted {
        let sha = build.get(sha).cloned().unwrap_or_default();
        if sha.is_empty() || (name == "THM" && !r.open_parts) {
            continue; // not released yet, or not asked for
        }
        if name == "FW" && repo.join("usb/firmware/rtl_nic/rtl8168h-2.fw").is_file() {
            println!("   firmware: already in this checkout");
            continue;
        }
        let name = var(name)?;
        let path = downloads.join(&name);
        let got = fetch::download(&format!("{}/{name}", var(release)?), &path, Some(&sha)).and_then(|()| {
            if to.is_empty() {
                let xz = xz2::read::XzDecoder::new(fs::File::open(&path).map_err(|e| e.to_string())?);
                fetch::untar(xz, &usb, 0)
            } else {
                fs::create_dir_all(usb.join(to).parent().unwrap()).and_then(|()| fs::copy(&path, usb.join(to))).map(|_| ()).map_err(|e| e.to_string())
            }
        });
        match got {
            Err(e) if needed => return Err(e),
            Err(e) => println!("WARNING: left out of this image: {name}: {e}"),
            Ok(()) => {}
        }
    }
    Ok(usb)
}

/// What goes on the two FAT32 partitions, as tools/make_gbos86_image.sh stages it.
fn stage(r: &Request, repo: &Path, extra: &Path, parts: &Path, busybox: Vec<u8>) -> Result<(Tree, Tree)> {
    say("assembling files");
    let script = read(&repo.join("tools/make_gbos86_image.sh"))?;
    let io = |e: std::io::Error| e.to_string();
    let mut usb = tree_of(&repo.join("usb")).map_err(io)?;
    merge(&mut usb, tree_of(extra).map_err(io)?);
    let need = |name: &str| usb.get(name).cloned().ok_or(format!("usb/{name} is missing"));

    let Some(Node::Dir(out)) = usb.get("out") else { return Err("usb/out is missing".into()) };
    let kernel = out.get("BOOTX64.EFI").cloned().ok_or("usb/out/BOOTX64.EFI is missing")?;
    let Node::File(Source::File(kernel_path, _)) = &kernel else { return Err("usb/out/BOOTX64.EFI is not a file".into()) };
    let release = kernel_release(&fs::read(kernel_path).map_err(io)?).ok_or("cannot tell the kernel's release")?;

    let mut efi = Tree::new();
    subdir(&mut efi, "EFI/BOOT").insert("BOOTX64.EFI".into(), kernel.clone());
    let mut root = Tree::new();
    subdir(&mut root, "EFI/BOOT").insert("BOOTX64.EFI".into(), kernel);
    let g = subdir(&mut root, "gbos");

    for name in loop_words(&script, "for f in ")? {
        if let Some(node @ Node::File(_)) = usb.get(&name) {
            g.insert(name, node.clone());
        }
    }
    g.insert("gbos.cfg.default".into(), need("gbos.cfg")?);
    for name in loop_words(&script, "for d in ")? {
        g.insert(name.clone(), need(&name)?);
    }
    for name in ["ipu7hal", "apps"] {
        if let Some(node) = usb.get(name) {
            g.insert(name.into(), node.clone());
        }
    }
    if let Some(node @ Node::Dir(a11y)) = usb.get("a11y") {
        if a11y.contains_key("bin") {
            g.insert("a11y".into(), node.clone());
        }
    }

    // the module folder has to be there under the kernel's name, with and without the '+'
    let modules = subdir(g, "modules/lib/modules");
    let names: Vec<String> = modules.keys().cloned().collect();
    for name in names {
        let other = match name.strip_suffix('+') {
            Some(base) => base.to_string(),
            None => format!("{name}+"),
        };
        if name.contains("-gbos-whl") && !modules.contains_key(&other) {
            let copy = modules[&name].clone();
            modules.insert(other, copy);
        }
    }
    let ucsi = |m: &Tree| {
        let mut at = m;
        for part in [release.as_str(), "kernel", "drivers", "usb", "typec", "ucsi"] {
            let Some(Node::Dir(d)) = at.get(part) else { return false };
            at = d;
        }
        at.contains_key("ucsi_acpi.ko")
    };
    if !ucsi(modules) {
        return Err(format!("the downloaded kernel modules are not for this kernel ({release})"));
    }
    // Meteor Lake and newer look for the SOF HDA topologies under another name
    let firmware = subdir(g, "firmware");
    if let Some(Node::Dir(intel)) = firmware.get_mut("intel") {
        if let Some(Node::Dir(ipc4)) = intel.get("sof-ipc4-tplg") {
            let copies: Tree = ipc4.iter().filter(|(n, _)| n.starts_with("sof-hda-generic") && n.ends_with(".tplg")).map(|(n, v)| (n.clone(), v.clone())).collect();
            merge(subdir(intel, "sof-ace-tplg"), copies);
        }
    }
    g.insert("logs".into(), Node::Dir(Tree::new()));

    let cfg_source = need("gbos.cfg")?;
    let Node::File(Source::File(cfg_path, _)) = cfg_source else { return Err("usb/gbos.cfg is not a file".into()) };
    let mut cfg = read(&cfg_path)?;
    if r.portable {
        cfg = set_cfg(&cfg, "MODE", "boot");
    } else if !cfg.lines().any(|l| l == "MODE=ask" || l == "MODE=install") {
        cfg = set_cfg(&cfg, "MODE", "install");
    }
    if r.open_parts && !g.contains_key("gbos_thermal_hal") {
        return Err("the open thermal HAL is missing".into());
    }
    cfg = set_cfg(&cfg, "THERMAL_HAL", if r.open_parts { "1" } else { "0" });
    g.insert("gbos.cfg".into(), file(cfg));

    let (image, layout) = android::super_image(parts).map_err(io)?;
    g.insert("super.img".into(), Node::File(image));
    g.insert("super.layout".into(), file(layout));

    for name in ["Setup-Boot-Menu.bat", "Restart-to-gbOS86.bat", "Install-rEFInd-Theme.bat", "refind"] {
        if let Some(node) = usb.get(name) {
            root.insert(name.into(), node.clone());
        }
    }
    root.insert("busybox".into(), file(busybox));
    let readme = if r.portable {
        format!("gbOS86: persistent image. Your apps and files stay on this stick ({} GB for them).\nSettings: gbos/gbos.cfg. Logs: gbos/logs/boot-N/.\n", r.data_gb)
    } else {
        "gbOS86: Googlebook OS on x86 laptops.\nBoot this USB stick for the gbOS86 menu:\n  1) live from USB   2) install or update on the internal disk   3) boot the installed system\nSettings: gbos/gbos.cfg. Logs: gbos/logs/boot-N/.\n".into()
    };
    root.insert("README.txt".into(), file(readme));
    Ok((efi, root))
}

/// Partition table and file systems, in the layouts of make_gbos86_image.sh.
fn assemble(r: &Request, path: &Path, efi: &Tree, root: &Tree) -> std::io::Result<()> {
    say("image assembly");
    let part = |name, kind, first_mib: u64, mib: u64| Partition { name, kind, first_sector: first_mib * 2048, sectors: mib * 2048 };
    let parts = if r.portable {
        let data = r.data_gb as u64 * 1024;
        vec![
            part("GBOS_EFI", disk::ESP, 1, 512),
            part("GBOSSYS", disk::BASIC_DATA, 513, 12288),
            part("GBOS_META", disk::LINUX, 12801, 64),
            part("GBOS_DATA", disk::LINUX, 12865, data),
        ]
    } else {
        vec![part("gbOS86 EFI", disk::ESP, 1, 256), part("gbOS86", disk::BASIC_DATA, 257, 6144)]
    };
    let end = parts.last().map(|p| (p.first_sector + p.sectors) * disk::SECTOR).unwrap();
    let mut image = Disk::create(path, end + MIB)?;
    disk::write_gpt(&mut image, &parts)?;
    let span = |p: &Partition| (p.first_sector * disk::SECTOR, p.sectors * disk::SECTOR);
    let labels = if r.portable { ["GBOS_EFI", "GBOSSYS"] } else { ["EFI", "GBOS"] };
    for ((p, label), tree) in parts.iter().zip(labels).zip([efi, root]) {
        println!("   writing {label}");
        fat32::write(&mut image, span(p).0, span(p).1, label, tree)?;
    }
    if r.portable {
        println!("   writing GBOS_META and GBOS_DATA");
        let (at, len) = span(&parts[2]);
        ext4::write(&mut image, at, len, ext4::Options { label: "GBOS_META", reserved_percent: 5, verity: false })?;
        let (at, len) = span(&parts[3]);
        ext4::write(&mut image, at, len, ext4::Options { label: "GBOS_DATA", reserved_percent: 0, verity: true })?;
    }
    image.finish()
}

fn date() -> String {
    // days since 1970 to year, month, day (Howard Hinnant's civil_from_days)
    let days = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() / 86400).unwrap_or(0) as i64 + 719468;
    let era = days / 146097;
    let doe = days - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let (day, month) = (doy - (153 * mp + 2) / 5 + 1, if mp < 10 { mp + 3 } else { mp - 9 });
    format!("{}{month:02}{day:02}", yoe + era * 400 + i64::from(month <= 2))
}

pub fn run(r: &Request) -> Result<PathBuf> {
    fs::create_dir_all(r.work.join("downloads")).map_err(|e| format!("{}: {e}", r.work.display()))?;
    let repo = source(r)?;
    let build = shell_vars(&read(&repo.join("build.sh"))?);
    let parts = partitions(&repo, &r.work)?;
    let busybox = busybox(&repo, &r.work)?;
    let extra = extras(r, &repo, &build)?;
    say("4/4 building the image");
    let (mut efi, root) = stage(r, &repo, &extra, &parts, busybox)?;
    // Secure Boot and the touch menu, once the project has a signing certificate (tools/secureboot_sign.sh)
    if repo.join("usb/secureboot/gbos86.cer").is_file() {
        secureboot::add(&mut efi, &repo, &r.work)?;
    }
    let dist = r.work.join("dist");
    fs::create_dir_all(&dist).map_err(|e| e.to_string())?;
    let name = format!("gbOS86-{}{}.img", if r.portable { "looper-" } else { "" }, date());
    let image = dist.join(&name);
    let unfinished = dist.join(format!("{name}.unfinished"));
    assemble(r, &unfinished, &efi, &root).map_err(|e| format!("writing the image: {e}"))?;
    let _ = fs::remove_file(&image);
    fs::rename(&unfinished, &image).map_err(|e| e.to_string())?;
    say("checksum");
    let sha = fetch::sha256_file(&image).map_err(|e| e.to_string())?;
    fs::write(dist.join(format!("{name}.sha256")), format!("{sha}  {name}\n")).map_err(|e| e.to_string())?;
    println!("GBOS_IMAGE={}\nGBOS_SHA={sha}\nDone. Flash it to a USB stick.", image.display());
    Ok(image)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_the_build_script() {
        let v = shell_vars("REL=https://x/v43   # release v43\nMODS=m.tar.xz;            MODS_SHA=abc\nRADV_SHA=\nif [ $A = 1 ]; then\n  B=$(x y)\nfi\n");
        assert_eq!(v["REL"], "https://x/v43");
        assert_eq!(v["MODS_SHA"], "abc");
        assert_eq!(v["RADV_SHA"], "");
        assert_eq!(loop_words("for d in a b; do cp; done", "for d in ").unwrap(), ["a", "b"]);
    }

    #[test]
    fn settings_and_kernel_release() {
        assert_eq!(set_cfg("A=1\nMODE=ask\n", "MODE", "boot"), "A=1\nMODE=boot\n");
        assert!(set_cfg("A=1\n", "B", "2").ends_with("B=2\n"));
        assert_eq!(kernel_release(b"x\0Linux version 6.18.21-gbos-whl+ (me@host) y").as_deref(), Some("6.18.21-gbos-whl+"));
        assert_eq!(date().len(), 8);
    }
}
