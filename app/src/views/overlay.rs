//! What lies over the frozen screen while a screenshot is taken: selection, annotations and the toolbar.
use crate::views::annotate::Backdrop;
use minimalad_core::{Edges, Lang, PixelRect, K};
use minimalad_image_editor::editor::{Command, Editor, Item, Tool};
use minimalad_ui::{theme, Button, Color, Font, Hit, Input, Painter, Rect, Role, Tone, Ui, Weight};
use std::hash::{DefaultHasher, Hash, Hasher};

const ACCENT: Color = Color(0x3285_FFFF);
const PANEL: Color = Color(0x1320_37F2);
const SOFT: Color = Color(0xCBD9_EDFF);
const DIM: Color = Color(0x0A14_2880);
const WHITE: Color = Color(0xFFFF_FFFF);
const BAR: f64 = 33.0;
const LENS: (f64, f64) = (151.0, 194.0);

pub fn rect(r: PixelRect) -> Rect {
    Rect::new(r.x.into(), r.y.into(), r.w.into(), r.h.into())
}

fn size_of_item(item: &Item) -> f64 {
    match item {
        Item::Button { .. } => 27.0,
        Item::Dot { .. } => 24.0,
        Item::Separator => 5.0,
    }
}

fn bar_width(items: &[Item]) -> f64 {
    items.iter().map(size_of_item).sum::<f64>() + 2.0 * (items.len().max(1) - 1) as f64 + 8.0
}

/// Places of the toolbar and of the options below or above it.
pub fn bars(e: &Editor) -> (Option<Rect>, Option<Rect>) {
    if !e.shows_toolbar() {
        return (None, None);
    }
    let width = bar_width(&e.toolbar());
    let (x, y) = e.selection.place_toolbar(width, BAR, 8.0, e.bounds);
    let options = e.options();
    let options = (!options.is_empty()).then(|| {
        let (w, screen) = (bar_width(&options), rect(e.bounds));
        let below = y + BAR + 4.0;
        let is_above = y + BAR <= f64::from(e.selection.y);
        let fits = !is_above && below + BAR <= screen.h;
        let top = if fits || y - 4.0 - BAR < 0.0 { below } else { y - 4.0 - BAR };
        Rect::new(x.min(screen.w - w - 4.0).max(4.0), top, w, BAR)
    });
    (Some(Rect::new(x, y, width, BAR)), options)
}

fn lens(e: &Editor) -> Option<Rect> {
    let (x, y) = e.cursor.filter(|_| e.tool == Tool::ColorPicker)?;
    let gap = 18.0;
    let place = |v: f64, size: f64, max: i32| if v + gap + size <= max.into() { v + gap } else { v - gap - size };
    Some(Rect::new(place(x, LENS.0, e.bounds.w), place(y, LENS.1, e.bounds.h), LENS.0, LENS.1))
}

fn badge(e: &Editor) -> Rect {
    let s = rect(e.selection);
    let y = if s.y - 29.0 < 4.0 { s.y + 6.0 } else { s.y - 29.0 };
    Rect::new(s.x.min(f64::from(e.bounds.w) - 114.0), y, 110.0, 23.0)
}

/// Parts of the overlay that change on their own: where each one is, and a number that changes with its look.
/// Only parts that differ from the last time are drawn again.
pub fn parts(e: &Editor, input: Input) -> Vec<(Rect, u64)> {
    let hash = |v: &dyn Fn(&mut DefaultHasher)| {
        let mut h = DefaultHasher::new();
        v(&mut h);
        h.finish()
    };
    let nothing = (Rect::default(), 0);
    let selection = if e.selection.is_empty() {
        nothing
    } else {
        (rect(e.selection).inset(-8.0, -8.0), hash(&|h| (e.selection, e.marks().len()).hash(h)))
    };
    let preview = e.preview().map_or(nothing, |m| {
        let (x, y, w, h) = m.bounds();
        let reach = m.width * 2.0 + 14.0;
        (Rect::new(x, y, w, h).inset(-reach, -reach), m.points.len() as u64 ^ (w * 64.0) as u64 ^ (h * 4096.0) as u64)
    });
    let brush = e.brush().map_or(nothing, |((x, y), d)| {
        let r = d / 2.0 + 2.0;
        (Rect::new(x - r, y - r, 2.0 * r, 2.0 * r), 1)
    });
    let lens = lens(e).map_or(nothing, |r| (r, hash(&|h| e.cursor.map(|c| (c.0.to_bits(), c.1.to_bits())).hash(h))));
    let window = e.window_under_pointer().map_or(nothing, |w| (rect(w).inset(-2.0, -2.0), hash(&|h| w.hash(h))));
    let hint = if e.selection.is_empty() { u64::from(e.is_idle()) } else { 2 };
    let (bar, options) = bars(e);
    // Tooltips appear next to the bars, so the area around them belongs to them.
    let around = |r: Option<Rect>, id: u64| {
        r.map_or(nothing, |r| {
            let over = input.pointer.filter(|p| r.contains(*p)).map(|p| (p.0 as i64 / 4, input.down));
            let look = hash(&|h| {
                (id, over, e.tool as u8, e.marks().len(), format!("{:?}", e.choices)).hash(h);
            });
            (r.inset(-180.0, -44.0), look)
        })
    };
    vec![
        selection,
        if e.selection.is_empty() { nothing } else { (badge(e), 1) },
        preview,
        brush,
        lens,
        window,
        (Rect::new(0.0, 36.0, e.bounds.w.into(), 48.0), hint),
        around(bar, 1),
        around(options, 2),
    ]
}

/// Draws everything above the frozen picture and returns the buttons.
pub fn draw(p: &Painter, e: &Editor, back: &Backdrop, lang: Lang, input: Input) -> Vec<Hit<Command>> {
    let all = rect(e.bounds);
    let s = rect(e.selection);
    if e.selection.is_empty() {
        match e.window_under_pointer().map(rect) {
            Some(w) => {
                p.around(all, w, DIM);
                p.border(w, 2.0, 2.0, ACCENT);
            }
            None => p.rect(all, DIM),
        }
        if e.is_idle() {
            hint(p, all.w, lang);
        }
    } else {
        p.clipped(s, 0.0, || {
            e.marks().iter().chain(e.preview().as_ref()).for_each(|m| back.draw_mark(p, m));
        });
        p.around(all, s, DIM);
        p.border(s.inset(-2.0, -2.0), 0.0, 2.0, ACCENT);
        for handle in Edges::HANDLES {
            let (x, y) = e.selection.handle(handle);
            let dot = Rect::new(x - 4.5, y - 4.5, 9.0, 9.0);
            p.ellipse(dot, ACCENT, None);
            p.ellipse(dot, WHITE, Some(1.5));
        }
        let pixels = |v: f64| (v * back.scale).round();
        let b = badge(e);
        p.fill(b, 6.0, PANEL);
        let text = format!("{} × {}", pixels(s.w), pixels(s.h));
        p.text(&text, b, Font::new(12.0, Weight::Semibold).digits(), WHITE, 0.5);
    }
    if let Some(r) = lens(e) {
        magnifier(p, e, back, lang, r);
    } else if let Some(((x, y), d)) = e.brush() {
        let r = Rect::new(x - d / 2.0, y - d / 2.0, d, d);
        match e.brush_color() {
            Some(c) => p.ellipse(r, Color::rgb(c).alpha(if e.tool == Tool::Marker { 0.5 } else { 1.0 }), None),
            None => p.ellipse(r, ACCENT, Some(1.5)),
        }
    }
    let mut ui = Ui::new(p, &theme::LIGHT, input, all);
    let (main, options) = bars(e);
    let mut tip = None;
    if let Some(r) = main {
        bar(&mut ui, r, e.toolbar(), lang, &mut tip);
    }
    if let Some(r) = options {
        bar(&mut ui, r, e.options(), lang, &mut tip);
    }
    if let Some((over, text)) = tip {
        tooltip(p, over, &text, all, [main, options]);
    }
    ui.hits
}

fn bar(ui: &mut Ui<Command>, r: Rect, items: Vec<Item>, lang: Lang, tip: &mut Option<(Rect, String)>) {
    let t = ui.t;
    ui.p.fill(r, 9.0, t.card);
    ui.p.border(r, 9.0, 1.0, t.input_border);
    let mut x = r.x + 4.0;
    for item in items {
        let w = size_of_item(&item);
        let cell = Rect::new(x, r.y + (r.h - 27.0) / 2.0, w, 27.0);
        x += w + 2.0;
        let label = match item {
            Item::Separator => {
                ui.p.rect(Rect::new(cell.x + 2.0, r.y + 8.5, 1.0, 16.0), t.input_border);
                continue;
            }
            Item::Button { symbol, tip, command, on, enabled, primary } => {
                let hint = lang.t(tip);
                let tone = if primary { Tone::Primary } else { Tone::Quiet };
                let style = Button { symbol: Some(symbol), hint, on, tone, disabled: !enabled, ..Default::default() };
                ui.button(cell, style, command);
                hint.to_string()
            }
            Item::Dot { diameter: d, color, tip, command, on } => {
                let label = tip.map_or_else(|| format!("#{color:06X}"), |k| lang.t(k).into());
                let (over, _) = ui.hit(cell, Role::Button, &label, Some(on), command);
                let (cx, cy) = (cell.x + cell.w / 2.0, cell.y + cell.h / 2.0);
                let ring = Rect::new(cx - 11.0, cy - 11.0, 22.0, 22.0);
                if over {
                    ui.p.fill(ring, 11.0, t.control);
                }
                if on {
                    ui.p.border(ring, 11.0, 2.0, t.accent);
                }
                let dot = Rect::new(cx - d / 2.0, cy - d / 2.0, d, d);
                ui.p.ellipse(dot, Color::rgb(color), None);
                ui.p.ellipse(dot, Color::rgb(0).alpha(0.25), Some(1.0));
                label
            }
        };
        if ui.input.pointer.is_some_and(|p| cell.contains(p)) {
            *tip = Some((cell, label));
        }
    }
}

fn tooltip(p: &Painter, over: Rect, text: &str, all: Rect, bars: [Option<Rect>; 2]) {
    let font = Font::new(11.5, Weight::Medium);
    let (w, h) = (p.text_width(text, font) + 16.0, 24.0);
    let x = (over.x + over.w / 2.0 - w / 2.0).min(all.w - w - 6.0).max(6.0);
    let free = |r: &Rect| r.y >= 6.0 && r.bottom() <= all.h - 6.0 && !bars.iter().flatten().any(|b| b.intersects(*r));
    // Above or below the button, or beyond the other bar.
    let tries = [over.y - h - 9.0, over.bottom() + 9.0, over.y - h - 46.0, over.bottom() + 46.0];
    let mut places = tries.into_iter().map(|y| Rect::new(x, y, w, h));
    let first = places.clone().next().unwrap();
    let r = places.find(free).unwrap_or(first);
    p.fill(r, 6.0, PANEL.alpha(0.97));
    p.border(r, 6.0, 1.0, Color(0x526B_91E6));
    p.text(text, r, font, WHITE, 0.5);
}

fn hint(p: &Painter, width: f64, lang: Lang) {
    let (font, small) = (Font::new(13.0, Weight::Medium), Font::new(12.0, Weight::Regular));
    let (text, cancel) = (lang.t(K::ShotDragHint), lang.t(K::ShotCancel));
    let (tw, cw) = (p.text_width(text, font), p.text_width(cancel, small));
    let w = 16.0 + 18.0 + 8.0 + tw + 14.0 + 34.0 + 6.0 + cw + 16.0;
    let r = Rect::new((width - w) / 2.0, 42.0, w, 36.0);
    p.fill(r, 18.0, PANEL);
    let mut inner = r.inset(16.0, 0.0);
    p.symbol("viewfinder", inner.take_left(18.0), 14.0, Weight::Medium, Color(0x83B9_FFFF));
    inner.take_left(8.0);
    p.text(text, inner.take_left(tw + 1.0), font, WHITE, 0.0);
    inner.take_left(13.0);
    let key = inner.take_left(34.0).inset(0.0, 8.5);
    p.fill(key, 4.0, WHITE.alpha(0.16));
    p.text("Esc", key, Font::new(11.5, Weight::Medium), WHITE, 0.5);
    inner.take_left(6.0);
    p.text(cancel, inner, small, SOFT, 0.0);
}

fn magnifier(p: &Painter, e: &Editor, back: &Backdrop, lang: Lang, r: Rect) {
    const CELLS: i64 = 15;
    let Some((x, y)) = e.cursor else { return };
    let (px, py) = back.pixel_at(x, y);
    let color = back.picture.color(px, py);
    p.fill(r, 10.0, PANEL.alpha(0.96));
    p.border(r, 10.0, 1.0, Color(0x6579_94FF));
    let grid = Rect::new(r.x + 8.0, r.y + 8.0, 135.0, 135.0);
    p.rect(grid, Color::rgb(0));
    let side = grid.w / CELLS as f64;
    let half = CELLS / 2;
    for dy in 0..CELLS {
        for dx in 0..CELLS {
            let (sx, sy) = (px as i64 + dx - half, py as i64 + dy - half);
            let inside = |v: i64, max: usize| (0..max as i64).contains(&v);
            if inside(sx, back.picture.width) && inside(sy, back.picture.height) {
                let cell = Rect::new(grid.x + dx as f64 * side, grid.y + dy as f64 * side, side, side);
                p.rect(cell, Color::rgb(back.picture.color(sx as usize, sy as usize)));
            }
        }
    }
    let middle = Rect::new(grid.x + half as f64 * side, grid.y + half as f64 * side, side, side);
    p.border(middle.inset(-1.0, -1.0), 0.0, 1.0, Color::rgb(0));
    p.border(middle, 0.0, 1.0, WHITE);
    let swatch = Rect::new(r.x + 8.0, r.y + 150.0, 16.0, 16.0);
    p.fill(swatch, 4.0, Color::rgb(color));
    p.border(swatch, 4.0, 1.0, WHITE);
    let line = Rect::new(r.x + 30.0, r.y + 149.0, 110.0, 18.0);
    p.text(&format!("#{color:06X}"), line, Font::new(13.0, Weight::Semibold).digits(), WHITE, 0.0);
    let copied = e.copied.is_some_and(|(x, y)| back.pixel_at(x, y) == (px, py));
    let detail = if copied {
        lang.t(K::ShotColorCopied).into()
    } else {
        format!("RGB {}, {}, {}", color >> 16, color >> 8 & 0xFF, color & 0xFF)
    };
    let line = Rect::new(r.x + 8.0, r.y + 169.0, 135.0, 18.0);
    p.text(&detail, line, Font::new(11.5, Weight::Regular).digits(), SOFT, 0.0);
}
