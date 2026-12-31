//! The year-2004 look, painted by hand: brushed metal, gel buttons, glass LEDs, an LCD and a candy-stripe bar.

use eframe::egui::{
    self, Align2, Color32, CornerRadius, FontId, Mesh, Painter, Pos2, Rect, Response, Sense, Shape, Stroke, StrokeKind, Ui,
    WidgetInfo, WidgetType,
};

pub const INK: Color32 = Color32::from_rgb(28, 31, 36);
pub const SOFT: Color32 = Color32::from_rgb(82, 88, 98);
pub const LCD_INK: Color32 = Color32::from_rgb(34, 52, 30);

const fn rgb(r: u8, g: u8, b: u8) -> Color32 {
    Color32::from_rgb(r, g, b)
}

fn white(a: u8) -> Color32 {
    Color32::from_white_alpha(a)
}

fn black(a: u8) -> Color32 {
    Color32::from_black_alpha(a)
}

fn mix(a: Color32, b: Color32, t: f32) -> Color32 {
    let l = |x: u8, y: u8| (x as f32 + (y as f32 - x as f32) * t).round() as u8;
    Color32::from_rgba_premultiplied(l(a.r(), b.r()), l(a.g(), b.g()), l(a.b(), b.b()), l(a.a(), b.a()))
}

/// A rounded rectangle filled with a vertical gradient through `stops` (0 = top, 1 = bottom).
pub fn gradient(p: &Painter, r: Rect, radius: f32, stops: &[(f32, Color32)]) {
    let radius = radius.min(r.height() / 2.0).min(r.width() / 2.0);
    let mut ys: Vec<f32> = stops.iter().map(|s| r.top() + s.0 * r.height()).collect();
    for i in 0..=8 {
        let d = radius * (1.0 - (std::f32::consts::FRAC_PI_2 * i as f32 / 8.0).cos());
        ys.push(r.top() + d);
        ys.push(r.bottom() - d);
    }
    ys.sort_by(f32::total_cmp);
    let colour = |y: f32| {
        let t = ((y - r.top()) / r.height().max(1.0)).clamp(0.0, 1.0);
        let next = stops.iter().position(|s| s.0 >= t).unwrap_or(stops.len() - 1);
        let prev = next.saturating_sub(1);
        let span = (stops[next].0 - stops[prev].0).max(1e-4);
        mix(stops[prev].1, stops[next].1, ((t - stops[prev].0) / span).clamp(0.0, 1.0))
    };
    let inset = |y: f32| {
        let d = (r.top() + radius - y).max(y - (r.bottom() - radius)).max(0.0);
        radius - (radius * radius - d * d).max(0.0).sqrt()
    };
    let mut m = Mesh::default();
    for (i, &y) in ys.iter().enumerate() {
        let c = colour(y);
        m.colored_vertex(Pos2::new(r.left() + inset(y), y), c);
        m.colored_vertex(Pos2::new(r.right() - inset(y), y), c);
        if i > 0 {
            let n = (i * 2) as u32;
            m.add_triangle(n - 2, n - 1, n);
            m.add_triangle(n - 1, n + 1, n);
        }
    }
    p.add(Shape::mesh(m));
}

pub fn outline(p: &Painter, r: Rect, radius: f32, colour: Color32) {
    p.rect_stroke(r, CornerRadius::same(radius as u8), Stroke::new(1.0_f32, colour), StrokeKind::Inside);
}

pub fn text(p: &Painter, pos: Pos2, align: Align2, size: f32, colour: Color32, s: &str) -> Rect {
    p.text(pos, align, s, FontId::proportional(size), colour)
}

/// Wrapped text; returns the height used.
pub fn paragraph(p: &Painter, pos: Pos2, width: f32, size: f32, colour: Color32, s: &str) -> f32 {
    let galley = p.layout(s.to_string(), FontId::proportional(size), colour, width);
    let h = galley.size().y;
    p.galley(pos, galley, colour);
    h
}

/// Text pressed into the metal: a light copy one point below.
pub fn engraved(p: &Painter, pos: Pos2, align: Align2, size: f32, s: &str) {
    text(p, pos + egui::vec2(0.0, 1.0), align, size, white(190), s);
    text(p, pos, align, size, INK, s);
}

pub fn brushed_metal(p: &Painter, r: Rect) {
    gradient(p, r, 0.0, &[(0.0, rgb(214, 217, 221)), (0.35, rgb(188, 192, 198)), (0.7, rgb(204, 207, 212)), (1.0, rgb(166, 170, 177))]);
    // fine horizontal grain, the same on every frame
    let mut seed = 0x2545_f491u32;
    let mut y = r.top();
    while y < r.bottom() {
        for _ in 0..3 {
            seed ^= seed << 13;
            seed ^= seed >> 17;
            seed ^= seed << 5;
            let x = r.left() + (seed % 1000) as f32 / 1000.0 * r.width() - 60.0;
            let len = 40.0 + (seed >> 10 & 255) as f32;
            let c = if seed & 1 == 0 { white(38) } else { black(16) };
            p.line_segment([Pos2::new(x.max(r.left()), y), Pos2::new((x + len).min(r.right()), y)], Stroke::new(1.0_f32, c));
        }
        y += 1.5;
    }
}

/// The white content pane with Aqua pinstripes.
pub fn pane(p: &Painter, r: Rect) {
    p.rect_filled(r.translate(egui::vec2(0.0, 1.0)).expand(1.0), CornerRadius::ZERO, white(200));
    p.rect_filled(r, CornerRadius::ZERO, rgb(250, 251, 252));
    let mut y = r.top() + 2.0;
    while y < r.bottom() {
        p.rect_filled(Rect::from_min_size(Pos2::new(r.left(), y), egui::vec2(r.width(), 2.0)), CornerRadius::ZERO, rgb(242, 244, 247));
        y += 4.0;
    }
    gradient(p, Rect::from_min_size(r.min, egui::vec2(r.width(), 7.0)), 0.0, &[(0.0, black(38)), (1.0, black(0))]);
    p.rect_stroke(r, CornerRadius::ZERO, Stroke::new(1.0_f32, rgb(108, 112, 120)), StrokeKind::Inside);
}

/// One entry of the installer's step list; returns true when clicked.
pub fn step(ui: &mut Ui, r: Rect, label: &str, current: bool, done: bool, enabled: bool) -> bool {
    let resp = ui.interact(r, ui.id().with(("step", label)), if enabled { Sense::click() } else { Sense::hover() });
    resp.widget_info(|| WidgetInfo::selected(WidgetType::SelectableLabel, enabled, current, label));
    let p = ui.painter();
    let c = Pos2::new(r.left() + 10.0, r.center().y);
    let (rim, core) = if current {
        (rgb(20, 66, 138), rgb(70, 160, 245))
    } else if done {
        (rgb(90, 98, 110), rgb(150, 158, 170))
    } else {
        (rgb(140, 146, 156), rgb(206, 210, 217))
    };
    p.circle_filled(c + egui::vec2(0.0, 1.0), 6.0, white(180));
    p.circle_filled(c, 6.0, rim);
    p.circle_filled(c, 4.6, core);
    p.circle_filled(c + egui::vec2(-1.0, -2.2), 1.6, white(220));
    let ink = if current { INK } else if resp.hovered() && enabled { rgb(20, 66, 138) } else { SOFT };
    let pos = Pos2::new(r.left() + 24.0, r.center().y);
    text(p, pos + egui::vec2(0.0, 1.0), Align2::LEFT_CENTER, 12.5, white(170), label);
    text(p, pos, Align2::LEFT_CENTER, 12.5, ink, label);
    if current {
        // the current step is set in "bold" by drawing it twice, half a point apart
        text(p, pos + egui::vec2(0.4, 0.0), Align2::LEFT_CENTER, 12.5, ink, label);
    }
    resp.clicked()
}

/// A heading inside the pane, with a hairline under it.
pub fn heading(p: &Painter, pos: Pos2, width: f32, s: &str) {
    text(p, pos, Align2::LEFT_TOP, 18.0, INK, s);
    text(p, pos + egui::vec2(0.5, 0.0), Align2::LEFT_TOP, 18.0, INK, s);
    let y = pos.y + 30.0;
    p.line_segment([Pos2::new(pos.x, y), Pos2::new(pos.x + width, y)], Stroke::new(1.0_f32, rgb(176, 181, 190)));
    p.line_segment([Pos2::new(pos.x, y + 1.0), Pos2::new(pos.x + width, y + 1.0)], Stroke::new(1.0_f32, Color32::WHITE));
}

/// A row of a list box: blue when selected, alternate rows tinted.
pub fn row(ui: &mut Ui, r: Rect, index: usize, selected: bool, name: &str, detail: &str) -> bool {
    let resp = ui.interact(r, ui.id().with(("row", index)), Sense::click());
    resp.widget_info(|| WidgetInfo::selected(WidgetType::SelectableLabel, true, selected, name));
    let p = ui.painter();
    if selected {
        gradient(p, r, 0.0, &[(0.0, rgb(90, 154, 232)), (1.0, rgb(38, 104, 204))]);
    } else if index % 2 == 1 || resp.hovered() {
        p.rect_filled(r, CornerRadius::ZERO, rgb(236, 243, 254));
    }
    let (a, b) = if selected { (Color32::WHITE, white(220)) } else { (INK, SOFT) };
    text(p, Pos2::new(r.left() + 12.0, r.center().y), Align2::LEFT_CENTER, 13.0, a, name);
    text(p, Pos2::new(r.right() - 12.0, r.center().y), Align2::RIGHT_CENTER, 11.5, b, detail);
    resp.clicked()
}

/// A sunken area (inner shadow along the top).
pub fn well(p: &Painter, r: Rect, top: Color32, bottom: Color32) {
    outline(p, r.expand(1.0).translate(egui::vec2(0.0, 1.0)), 9.0, white(210));
    gradient(p, r, 8.0, &[(0.0, top), (1.0, bottom)]);
    gradient(p, Rect::from_min_size(r.min, egui::vec2(r.width(), 10.0)), 8.0, &[(0.0, black(55)), (1.0, black(0))]);
    outline(p, r, 8.0, rgb(104, 110, 120));
}

pub fn led(p: &Painter, c: Pos2, state: Option<bool>) {
    let (hi, lo) = match state {
        Some(true) => (rgb(190, 255, 150), rgb(46, 160, 30)),
        Some(false) => (rgb(255, 180, 160), rgb(190, 34, 24)),
        None => (rgb(255, 232, 160), rgb(196, 140, 20)),
    };
    p.circle_filled(c, 9.0, rgb(110, 115, 124));
    p.circle_filled(c, 7.5, lo);
    p.circle_filled(c + egui::vec2(0.0, 1.5), 4.5, mix(lo, hi, 0.6));
    p.circle_filled(c + egui::vec2(-1.8, -3.0), 2.4, white(210));
}

fn gel_body(p: &Painter, r: Rect, radius: f32, base: Color32, light: Color32) {
    gradient(p, r.translate(egui::vec2(0.0, 2.0)), radius, &[(0.0, black(20)), (1.0, black(70))]);
    gradient(p, r, radius, &[(0.0, mix(base, Color32::BLACK, 0.12)), (0.45, base), (1.0, light)]);
    outline(p, r, radius, mix(base, Color32::BLACK, 0.45));
    let shine = Rect::from_min_max(r.min + egui::vec2(radius * 0.4, 1.5), Pos2::new(r.right() - radius * 0.4, r.top() + r.height() * 0.46));
    gradient(p, shine, shine.height() / 2.0, &[(0.0, white(225)), (1.0, white(45))]);
}

#[derive(Clone, Copy, PartialEq)]
pub enum Gel {
    Blue,
    Silver,
}

/// The pill-shaped gel button.
pub fn gel_button(ui: &mut Ui, r: Rect, label: &str, gel: Gel, enabled: bool) -> Response {
    let resp = ui.interact(r, ui.id().with(("gel", label, r.min.x as i32)), if enabled { Sense::click() } else { Sense::hover() });
    resp.widget_info(|| WidgetInfo::labeled(WidgetType::Button, enabled, label));
    let p = ui.painter();
    let down = enabled && resp.is_pointer_button_down_on();
    let (mut base, mut light) = match gel {
        Gel::Blue => (rgb(44, 118, 214), rgb(168, 230, 255)),
        Gel::Silver => (rgb(196, 201, 209), rgb(250, 251, 253)),
    };
    if !enabled {
        (base, light) = (rgb(172, 176, 184), rgb(214, 217, 222));
    } else if down {
        base = mix(base, Color32::BLACK, 0.15);
    } else if resp.hovered() || resp.has_focus() {
        base = mix(base, Color32::WHITE, 0.12);
    }
    let body = r.translate(egui::vec2(0.0, if down { 1.0 } else { 0.0 }));
    gel_body(p, body, r.height() / 2.0, base, light);
    if resp.has_focus() {
        outline(p, r.expand(3.0), r.height() / 2.0 + 3.0, rgb(60, 140, 240));
    }
    let size = (r.height() * 0.42).min(17.0);
    let (ink, shadow) = if gel == Gel::Blue && enabled { (Color32::WHITE, black(120)) } else { (if enabled { INK } else { SOFT }, white(180)) };
    text(p, body.center() + egui::vec2(0.0, 1.0), Align2::CENTER_CENTER, size, shadow, label);
    text(p, body.center(), Align2::CENTER_CENTER, size, ink, label);
    resp
}

fn glass_dot(p: &Painter, c: Pos2, on: bool) {
    p.circle_filled(c + egui::vec2(0.0, 1.0), 10.0, white(220));
    p.circle_filled(c, 10.0, rgb(116, 122, 132));
    p.circle_filled(c, 8.8, if on { rgb(46, 118, 214) } else { rgb(232, 234, 238) });
    if on {
        p.circle_filled(c + egui::vec2(0.0, 2.0), 5.5, rgb(130, 200, 255));
        p.circle_filled(c, 3.2, rgb(12, 40, 92));
    }
    p.circle_filled(c + egui::vec2(-2.0, -4.0), 3.0, white(200));
}

/// A radio button with its label and a line of help under it.
pub fn radio(ui: &mut Ui, pos: Pos2, selected: bool, title: &str, help: &str) -> bool {
    let r = Rect::from_min_size(pos, egui::vec2(480.0, 42.0));
    let resp = ui.interact(r, ui.id().with(("radio", title)), Sense::click());
    resp.widget_info(|| WidgetInfo::selected(WidgetType::RadioButton, true, selected, title));
    let p = ui.painter();
    if resp.has_focus() {
        outline(p, r, 6.0, rgb(60, 140, 240));
    }
    glass_dot(p, pos + egui::vec2(16.0, 12.0), selected);
    text(p, pos + egui::vec2(36.0, 4.0), Align2::LEFT_TOP, 14.0, INK, title);
    text(p, pos + egui::vec2(36.0, 24.0), Align2::LEFT_TOP, 11.5, SOFT, help);
    resp.clicked()
}

pub fn checkbox(ui: &mut Ui, pos: Pos2, on: &mut bool, label: &str) {
    let r = Rect::from_min_size(pos, egui::vec2(360.0, 20.0));
    let resp = ui.interact(r, ui.id().with(("check", label)), Sense::click());
    if resp.clicked() {
        *on = !*on;
    }
    let value = *on;
    resp.widget_info(|| WidgetInfo::selected(WidgetType::Checkbox, true, value, label));
    let p = ui.painter();
    let b = Rect::from_min_size(pos + egui::vec2(12.0, 2.0), egui::vec2(16.0, 16.0));
    gradient(p, b, 3.0, &[(0.0, rgb(196, 200, 208)), (0.4, rgb(255, 255, 255)), (1.0, rgb(240, 242, 245))]);
    outline(p, b, 3.0, if resp.hovered() || resp.has_focus() { rgb(52, 112, 196) } else { rgb(110, 116, 126) });
    if value {
        let s = Stroke::new(3.0_f32, rgb(24, 92, 190));
        p.line_segment([b.min + egui::vec2(3.0, 8.0), b.min + egui::vec2(7.0, 12.0)], s);
        p.line_segment([b.min + egui::vec2(7.0, 12.0), b.min + egui::vec2(15.0, 0.0)], s);
    }
    text(p, pos + egui::vec2(36.0, 10.0), Align2::LEFT_CENTER, 13.0, INK, label);
}

/// The grey-green LCD.
pub fn lcd(p: &Painter, r: Rect) {
    well(p, r, rgb(184, 204, 158), rgb(214, 228, 188));
    let mut y = r.top() + 3.0;
    while y < r.bottom() - 2.0 {
        p.line_segment([Pos2::new(r.left() + 3.0, y), Pos2::new(r.right() - 3.0, y)], Stroke::new(1.0_f32, black(9)));
        y += 3.0;
    }
}

/// The candy-stripe progress bar; `time` moves the stripes while a build runs.
pub fn progress(p: &Painter, r: Rect, fraction: f32, time: f64) {
    well(p, r, rgb(206, 210, 216), rgb(246, 247, 249));
    if fraction <= 0.0 {
        return;
    }
    let inner = r.shrink(2.0);
    let fill = Rect::from_min_size(inner.min, egui::vec2((inner.width() * fraction.min(1.0)).max(inner.height()), inner.height()));
    gradient(p, fill, 7.0, &[(0.0, rgb(130, 190, 250)), (0.5, rgb(40, 112, 212)), (1.0, rgb(120, 206, 255))]);
    let clipped = p.with_clip_rect(fill.shrink(1.0));
    let mut x = fill.left() - 24.0 + (time * 24.0).rem_euclid(24.0) as f32;
    while x < fill.right() + 20.0 {
        let pts = vec![
            Pos2::new(x, fill.bottom()),
            Pos2::new(x + 12.0, fill.bottom()),
            Pos2::new(x + 24.0, fill.top()),
            Pos2::new(x + 12.0, fill.top()),
        ];
        clipped.add(Shape::convex_polygon(pts, white(55), Stroke::NONE));
        x += 24.0;
    }
    gradient(p, Rect::from_min_max(fill.min + egui::vec2(5.0, 1.0), Pos2::new(fill.right() - 5.0, fill.center().y)), 5.0, &[(0.0, white(190)), (1.0, white(40))]);
}

/// The app's icon: a silver USB stick lying at an angle.
pub fn stick_icon(p: &Painter, c: Pos2) {
    let at = |x: f32, y: f32| {
        let (sin, cos) = (-0.62f32).sin_cos();
        Pos2::new(c.x + x * cos - y * sin, c.y + x * sin + y * cos)
    };
    let quad = |x0: f32, y0: f32, x1: f32, y1: f32, fill: Color32, dy: f32| {
        let pts = [at(x0, y0), at(x1, y0), at(x1, y1), at(x0, y1)].map(|q| q + egui::vec2(0.0, dy));
        p.add(Shape::convex_polygon(pts.to_vec(), fill, Stroke::NONE));
    };
    quad(-19.0, -9.0, 21.0, 9.0, black(60), 4.0);
    quad(-20.0, -9.0, 10.0, 9.0, rgb(30, 84, 168), 0.0);
    quad(-20.0, -9.0, 10.0, -1.0, rgb(88, 150, 226), 0.0);
    quad(-18.0, -7.5, 8.0, -4.5, white(120), 0.0);
    quad(10.0, -6.5, 21.0, 6.5, rgb(150, 156, 166), 0.0);
    quad(10.0, -6.5, 21.0, 0.0, rgb(220, 224, 230), 0.0);
    quad(14.0, -4.0, 17.0, -1.0, rgb(80, 86, 96), 0.0);
    quad(14.0, 1.0, 17.0, 4.0, rgb(80, 86, 96), 0.0);
}
