//! gbOS86's startup menu: big buttons on the framebuffer that work by touch, mouse-less keyboard or remote.
//!
//!   gbos-menu DEFAULT SECONDS INSTALLED      (INSTALLED: 1 when there is an installed gbOS86 to offer)
//!
//! Prints the chosen number (1 live, 2 install, 3 installed system), the same as stage0's text menu. Exits with
//! an error and prints nothing when there is no screen to draw on, so stage0 falls back to that menu.
//! No libc crate and no unsafe beyond three system calls: it is a small static program in the initramfs.

use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::FileExt;
use std::process::Command;
use std::sync::mpsc::{channel, Sender};
use std::thread;
use std::time::{Duration, Instant};

extern "C" {
    fn ioctl(fd: i32, request: i32, ...) -> i32;
}

// ---------------------------------------------------------------- input

#[derive(Debug, PartialEq)]
enum Input {
    /// A finger went down or moved, in screen fractions 0..1.
    Touch(f32, f32),
    Lift,
    Up,
    Down,
    Enter,
    Number(usize),
}

const EV_KEY: u16 = 1;
const EV_ABS: u16 = 3;
const BTN_TOUCH: u16 = 0x14a;

/// struct input_absinfo: value, minimum, maximum, fuzz, flat, resolution.
fn abs_range(fd: i32, axis: u16) -> Option<(f32, f32)> {
    let mut info = [0i32; 6];
    // EVIOCGABS(axis)
    let ok = unsafe { ioctl(fd, 0x8018_4540u32 as i32 + axis as i32, info.as_mut_ptr()) } >= 0;
    (ok && info[2] > info[1]).then_some((info[1] as f32, info[2] as f32))
}

/// True for a touchscreen (the finger is on the picture), false for a touchpad.
fn is_direct(fd: i32) -> bool {
    let mut props = [0u8; 8];
    // EVIOCGPROP(8), INPUT_PROP_DIRECT
    let ok = unsafe { ioctl(fd, 0x8008_4509u32 as i32, props.as_mut_ptr()) } >= 0;
    ok && props[0] & 2 != 0
}

fn listen(mut device: File, out: Sender<Input>) {
    let fd = device.as_raw_fd();
    let ranges = if is_direct(fd) { abs_range(fd, 0x35).zip(abs_range(fd, 0x36)).or_else(|| abs_range(fd, 0).zip(abs_range(fd, 1))) } else { None };
    let (mut x, mut y, mut touching, mut moved) = (0.0, 0.0, false, false);
    let mut event = [0u8; 24]; // struct input_event: time (16), type, code, value
    while device.read_exact(&mut event).is_ok() {
        let kind = u16::from_le_bytes([event[16], event[17]]);
        let code = u16::from_le_bytes([event[18], event[19]]);
        let value = i32::from_le_bytes(event[20..24].try_into().unwrap());
        let sent = match (kind, code) {
            (EV_KEY, BTN_TOUCH) if ranges.is_some() => {
                touching = value != 0;
                moved = touching;
                if touching {
                    Ok(())
                } else {
                    out.send(Input::Lift)
                }
            }
            (EV_ABS, 0 | 0x35) => {
                if let Some(((low, high), _)) = ranges {
                    x = (value as f32 - low) / (high - low);
                    moved = true;
                }
                Ok(())
            }
            (EV_ABS, 1 | 0x36) => {
                if let Some((_, (low, high))) = ranges {
                    y = (value as f32 - low) / (high - low);
                    moved = true;
                }
                Ok(())
            }
            // SYN_REPORT: the position is complete
            (0, 0) if touching && moved => {
                moved = false;
                out.send(Input::Touch(x, y))
            }
            (EV_KEY, _) if value == 1 => match code {
                103 | 105 => out.send(Input::Up),
                108 | 106 | 15 => out.send(Input::Down),
                28 | 96 => out.send(Input::Enter),
                2..=4 => out.send(Input::Number(code as usize - 1)),
                79..=81 => out.send(Input::Number(code as usize - 78)),
                _ => Ok(()),
            },
            _ => Ok(()),
        };
        if sent.is_err() {
            return;
        }
    }
}

/// Opens every event device not yet open. stage0's /dev is filled by mdev, so touchscreens that appear late
/// need it run again.
fn open_devices(seen: &mut Vec<String>, out: &Sender<Input>) {
    let _ = Command::new("/bin/busybox").args(["mdev", "-s"]).status();
    let Ok(dir) = fs::read_dir("/dev/input") else { return };
    for entry in dir.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with("event") && !seen.contains(&name) {
            if let Ok(device) = File::open(entry.path()) {
                seen.push(name);
                let out = out.clone();
                thread::spawn(move || listen(device, out));
            }
        }
    }
}

// ---------------------------------------------------------------- drawing

#[derive(Clone, Copy)]
struct Rect {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
}

impl Rect {
    fn contains(&self, x: i32, y: i32) -> bool {
        x >= self.x && x < self.x + self.w && y >= self.y && y < self.y + self.h
    }
}

type Rgb = [u8; 3];
const PAPER: Rgb = [15, 17, 22];
const CARD: Rgb = [30, 34, 43];
const CHOSEN: Rgb = [0, 91, 255];
const WHITE: Rgb = [244, 246, 250];
const GREY: Rgb = [156, 163, 178];
const SPLASH_TITLE: &str = "Googlebook OS";

struct Canvas {
    w: i32,
    h: i32,
    pixels: Vec<u8>, // BGRX
    font: fontdue::Font,
}

impl Canvas {
    fn blend(&mut self, x: i32, y: i32, c: Rgb, alpha: u8) {
        if x < 0 || y < 0 || x >= self.w || y >= self.h {
            return;
        }
        let at = ((y * self.w + x) * 4) as usize;
        for (i, v) in [c[2], c[1], c[0]].into_iter().enumerate() {
            let old = self.pixels[at + i] as u32;
            self.pixels[at + i] = ((old * (255 - alpha as u32) + v as u32 * alpha as u32) / 255) as u8;
        }
    }

    fn rounded(&mut self, r: Rect, radius: i32, c: Rgb) {
        for y in 0..r.h {
            for x in 0..r.w {
                // distance into the nearest corner's quarter circle
                let dx = (radius - x).max(x - (r.w - 1 - radius)).max(0) as f32;
                let dy = (radius - y).max(y - (r.h - 1 - radius)).max(0) as f32;
                let cover = (radius as f32 + 0.5 - (dx * dx + dy * dy).sqrt()).clamp(0.0, 1.0);
                self.blend(r.x + x, r.y + y, c, (cover * 255.0) as u8);
            }
        }
    }

    fn width(&self, text: &str, size: f32) -> i32 {
        text.chars().map(|c| self.font.metrics(c, size).advance_width).sum::<f32>() as i32
    }

    /// `y` is the baseline.
    fn text(&mut self, x: i32, y: i32, size: f32, c: Rgb, text: &str) {
        let mut pen = x as f32;
        for ch in text.chars() {
            let (m, bitmap) = self.font.rasterize(ch, size);
            for row in 0..m.height {
                for col in 0..m.width {
                    self.blend(pen as i32 + m.xmin + col as i32, y - m.height as i32 - m.ymin + row as i32, c, bitmap[row * m.width + col]);
                }
            }
            pen += m.advance_width;
        }
    }
}

struct Screen {
    device: File,
    w: usize,
    h: usize,
    stride: usize,
    bytes: usize,
}

impl Screen {
    fn open() -> Option<Screen> {
        let read = |name: &str| fs::read_to_string(format!("/sys/class/graphics/fb0/{name}")).ok();
        let size = read("virtual_size")?;
        let (w, h) = size.trim().split_once(',')?;
        let (w, h): (usize, usize) = (w.parse().ok()?, h.parse().ok()?);
        let bytes: usize = read("bits_per_pixel")?.trim().parse::<usize>().ok()? / 8;
        let stride: usize = read("stride")?.trim().parse().ok()?;
        if w < 320 || h < 240 || !(bytes == 4 || bytes == 2) {
            return None;
        }
        let device = OpenOptions::new().write(true).open("/dev/fb0").ok()?;
        Some(Screen { device, w, h, stride, bytes })
    }

    /// The whole frame in one write: the kernel refreshes only what a write covers, and for a write of exactly one
    /// line it gets that rectangle wrong (only a strip at the left edge was shown).
    fn show(&self, c: &Canvas) {
        let mut frame = vec![0u8; self.stride * self.h];
        for (line, from) in frame.chunks_mut(self.stride).zip(c.pixels.chunks(self.w * 4)) {
            if self.bytes == 4 {
                line[..self.w * 4].copy_from_slice(from);
            } else {
                for (out, p) in line.chunks_mut(2).zip(from.chunks(4)) {
                    let v = ((p[2] as u16 >> 3) << 11) | ((p[1] as u16 >> 2) << 5) | (p[0] as u16 >> 3);
                    out.copy_from_slice(&v.to_le_bytes());
                }
            }
        }
        if let Err(e) = self.device.write_all_at(&frame, 0) {
            log(&format!("cannot draw: {e}"));
        }
    }
}

// ---------------------------------------------------------------- the menu

struct Choice {
    number: usize,
    title: &'static str,
    detail: &'static str,
}

fn choices(installed: bool) -> Vec<Choice> {
    let mut v = vec![
        Choice { number: 1, title: "Try gbOS86", detail: "Runs from this USB stick. Nothing is saved." },
        Choice { number: 2, title: "Install or update", detail: "On this computer's internal disk." },
    ];
    if installed {
        v.insert(0, Choice { number: 3, title: "Start gbOS86", detail: "The system installed on this computer." });
    }
    v
}

fn layout(w: i32, h: i32, n: i32) -> Vec<Rect> {
    let width = (w * 7 / 10).min(h * 6 / 5).max(w.min(300));
    let height = (h * 14 / 100).min(h / (n + 2));
    let gap = height / 6;
    let top = (h - n * height - (n - 1) * gap) / 2 + h / 20;
    (0..n).map(|i| Rect { x: (w - width) / 2, y: top + i * (height + gap), w: width, h: height }).collect()
}

fn draw(c: &mut Canvas, items: &[Choice], rects: &[Rect], selected: usize, left: Option<u64>) {
    for p in c.pixels.chunks_mut(4) {
        p.copy_from_slice(&[PAPER[2], PAPER[1], PAPER[0], 0]);
    }
    let unit = rects[0].h as f32;
    let title = "gbOS86";
    let size = unit * 0.62;
    c.text((c.w - c.width(title, size)) / 2, rects[0].y - (unit * 0.45) as i32, size, WHITE, title);
    for (i, (item, &r)) in items.iter().zip(rects).enumerate() {
        c.rounded(r, r.h / 5, if i == selected { CHOSEN } else { CARD });
        let pad = r.h / 3;
        c.text(r.x + pad, r.y + r.h * 48 / 100, unit * 0.34, WHITE, item.title);
        c.text(r.x + pad, r.y + r.h * 78 / 100, unit * 0.21, if i == selected { WHITE } else { GREY }, item.detail);
    }
    let hint = match left {
        Some(s) => format!("Starting {} in {s} s. Touch or press a key to choose.", items[selected].title),
        None => "Touch a button, or use the arrow keys and Enter.".into(),
    };
    let size = unit * 0.2;
    let last = rects[rects.len() - 1];
    c.text((c.w - c.width(&hint, size)) / 2, last.y + last.h + (unit * 0.55) as i32, size, GREY, &hint);
}

/// What an input does: the selection moves, or a choice is made.
struct State {
    selected: usize,
    pressed: Option<usize>,
    finger: Option<usize>,
}

impl State {
    fn handle(&mut self, input: Input, items: &[Choice], rects: &[Rect], w: i32, h: i32) -> Option<usize> {
        let n = items.len();
        match input {
            Input::Up => self.selected = (self.selected + n - 1) % n,
            Input::Down => self.selected = (self.selected + 1) % n,
            Input::Enter => return Some(items[self.selected].number),
            Input::Number(k) => return items.iter().find(|i| i.number == k).map(|i| i.number),
            Input::Touch(x, y) => {
                self.finger = rects.iter().position(|r| r.contains((x * w as f32) as i32, (y * h as f32) as i32));
                if let Some(i) = self.finger {
                    self.selected = i;
                    self.pressed.get_or_insert(i);
                }
            }
            // a button counts when the finger comes up on the one it went down on
            Input::Lift => {
                let (down, up) = (self.pressed.take(), self.finger.take());
                return down.filter(|_| down == up).map(|i| items[i].number);
            }
        }
        None
    }
}

/// To the kernel log, which stage0 saves on the stick.
fn log(message: &str) {
    if let Ok(mut f) = OpenOptions::new().write(true).open("/dev/kmsg") {
        let _ = f.write_all(format!("gbos-menu: {message}\n").as_bytes());
    }
}

fn run() -> Option<usize> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let number = |i: usize, default: u64| args.get(i).and_then(|a| a.parse().ok()).unwrap_or(default);
    let (default, seconds, installed) = (number(0, 1) as usize, number(1, 15), number(2, 0) != 0);

    let screen = Screen::open()?;
    let font = fontdue::Font::from_bytes(include_bytes!("../Ubuntu-Light.ttf") as &[u8], fontdue::FontSettings::default()).ok()?;
    let mut canvas = Canvas { w: screen.w as i32, h: screen.h as i32, pixels: vec![0; screen.w * screen.h * 4], font };
    let items = choices(installed);
    let rects = layout(canvas.w, canvas.h, items.len() as i32);
    let mut state = State { selected: items.iter().position(|i| i.number == default).unwrap_or(0), pressed: None, finger: None };

    // keep the console from drawing over the menu (KDSETMODE, KD_GRAPHICS)
    let tty = OpenOptions::new().write(true).open("/dev/tty1").ok();
    let set_mode = |mode: i32| {
        if let Some(t) = &tty {
            unsafe { ioctl(t.as_raw_fd(), 0x4B3A, mode) };
        }
    };
    set_mode(1);
    let fb = fs::read_to_string("/sys/class/graphics/fb0/name").unwrap_or_default();
    log(&format!("{}x{} at {} bytes, stride {}, on {}", screen.w, screen.h, screen.bytes, screen.stride, fb.trim()));

    let (tx, rx) = channel();
    let mut seen = Vec::new();
    open_devices(&mut seen, &tx);
    let deadline = Instant::now() + Duration::from_secs(seconds);
    let mut counting = seconds > 0;
    let mut scanned = Instant::now();
    let mut drawn = None;
    let chosen = loop {
        let left = counting.then(|| deadline.saturating_duration_since(Instant::now()).as_millis().div_ceil(1000) as u64);
        if left == Some(0) {
            break items[state.selected].number;
        }
        if drawn != Some((state.selected, left)) {
            draw(&mut canvas, &items, &rects, state.selected, left);
            screen.show(&canvas);
            drawn = Some((state.selected, left));
        }
        if let Ok(input) = rx.recv_timeout(Duration::from_millis(200)) {
            counting = false;
            if let Some(n) = state.handle(input, &items, &rects, canvas.w, canvas.h) {
                break n;
            }
        }
        if scanned.elapsed() > Duration::from_secs(2) {
            open_devices(&mut seen, &tx);
            scanned = Instant::now();
        }
    };

    canvas.pixels.fill(0);
    screen.show(&canvas);
    set_mode(0);
    // the console got the same key presses: throw them away, so none reaches the installer's questions (TCFLSH, TCIFLUSH)
    if let Some(t) = &tty {
        unsafe { ioctl(t.as_raw_fd(), 0x540B, 0) };
    }
    Some(chosen)
}

fn draw_splash(c: &mut Canvas) {
    c.pixels.fill(0);
    let size = (c.w.min(c.h) as f32 * 0.065).clamp(24.0, 96.0);
    let w = c.width(SPLASH_TITLE, size);
    // keep the title inside narrow portrait panels with margins
    let size = if w > c.w * 4 / 5 { size * (c.w * 4 / 5) as f32 / w as f32 } else { size };
    let x = (c.w - c.width(SPLASH_TITLE, size)) / 2;
    let y = c.h / 2 + (size * 0.35) as i32;
    c.text(x, y, size, [255, 255, 255], SPLASH_TITLE);
}

fn run_splash() -> Option<()> {
    let screen = Screen::open()?;
    let font = fontdue::Font::from_bytes(include_bytes!("../Ubuntu-Light.ttf") as &[u8], fontdue::FontSettings::default()).ok()?;
    let mut canvas = Canvas { w: screen.w as i32, h: screen.h as i32, pixels: vec![0; screen.w * screen.h * 4], font };
    // keep the kernel console text and cursor from drawing over the splash (KDSETMODE, KD_GRAPHICS)
    if let Ok(tty) = OpenOptions::new().write(true).open("/dev/tty1") {
        unsafe { ioctl(tty.as_raw_fd(), 0x4B3A, 1) };
    }
    draw_splash(&mut canvas);
    screen.show(&canvas);
    log(&format!("splash {}x{} at {} bytes, stride {}", screen.w, screen.h, screen.bytes, screen.stride));
    Some(())
}

fn main() {
    if std::env::args().nth(1).as_deref() == Some("--splash") {
        std::process::exit(if run_splash().is_some() { 0 } else { 1 });
    }
    match run() {
        Some(choice) => {
            println!("{choice}");
            let _ = std::io::stdout().flush();
            std::process::exit(0); // without waiting for the input threads
        }
        None => std::process::exit(1),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_tap_chooses_the_button_under_the_finger() {
        let items = choices(true);
        let rects = layout(1280, 800, 3);
        let mut s = State { selected: 0, pressed: None, finger: None };
        let at = |i: usize| Input::Touch((rects[i].x + 5) as f32 / 1280.0, (rects[i].y + 5) as f32 / 800.0);
        assert_eq!(s.handle(at(2), &items, &rects, 1280, 800), None);
        assert_eq!(s.handle(Input::Lift, &items, &rects, 1280, 800), Some(2));
        // sliding off a button before lifting chooses nothing
        s.handle(at(1), &items, &rects, 1280, 800);
        s.handle(Input::Touch(0.01, 0.01), &items, &rects, 1280, 800);
        assert_eq!(s.handle(Input::Lift, &items, &rects, 1280, 800), None);
        assert_eq!(s.handle(Input::Number(3), &items, &rects, 1280, 800), Some(3));
        assert_eq!(s.handle(Input::Number(3), &choices(false), &rects, 1280, 800), None);
    }

    #[test]
    fn buttons_fit_the_screen() {
        for (w, h) in [(1024, 600), (1366, 768), (1920, 1280), (3200, 1800), (800, 1280)] {
            for r in layout(w, h, 3) {
                assert!(r.x >= 0 && r.y >= 0 && r.x + r.w <= w && r.y + r.h <= h, "{w}x{h}");
            }
        }
    }

    #[test]
    fn splash_is_centered_on_black() {
        for (w, h) in [(1024, 600), (1366, 768), (1920, 1280), (3200, 1800), (800, 1280)] {
            let font = fontdue::Font::from_bytes(include_bytes!("../Ubuntu-Light.ttf") as &[u8], fontdue::FontSettings::default()).unwrap();
            let mut c = Canvas { w, h, pixels: vec![255; (w * h * 4) as usize], font };
            draw_splash(&mut c);
            // corners stay pure black
            for (x, y) in [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1)] {
                let at = ((y * w + x) * 4) as usize;
                assert_eq!(&c.pixels[at..at + 4], &[0, 0, 0, 0], "{w}x{h} corner ({x},{y})");
            }
            // center horizontal band contains bright white glyph pixels
            let mut lit = 0usize;
            for y in (h / 2 - h / 10)..(h / 2 + h / 10) {
                for x in (w / 10)..(w - w / 10) {
                    let at = ((y * w + x) * 4) as usize;
                    if c.pixels[at] > 200 {
                        lit += 1;
                    }
                }
            }
            assert!(lit > 100, "{w}x{h} splash text missing (lit={lit})");
        }
    }
}
