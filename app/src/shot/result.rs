//! Shows a long screenshot. Only the visible rows are unpacked, and files are written row by row.
use super::output;
use crate::{
    scene::{self, Closures, Target},
    shell::App,
};
use minimalad_capture::{scroll::fits_image, Stitcher};
use minimalad_core::K;
use minimalad_image_editor::encode;
use minimalad_platform_macos::{
    on_main,
    picture::{self, Picture},
};
use minimalad_ui::{theme, Button, Canvas, Event, Rect, Tone, Ui};
use objc2::{rc::Retained, MainThreadOnly};
use objc2_app_kit::*;
use std::{
    cell::{Cell, RefCell},
    rc::Rc,
    sync::{Arc, Mutex},
};

#[derive(Clone, Copy, PartialEq)]
enum Act {
    Close,
    Copy,
    Image,
    Pdf,
}

struct Window {
    id: u64,
    window: Retained<NSWindow>,
    canvas: Retained<Canvas>,
    _target: Retained<Target>,
    pixels: Arc<Mutex<Stitcher>>,
    size: (usize, usize),
    scale: f64,
    fits: bool,
    note: Option<K>,
    status: Cell<Option<K>>,
    busy: Cell<bool>,
}

thread_local! {
    static WINDOWS: RefCell<Vec<Rc<Window>>> = const { RefCell::new(Vec::new()) };
    static NEXT: Cell<u64> = const { Cell::new(0) };
}

fn find(id: u64) -> Option<Rc<Window>> {
    WINDOWS.with_borrow(|w| w.iter().find(|w| w.id == id).cloned())
}

/// Copies rows in small groups, so that the preview can draw between them.
fn rows(pixels: Arc<Mutex<Stitcher>>, width: usize, height: usize) -> impl FnMut(usize, &mut [u32]) {
    const GROUP: usize = 64;
    let mut cache = vec![0; GROUP * width];
    let mut first = usize::MAX;
    move |y, out| {
        let group = y / GROUP * GROUP;
        if first != group {
            let count = GROUP.min(height - group);
            pixels.lock().unwrap().copy_rows(group, &mut cache[..count * width]);
            first = group;
        }
        out.copy_from_slice(&cache[(y - group) * width..][..width]);
    }
}

pub fn show(app: &App, stitcher: Stitcher, note: Option<K>, scale: f64) {
    let mtm = app.mtm;
    let id = NEXT.replace(NEXT.get() + 1);
    let target = Target::new(
        mtm,
        move || {
            let gone = find(id);
            WINDOWS.with_borrow_mut(|w| w.retain(|w| w.id != id));
            if let (Some(w), Some(app)) = (gone, crate::shell::app()) {
                app.later(move || drop(w));
            }
        },
        || {},
    );
    let run = move |act| {
        if let Some(w) = find(id) {
            run(&w, act);
        }
    };
    let keys = move |event: Event| {
        let act = match event {
            Event::Key { code: 53, .. } => Act::Close,
            Event::Key { command: true, text, .. } if text == "c" => Act::Copy,
            Event::Key { command: true, text, .. } if text == "s" => Act::Image,
            _ => return false,
        };
        run(act);
        true
    };
    let fits = fits_image(&stitcher);
    let size = (stitcher.width, stitcher.height);
    let note = note.or((!fits).then_some(K::ShotScrollPdfOnly));
    let scene = Closures::boxed(None, move |ui, size, _| draw(ui, size, id), run, keys);
    let title = app.model.borrow().t(K::ShotScroll);
    let (w, h) = (720.0, 640.0);
    let (window, canvas) = scene::window(mtm, title, (w, h), (560.0, 420.0), scene, &target);
    let pixels = Arc::new(Mutex::new(stitcher));

    let top = if note.is_some() { 36.0 } else { 0.0 };
    let frame = Rect::new(0.0, top, w, h - top - 48.0);
    let scroll = NSScrollView::initWithFrame(NSScrollView::alloc(mtm), frame.into());
    scroll.setAutoresizingMask(
        NSAutoresizingMaskOptions::ViewWidthSizable | NSAutoresizingMaskOptions::ViewHeightSizable,
    );
    scroll.setHasVerticalScroller(true);
    scroll.setHasHorizontalScroller(true);
    scroll.setAutohidesScrollers(true);
    scroll.setDrawsBackground(false);
    let (pw, ph) = (size.0 as f64 / scale, size.1 as f64 / scale);
    let source = pixels.clone();
    let preview = Closures::<()>::boxed(
        None,
        move |ui, (w, _), visible| {
            // Whole rows around the visible part.
            let first = ((visible.y - 12.0).max(0.0) * scale) as usize;
            let last = (((visible.bottom() - 12.0) * scale).ceil().max(0.0) as usize).min(size.1);
            if first >= last {
                return;
            }
            let mut part = vec![0; (last - first) * size.0];
            source.lock().unwrap().copy_rows(first, &mut part);
            let image = Picture::new(size.0, last - first, part).image();
            let x = ((w - pw) / 2.0).max(12.0);
            ui.p.image(&image, Rect::new(x, 12.0 + first as f64 / scale, pw, (last - first) as f64 / scale));
        },
        |()| {},
        keys,
    );
    let page = Canvas::new(mtm, Rect::new(0.0, 0.0, (pw + 24.0).max(w - 16.0), ph + 24.0), preview);
    scroll.setDocumentView(Some(&page));
    canvas.addSubview(&scroll);
    window.makeFirstResponder(Some(&page));
    let w = Window {
        id,
        window: window.clone(),
        canvas,
        _target: target,
        pixels,
        size,
        scale,
        fits,
        note,
        status: Cell::default(),
        busy: Cell::default(),
    };
    WINDOWS.with_borrow_mut(|all| all.push(Rc::new(w)));
    scene::bring_forward(mtm, &window);
}

fn draw(ui: &mut Ui<Act>, (w, h): (f64, f64), id: u64) {
    let (Some(app), Some(window)) = (crate::shell::app(), find(id)) else { return };
    let m = app.model.borrow();
    let t = ui.t;
    ui.p.rect(Rect::new(0.0, 0.0, w, h), t.window);
    if let Some(note) = window.note {
        let r = Rect::new(0.0, 0.0, w, 36.0);
        ui.p.rect(r, t.control);
        let mut r = r.inset(14.0, 0.0);
        ui.p.symbol("info.circle.fill", r.take_left(18.0), 13.0, minimalad_ui::Weight::Medium, t.accent);
        r.take_left(8.0);
        ui.p.text(m.t(note), r, theme::caption(), t.text, 0.0);
    }
    let bar = Rect::new(0.0, h - 48.0, w, 48.0);
    ui.p.rect(bar, t.card);
    ui.p.rect(Rect { h: 1.0, ..bar }, t.border);
    let mut r = bar.inset(14.0, 10.0);
    let mut buttons = vec![(K::ShotSavePdf, Act::Pdf, !window.fits)];
    if window.fits {
        buttons.extend([(K::ShotSaveImage, Act::Image, true), (K::ShotCopy, Act::Copy, false)]);
    }
    buttons.push((K::ShotClose, Act::Close, false));
    for (key, act, primary) in buttons {
        let tone = if primary { Tone::Primary } else { Tone::default() };
        let style = Button { text: m.t(key), tone, disabled: window.busy.get(), ..Default::default() };
        let width = ui.button_width(&style);
        ui.button(r.take_right(width), style, act);
        r.take_right(8.0);
    }
    let size = format!("{} × {}", window.size.0, window.size.1);
    let text = window.status.get().map_or(size, |k| m.t(k).into());
    ui.p.text(&text, r, theme::caption().digits(), t.text2, 0.0);
}

fn run(w: &Rc<Window>, act: Act) {
    let Some(app) = crate::shell::app().filter(|_| !w.busy.get()) else { return };
    let formats: &[&str] = match act {
        Act::Close => return w.window.close(),
        Act::Copy | Act::Image if !w.fits => return,
        Act::Pdf => &["pdf"],
        _ => &output::FORMATS,
    };
    let path = if act == Act::Copy {
        None
    } else {
        match app.ask_for_file(formats) {
            None => return,
            path => path,
        }
    };
    w.busy.set(true);
    w.status.set(Some(K::ShotSaving));
    w.canvas.redraw();
    let ((width, height), dpi, id) = (w.size, 72.0 * w.scale, w.id);
    let mut rows = rows(w.pixels.clone(), width, height);
    std::thread::spawn(move || {
        let result = match &path {
            Some(path) => output::write_rows(path, width, height, dpi, &mut rows).map(|()| Vec::new()),
            None => {
                let mut png = Vec::new();
                encode::png(&mut png, width, height, dpi, &mut rows).map(|()| png)
            }
        };
        on_main(move || {
            let ok = result.is_ok();
            let w = find(id);
            if let Some(w) = &w {
                w.busy.set(false);
                w.status.set((ok && path.is_none()).then_some(K::ShotColorCopied));
                w.canvas.redraw();
            }
            match (path, result) {
                (None, Ok(png)) => {
                    picture::copy_png(&png);
                }
                (None, Err(e)) => eprintln!("MinimalAD: {e}"),
                (Some(path), result) => {
                    super::saved(&path, result.map(|_| ()));
                    if let Some(w) = w.filter(|_| ok) {
                        w.window.close();
                    }
                }
            }
        });
    });
}
