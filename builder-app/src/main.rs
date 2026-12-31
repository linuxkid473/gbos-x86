#![cfg_attr(all(windows, not(debug_assertions)), windows_subsystem = "windows")]
//! gbOS86 Image Builder: build the image, write it to a stick, send a report. One window.

mod engine;
mod extras;
mod native;
mod skin;
mod usb;

use std::path::PathBuf;
use std::sync::mpsc::{channel, Receiver};
use std::thread;
use std::time::Duration;

use eframe::egui::{self, pos2, vec2, Align2, Rect, Ui, UiBuilder};
use engine::{Build, Check, Event, Kind, Options};
use skin::{Gel, INK, LCD_INK, SOFT};

#[derive(Clone, Copy, PartialEq, PartialOrd)]
enum Page {
    Check,
    Choose,
    Build,
    Write,
    Report,
}

const STEPS: [(Page, &str); 4] = [
    (Page::Check, "Check this computer"),
    (Page::Choose, "Choose a system"),
    (Page::Build, "Build the image"),
    (Page::Write, "Write to USB"),
];

#[derive(PartialEq)]
enum State {
    Idle,
    Running,
    Cancelling,
    Done,
    Failed,
}

/// A value being fetched on another thread.
struct Task<T>(Option<Receiver<T>>);

impl<T: Send + 'static> Task<T> {
    fn run(f: impl FnOnce() -> T + Send + 'static) -> Self {
        let (tx, rx) = channel();
        thread::spawn(move || {
            let _ = tx.send(f());
        });
        Task(Some(rx))
    }
    fn busy(&self) -> bool {
        self.0.is_some()
    }
    fn take(&mut self) -> Option<T> {
        let v = self.0.as_ref()?.try_recv().ok()?;
        self.0 = None;
        Some(v)
    }
}

struct App {
    page: Page,
    root: String,
    checks: Vec<Check>,
    checking: Task<(Vec<Check>, Vec<Check>)>,
    warnings: Vec<Check>,
    opts: Options,
    state: State,
    build: Option<Build>,
    log: Vec<String>,
    meter: String,
    step: String,
    fraction: f32,
    image: String,
    sha: String,
    show_log: bool,

    disks: Vec<usb::Disk>,
    listing: Task<(Vec<usb::Disk>, Option<(String, u64)>)>,
    found: Option<(String, u64)>,
    chosen: Option<usb::Disk>,
    confirmed: bool,
    writing: Task<Result<bool, String>>,
    write_note: String,

    boot: Option<PathBuf>,
    everything: bool,
    report_note: String,
}

impl App {
    fn new() -> Self {
        let mut app = App {
            page: Page::Check,
            root: engine::find_root(),
            checks: Vec::new(),
            checking: Task(None),
            warnings: Vec::new(),
            opts: Options { kind: Kind::Installer, data_gb: 32, open_parts: true },
            state: State::Idle,
            build: None,
            log: Vec::new(),
            meter: String::new(),
            step: String::new(),
            fraction: 0.0,
            image: String::new(),
            sha: String::new(),
            show_log: false,
            disks: Vec::new(),
            listing: Task(None),
            found: None,
            chosen: None,
            confirmed: false,
            writing: Task(None),
            write_note: String::new(),
            boot: None,
            everything: false,
            report_note: String::new(),
        };
        app.recheck();
        app
    }

    fn recheck(&mut self) {
        self.checking = Task::run(|| (engine::check(), extras::windows_preflight()));
    }

    fn rescan(&mut self) {
        self.chosen = None;
        self.confirmed = false;
        self.listing = Task::run(move || (usb::list(), engine::newest_image()));
    }

    fn start(&mut self) {
        self.log.clear();
        (self.fraction, self.step, self.meter) = (0.01, "Starting".into(), String::new());
        (self.image, self.sha) = (String::new(), String::new());
        match Build::start(&self.root, self.opts) {
            Ok(b) => {
                self.build = Some(b);
                self.state = State::Running;
            }
            Err(e) => {
                self.state = State::Failed;
                self.log.push(e.to_string());
                self.show_log = true;
            }
        }
    }

    fn receive(&mut self) {
        if let Some((checks, warnings)) = self.checking.take() {
            (self.checks, self.warnings) = (checks, warnings);
        }
        if let Some((disks, image)) = self.listing.take() {
            (self.disks, self.found) = (disks, image);
        }
        if let Some(result) = self.writing.take() {
            self.write_note = match result {
                Ok(ejected) => {
                    let first = if ejected { "Done. Unplug the stick" } else { "The stick is written, but it could not be ejected. Eject it yourself, unplug it" };
                    format!("{first}, turn Secure Boot off and pick it from the boot menu (often F12).")
                }
                Err(e) => format!("Not written: {e}"),
            };
            self.rescan();
        }
        let Some(build) = &self.build else { return };
        let mut ended = None;
        for event in build.events.try_iter().take(500) {
            match event {
                Event::Line(line, false) => self.meter = line.trim().to_string(),
                Event::Line(line, true) => {
                    self.meter.clear();
                    if let Some(p) = line.strip_prefix("GBOS_IMAGE=") {
                        self.image = p.into();
                    } else if let Some(s) = line.strip_prefix("GBOS_SHA=") {
                        self.sha = s.into();
                    } else if !line.is_empty() {
                        if let Some((f, label)) = engine::step_of(&line) {
                            if f > self.fraction {
                                (self.fraction, self.step) = (f, label.into());
                            }
                        }
                        self.log.push(line);
                    }
                }
                Event::Exit(ok) => ended = Some(ok),
            }
        }
        if let Some(ok) = ended {
            self.build = None;
            self.state = if self.state == State::Cancelling {
                State::Idle
            } else if ok && !self.image.is_empty() {
                (self.fraction, self.step) = (1.0, "Done".into());
                State::Done
            } else {
                self.show_log = true;
                State::Failed
            };
        }
    }

    fn running(&self) -> bool {
        matches!(self.state, State::Running | State::Cancelling)
    }

    fn ready(&self) -> bool {
        !self.checks.is_empty() && self.checks.iter().all(|c| c.ok)
    }

    fn go(&mut self, page: Page) {
        if self.page == page {
            return;
        }
        self.page = page;
        match page {
            Page::Write => self.rescan(),
            Page::Report => self.boot = extras::newest_boot(),
            _ => {}
        }
    }

    fn sidebar(&mut self, ui: &mut Ui) {
        skin::stick_icon(ui.painter(), pos2(40.0, 40.0));
        skin::engraved(ui.painter(), pos2(70.0, 31.0), Align2::LEFT_CENTER, 17.0, "gbOS86");
        skin::engraved(ui.painter(), pos2(70.0, 51.0), Align2::LEFT_CENTER, 12.0, "Image Builder");
        let free = !self.writing.busy();
        let mut y = 96.0;
        for (page, label) in STEPS {
            if skin::step(ui, Rect::from_min_size(pos2(18.0, y), vec2(170.0, 26.0)), label, self.page == page, page < self.page, free) {
                self.go(page);
            }
            y += 30.0;
        }
        let help = Rect::from_min_size(pos2(18.0, 500.0), vec2(170.0, 26.0));
        if skin::step(ui, help, "Report a problem", self.page == Page::Report, false, free) {
            self.go(Page::Report);
        }
    }

    /// The default button, bottom right. Returns true when pressed.
    fn primary(ui: &mut Ui, label: &str, enabled: bool) -> bool {
        skin::gel_button(ui, Rect::from_min_size(pos2(616.0, 500.0), vec2(128.0, 30.0)), label, Gel::Blue, enabled).clicked()
    }

    fn secondary(ui: &mut Ui, label: &str, enabled: bool) -> bool {
        skin::gel_button(ui, Rect::from_min_size(pos2(478.0, 500.0), vec2(128.0, 30.0)), label, Gel::Silver, enabled).clicked()
    }

    fn check_page(&mut self, ui: &mut Ui) {
        let p = ui.painter().clone();
        skin::heading(&p, pos2(X, 32.0), W, "Before you start");
        skin::paragraph(&p, pos2(X, 74.0), W, 13.0, INK, "This program makes a gbOS86 USB stick. It downloads Google's operating system from Google and combines it with gbOS86 on this computer. It needs the following:");
        let mut y = 148.0;
        if self.checking.busy() {
            skin::led(&p, pos2(X + 10.0, y), None);
            skin::text(&p, pos2(X + 30.0, y), Align2::LEFT_CENTER, 13.0, SOFT, "Checking this computer...");
        }
        for (i, c) in self.checks.iter().chain(&self.warnings).enumerate() {
            if self.checking.busy() {
                break;
            }
            let warning = i >= self.checks.len();
            skin::led(&p, pos2(X + 10.0, y), if c.ok { Some(true) } else if warning { None } else { Some(false) });
            skin::text(&p, pos2(X + 30.0, y), Align2::LEFT_CENTER, 13.0, INK, &c.name);
            if !c.ok {
                y += skin::paragraph(&p, pos2(X + 30.0, y + 11.0), W - 30.0, 11.5, SOFT, &c.fix) + 3.0;
            }
            y += 30.0;
        }
        if Self::secondary(ui, "Check Again", !self.checking.busy()) {
            self.recheck();
        }
        if Self::primary(ui, "Continue", self.ready() && !self.checking.busy()) {
            self.go(Page::Choose);
        }
    }

    fn choose_page(&mut self, ui: &mut Ui) {
        let p = ui.painter().clone();
        skin::heading(&p, pos2(X, 32.0), W, "What should the stick do?");
        let free = !self.running();
        if skin::radio(ui, pos2(X, 80.0), self.opts.kind == Kind::Installer, "Install gbOS86 on a laptop", "You can also try it from the stick first. Needs a 16 GB stick.") && free {
            self.opts.kind = Kind::Installer;
        }
        if skin::radio(ui, pos2(X, 132.0), self.opts.kind == Kind::Portable, "Run gbOS86 from the stick", "Your apps and files stay on the stick. The laptop's disk is not used.") && free {
            self.opts.kind = Kind::Portable;
        }
        let mut y = 192.0;
        if self.opts.kind == Kind::Portable {
            skin::text(&p, pos2(X + 36.0, y + 11.0), Align2::LEFT_CENTER, 13.0, INK, "Space for your files:");
            let slider = Rect::from_min_size(pos2(X + 186.0, y), vec2(300.0, 24.0));
            let mut child = ui.new_child(UiBuilder::new().max_rect(slider));
            child.add_enabled(free, egui::Slider::new(&mut self.opts.data_gb, 8..=256).suffix(" GB").trailing_fill(true));
        }
        y += 48.0;
        p.line_segment([pos2(X, y), pos2(X + W, y)], egui::Stroke::new(1.0_f32, egui::Color32::from_gray(190)));
        let mut open = self.opts.open_parts;
        skin::checkbox(ui, pos2(X - 6.0, y + 16.0), &mut open, "Use open-source replacements for some Google parts (alpha)");
        if free {
            self.opts.open_parts = open;
        }
        if Self::secondary(ui, "Go Back", true) {
            self.go(Page::Check);
        }
        if Self::primary(ui, "Continue", true) {
            self.go(Page::Build);
        }
    }

    fn build_page(&mut self, ui: &mut Ui) {
        let p = ui.painter().clone();
        let title = match self.state {
            State::Done => "Your image is ready",
            State::Failed => "The build stopped",
            State::Running | State::Cancelling => "Building",
            State::Idle => "Build the image",
        };
        skin::heading(&p, pos2(X, 32.0), W, title);
        if self.show_log {
            let inner = Rect::from_min_size(pos2(X, 76.0), vec2(W, 270.0));
            skin::well(&p, inner, egui::Color32::from_rgb(20, 22, 28), egui::Color32::from_rgb(34, 38, 46));
            let mut child = ui.new_child(UiBuilder::new().max_rect(inner.shrink(8.0)));
            egui::ScrollArea::vertical().stick_to_bottom(true).auto_shrink([false, false]).show(&mut child, |ui| {
                for line in &self.log[self.log.len().saturating_sub(400)..] {
                    ui.label(egui::RichText::new(line).monospace().size(10.5).color(egui::Color32::from_rgb(170, 240, 150)));
                }
            });
        } else if self.state == State::Done {
            let h = skin::paragraph(&p, pos2(X, 80.0), W, 13.0, INK, &self.image);
            skin::paragraph(&p, pos2(X, 88.0 + h), W, 10.5, SOFT, &format!("SHA-256 {}", self.sha));
            skin::paragraph(&p, pos2(X, 200.0 + h), W, 13.0, INK, "Next, write it to a USB stick. Then start the laptop with Secure Boot turned off and pick the stick from its boot menu (often the F12 key).");
            let folder = if cfg!(target_os = "macos") { "Show in Finder" } else { "Open Folder" };
            if skin::gel_button(ui, Rect::from_min_size(pos2(X, 270.0 + h), vec2(150.0, 30.0)), folder, Gel::Silver, true).clicked() {
                engine::open_folder(&self.image);
            }
        } else {
            let what = match self.opts.kind {
                Kind::Installer => "You chose: an installer stick.".to_string(),
                Kind::Portable => format!("You chose: a portable system with {} GB for your files.", self.opts.data_gb),
            };
            skin::text(&p, pos2(X, 80.0), Align2::LEFT_TOP, 14.0, INK, &what);
            skin::paragraph(&p, pos2(X, 108.0), W, 13.0, INK, "The first build downloads about 7.8 GB (mostly Google's operating system) and takes 30 to 60 minutes. Later builds reuse the downloads. Nothing on your disks is erased.");
            let screen = Rect::from_min_size(pos2(X, 200.0), vec2(W, 74.0));
            skin::lcd(&p, screen);
            let message = match self.state {
                State::Running => self.step.clone(),
                State::Cancelling => "Stopping...".into(),
                State::Failed => "Stopped. Press Show Log to see why.".into(),
                _ if self.ready() => "Ready.".into(),
                _ => "This computer is not ready. See step 1.".into(),
            };
            let clip = p.with_clip_rect(screen.shrink(4.0));
            let mono = |s| egui::FontId::monospace(s);
            clip.text(screen.min + vec2(14.0, 14.0), Align2::LEFT_TOP, message, mono(14.0), LCD_INK);
            if self.running() {
                clip.text(screen.min + vec2(14.0, 46.0), Align2::LEFT_TOP, &self.meter, mono(10.0), LCD_INK);
            }
            let time = if self.running() { ui.input(|i| i.time) } else { 0.0 };
            skin::progress(&p, Rect::from_min_size(pos2(X, 292.0), vec2(W, 18.0)), self.fraction, time);
        }
        if !self.log.is_empty() {
            let label = if self.show_log { "Hide Log" } else { "Show Log" };
            if skin::gel_button(ui, Rect::from_min_size(pos2(X, 428.0), vec2(110.0, 26.0)), label, Gel::Silver, true).clicked() {
                self.show_log = !self.show_log;
            }
        }
        match self.state {
            State::Running | State::Cancelling => {
                if Self::primary(ui, "Stop", self.state == State::Running) {
                    if let Some(b) = &self.build {
                        b.cancel();
                        self.state = State::Cancelling;
                    }
                }
            }
            State::Done => {
                if Self::secondary(ui, "Build Again", true) {
                    self.state = State::Idle;
                    (self.fraction, self.show_log) = (0.0, false);
                }
                if Self::primary(ui, "Continue", true) {
                    self.go(Page::Write);
                }
            }
            _ => {
                if Self::secondary(ui, "Go Back", true) {
                    self.go(Page::Choose);
                }
                if Self::primary(ui, "Build", self.ready()) {
                    self.show_log = false;
                    self.start();
                }
            }
        }
    }

    fn write_page(&mut self, ui: &mut Ui) {
        let p = ui.painter().clone();
        let busy = self.writing.busy();
        skin::heading(&p, pos2(X, 32.0), W, "Write to a USB stick");
        let image = self.found.clone();
        let name = image.as_ref().map(|(path, size)| format!("Image: {}  ({:.1} GB)", path.rsplit('/').next().unwrap_or(path), *size as f64 / 1e9));
        skin::paragraph(&p, pos2(X, 76.0), W, 13.0, INK, &name.unwrap_or_else(|| "There is no image yet. Build one first.".into()));

        let list = Rect::from_min_size(pos2(X, 108.0), vec2(W, 150.0));
        skin::well(&p, list, egui::Color32::WHITE, egui::Color32::WHITE);
        if self.listing.busy() {
            skin::text(&p, list.center(), Align2::CENTER_CENTER, 13.0, SOFT, "Looking for USB sticks...");
        } else if self.disks.is_empty() {
            skin::text(&p, list.center(), Align2::CENTER_CENTER, 13.0, SOFT, "No USB stick found. External hard drives are not listed.");
        }
        for (i, d) in self.disks.iter().take(5).enumerate() {
            let fits = image.as_ref().is_some_and(|f| f.1 <= d.bytes);
            let small = image.as_ref().is_some_and(|f| f.1 > d.bytes);
            let detail = format!("{:.1} GB   {}{}", d.bytes as f64 / 1e9, d.id, if small { "   too small" } else { "" });
            let r = Rect::from_min_size(list.min + vec2(2.0, 2.0 + 29.0 * i as f32), vec2(W - 4.0, 29.0));
            if skin::row(ui, r, i, self.chosen.as_ref() == Some(d), &d.name, &detail) && fits && !busy {
                if self.chosen.as_ref() != Some(d) {
                    self.confirmed = false;
                }
                self.chosen = Some(d.clone());
            }
        }
        if skin::gel_button(ui, Rect::from_min_size(pos2(X, 270.0), vec2(100.0, 26.0)), "Refresh", Gel::Silver, !busy).clicked() {
            self.write_note.clear();
            self.rescan();
        }
        if let Some(d) = &self.chosen {
            let label = format!("Erase everything on {} ({:.1} GB, {})", d.name, d.bytes as f64 / 1e9, d.id);
            skin::checkbox(ui, pos2(X - 12.0, 314.0), &mut self.confirmed, &label);
        }
        if busy {
            let t = ui.input(|i| i.time);
            skin::progress(&p, Rect::from_min_size(pos2(X, 356.0), vec2(W, 18.0)), 1.0, t);
            skin::paragraph(&p, pos2(X, 384.0), W, 12.5, INK, "Writing takes several minutes. Do not unplug the stick or close this window.");
        } else {
            skin::paragraph(&p, pos2(X, 356.0), W, 13.0, INK, &self.write_note);
        }
        if Self::secondary(ui, "Go Back", !busy) {
            self.go(Page::Build);
        }
        let go = self.confirmed && !busy && image.is_some() && self.chosen.is_some() && !self.running();
        if Self::primary(ui, "Erase and Write", go) {
            if let (Some(d), Some((path, _))) = (self.chosen.clone(), image) {
                self.write_note.clear();
                self.confirmed = false;
                self.writing = Task::run(move || usb::write(&d, &path));
            }
        }
    }

    fn report_page(&mut self, ui: &mut Ui) {
        let p = ui.painter().clone();
        skin::heading(&p, pos2(X, 32.0), W, "Report a problem");
        let h = skin::paragraph(&p, pos2(X, 76.0), W, 13.0, INK, "Start the laptop from the stick, then plug the stick into this computer. The program packs the laptop's hardware report into a zip file in your home folder and opens a new issue on GitHub. It sends nothing by itself: you attach the file.");
        let found = match &self.boot {
            Some(b) => format!("Found {}", b.display()),
            None => "No stick with a hardware report found.".into(),
        };
        skin::led(&p, pos2(X + 10.0, 100.0 + h), self.boot.as_ref().map(|_| true));
        skin::paragraph(&p, pos2(X + 30.0, 93.0 + h), W - 30.0, 12.0, INK, &found);
        skin::checkbox(ui, pos2(X - 12.0, 220.0), &mut self.everything, "Include every log from that start, not only the hardware report");
        skin::paragraph(&p, pos2(X + 24.0, 244.0), W - 24.0, 11.5, SOFT, "Logs can contain serial numbers, Wi-Fi names and hardware addresses, and GitHub issues are public. Look inside the zip before you attach it.");
        skin::paragraph(&p, pos2(X, 320.0), W, 13.0, INK, &self.report_note);
        if Self::secondary(ui, "Look Again", true) {
            self.boot = extras::newest_boot();
        }
        if Self::primary(ui, "Make Report", self.boot.is_some()) {
            if let Some(boot) = &self.boot {
                match extras::bundle(boot, self.everything) {
                    Ok(path) => {
                        self.report_note = format!("Saved {}", path.display());
                        ui.ctx().open_url(egui::OpenUrl::new_tab(extras::ISSUE_URL));
                    }
                    Err(e) => self.report_note = format!("Could not make the report: {e}"),
                }
            }
        }
    }
}

#[cfg(debug_assertions)]
impl App {
    fn shot(&mut self, ctx: &egui::Context) {
        let Ok(path) = std::env::var("GBOS_SHOT") else { return };
        if ctx.cumulative_pass_nr() == 1 {
            let page = std::env::var("GBOS_PAGE").unwrap_or_default();
            let pages = [Page::Check, Page::Choose, Page::Build, Page::Write, Page::Report];
            let n = page.parse::<usize>().unwrap_or(0);
            self.go(pages[n.min(4)]);
            // 5 and 6: the build page with a build started (set GBOS_WORK to a scratch folder)
            if n >= 5 {
                self.go(Page::Build);
                self.start();
            }
        }
        let image = ctx.input(|i| {
            i.events.iter().find_map(|e| match e {
                egui::Event::Screenshot { image, .. } => Some(image.clone()),
                _ => None,
            })
        });
        if let Some(img) = image {
            let [w, h] = img.size;
            let mut out = b"BM".to_vec();
            for v in [54 + (w * h * 4) as u32, 0, 54, 40, w as u32, (-(h as i32)) as u32, 0x0020_0001, 0, 0, 2835, 2835, 0, 0] {
                out.extend(v.to_le_bytes());
            }
            for c in &img.pixels {
                out.extend([c.b(), c.g(), c.r(), 255]);
            }
            let _ = std::fs::write(path, out);
            std::process::exit(0);
        }
        if ctx.input(|i| i.time) > 6.0 && !self.checking.busy() && !self.listing.busy() {
            ctx.send_viewport_cmd(egui::ViewportCommand::Screenshot(Default::default()));
        }
        ctx.request_repaint_after(Duration::from_millis(100));
    }
}

/// Left edge and width of the text inside the pane.
const X: f32 = 222.0;
const W: f32 = 504.0;

/// The period's own system fonts, read from this computer (none is shipped with the app).
fn fonts(ctx: &egui::Context) {
    let pick = |paths: &[&str]| paths.iter().find_map(|p| std::fs::read(p).ok());
    let sans = pick(&[
        "/System/Library/Fonts/LucidaGrande.ttc",
        "C:\\Windows\\Fonts\\tahoma.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
        "/usr/share/fonts/TTF/DejaVuSans.ttf",
        "/usr/share/fonts/dejavu-sans-fonts/DejaVuSans.ttf",
    ]);
    let mono = pick(&["/System/Library/Fonts/Monaco.ttf", "C:\\Windows\\Fonts\\lucon.ttf", "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"]);
    let mut defs = egui::FontDefinitions::default();
    for (name, data, family) in [("sans", sans, egui::FontFamily::Proportional), ("mono", mono, egui::FontFamily::Monospace)] {
        if let Some(bytes) = data {
            defs.font_data.insert(name.into(), egui::FontData::from_owned(bytes).into());
            defs.families.entry(family).or_default().insert(0, name.into());
        }
    }
    ctx.set_fonts(defs);
}

impl eframe::App for App {
    fn update(&mut self, ctx: &egui::Context, _: &mut eframe::Frame) {
        self.receive();
        #[cfg(debug_assertions)]
        self.shot(ctx);
        egui::CentralPanel::default().frame(egui::Frame::NONE).show(ctx, |ui| {
            skin::brushed_metal(ui.painter(), ui.max_rect());
            skin::pane(ui.painter(), Rect::from_min_max(pos2(200.0, 16.0), pos2(748.0, 484.0)));
            self.sidebar(ui);
            match self.page {
                Page::Check => self.check_page(ui),
                Page::Choose => self.choose_page(ui),
                Page::Build => self.build_page(ui),
                Page::Write => self.write_page(ui),
                Page::Report => self.report_page(ui),
            }
        });
        if self.running() || self.writing.busy() {
            ctx.request_repaint_after(Duration::from_millis(50));
        } else if self.checking.busy() || self.listing.busy() {
            ctx.request_repaint_after(Duration::from_millis(150));
        }
    }

    fn on_exit(&mut self, _: Option<&eframe::glow::Context>) {
        if let Some(b) = &self.build {
            b.cancel();
        }
    }
}

fn main() -> eframe::Result {
    // `--build ...`: build the image in this process, printing what happens. The window runs itself this way.
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().is_some_and(|a| a == "--build") {
        // the window only reads stdout: a crash must say so there
        std::panic::set_hook(Box::new(|info| println!("ERROR: {info}")));
        let built = native::Request::parse(&args[1..]).and_then(|r| native::run(&r));
        if let Err(e) = &built {
            println!("ERROR: {e}");
        }
        std::process::exit(i32::from(built.is_err()));
    }
    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default().with_inner_size([764.0, 546.0]).with_resizable(false).with_maximize_button(false),
        ..Default::default()
    };
    eframe::run_native(
        "gbOS86 Image Builder",
        options,
        Box::new(|cc| {
            cc.egui_ctx.set_theme(egui::Theme::Light);
            fonts(&cc.egui_ctx);
            Ok(Box::new(App::new()))
        }),
    )
}
