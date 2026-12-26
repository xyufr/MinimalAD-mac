//! Screen recording from choosing the area to the finished file: windows, shortcuts and the control bar.
use crate::{
    scene::{Closures, Panel},
    shell::{app, App},
    shot,
};
use minimalad_config::{save_folder, MouseEffect};
use minimalad_core::{time, Edges, Hotkey, PixelRect, K};
use minimalad_platform_macos::{
    capture::{self, Screen},
    dialog, hotkey, notify, on_main,
    picture::Picture,
    record::{Job, Recorder},
};
use minimalad_recorder::{resize_area, MIN_SIZE};
use minimalad_ui::{theme, Button, Canvas, Color, Event, Font, Painter, Rect, Tone, Ui, Weight};
use objc2::{rc::Retained, runtime::AnyObject, MainThreadMarker, MainThreadOnly};
use objc2_app_kit::*;
use objc2_foundation::{NSFileManager, NSPoint, NSRect, NSString, NSTimer, NSURL};
use std::{
    cell::{Cell, RefCell},
    path::PathBuf,
    rc::Rc,
    time::Duration,
};

pub const ESCAPE_SLOT: u32 = 3;
const ESCAPE: Hotkey = Hotkey { key: 53, mods: 0 };
pub const BAR: (f64, f64) = (560.0, 48.0);
const BLUE: Color = Color(0x3285_FFFF);
const RED: Color = Color(0xF522_2DFF);
const NAVY: Color = Color(0x1320_37F2);
const WHITE: Color = Color(0xFFFF_FFFF);

/// Everything about one recording once its area is chosen.
struct Session {
    screen: Screen,
    /// Frame of the display in Cocoa's coordinates.
    frame: NSRect,
    /// In pixels of the display.
    area: Cell<PixelRect>,
    /// What is dragged, and the area when it began.
    drag: Cell<Option<(Edges, PixelRect)>>,
    bar: Retained<Panel>,
    bar_canvas: Retained<Canvas>,
    bar_origin: Cell<Option<NSPoint>>,
    /// The adjustable frame before the start, then the red one.
    border: RefCell<Option<(Retained<Panel>, Retained<Canvas>)>>,
    recorder: RefCell<Option<Recorder>>,
    muted: Cell<bool>,
    stopping: Cell<bool>,
    canceled: Cell<bool>,
    timer: RefCell<Option<Retained<NSTimer>>>,
    clicks: RefCell<Vec<Retained<AnyObject>>>,
    shown: RefCell<String>,
}

enum Phase {
    Capturing,
    Choosing(Vec<Retained<Panel>>),
    Open(Rc<Session>),
}

thread_local! {
    static PHASE: RefCell<Option<Phase>> = const { RefCell::new(None) };
}

fn session() -> Option<Rc<Session>> {
    PHASE.with_borrow(|p| match p {
        Some(Phase::Open(s)) => Some(s.clone()),
        _ => None,
    })
}

/// Completes the file before the app quits.
pub fn finish() {
    let Some(s) = session() else { return };
    if let Some(r) = &*s.recorder.borrow() {
        r.stop();
        r.wait(Duration::from_secs(10));
    };
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Act {
    Effect,
    Sound,
    Pause,
    Cancel,
    StartOrStop,
}

impl App {
    /// Chooses an area, or starts or stops the recording whose area is chosen.
    pub(crate) fn toggle_recording(&self) {
        if let Some(s) = session() {
            return s.act(Act::StartOrStop);
        }
        if PHASE.with_borrow(Option::is_some) || shot::is_busy() || !self.may_capture() {
            return;
        }
        PHASE.set(Some(Phase::Capturing));
        let list: Vec<Screen> = shot::screens(self.mtm).into_iter().map(|s| s.0).collect();
        std::thread::spawn(move || {
            let shots = capture::all(&list);
            on_main(move || {
                let Some(app) = app() else { return };
                app.dismiss_menus();
                match shots {
                    Ok(shots) => app.choose_area(shots),
                    Err(e) => {
                        PHASE.set(None);
                        app.shot_failed(&e);
                    }
                }
            });
        });
    }

    pub(crate) fn cancel_recording(&self) {
        match session() {
            Some(s) => s.act(Act::Cancel),
            None => stop_choosing(),
        }
    }

    fn choose_area(&self, shots: Vec<(Screen, Picture)>) {
        let frames = shot::screens(self.mtm);
        let mouse = NSEvent::mouseLocation();
        let mut panels = Vec::new();
        for (screen, picture) in shots {
            let Some((_, frame)) = frames.iter().find(|(s, _)| s.id == screen.id).copied() else { continue };
            let here = shot::contains(frame, mouse);
            let panel = Panel::borderless(self.mtm, frame);
            panel.setLevel(NSScreenSaverWindowLevel);
            panel.setHasShadow(false);
            panel.setAnimationBehavior(NSWindowAnimationBehavior::None);
            let image = picture.image();
            let (selected, set) = {
                let area = Rc::new(Cell::new(None::<Rect>));
                (area.clone(), area)
            };
            let slot: Rc<RefCell<Option<objc2::rc::Weak<Canvas>>>> = Rc::default();
            let canvas_slot = slot.clone();
            let scene = Closures::<()>::boxed(
                None,
                move |ui, size, _| {
                    let all = Rect::new(0.0, 0.0, size.0, size.1);
                    ui.p.smooth(false);
                    ui.p.image(&image, all);
                    let hint = app().filter(|_| here).map(|a| a.model.borrow().t(K::RecordDragHint));
                    draw_chooser(ui.p, all, selected.get(), screen.scale, hint);
                },
                |()| {},
                move |event| {
                    NSCursor::crosshairCursor().set();
                    let all = Rect::new(0.0, 0.0, screen.width, screen.height);
                    match event {
                        Event::Click => chosen(screen, frame, all),
                        Event::Drag(dx, dy) => {
                            let now = NSEvent::mouseLocation();
                            let (x, y) = (now.x - frame.origin.x, frame.origin.y + frame.size.height - now.y);
                            let r = PixelRect::from_points(
                                (x - dx) * screen.scale,
                                (y + dy) * screen.scale,
                                x * screen.scale,
                                y * screen.scale,
                                bounds(screen),
                            );
                            set.set(Some(points(r, screen.scale)));
                            if let Some(c) = canvas_slot.borrow().as_ref().and_then(objc2::rc::Weak::load) {
                                c.redraw();
                            }
                        }
                        Event::DragEnd => {
                            if let Some(r) = set.take() {
                                chosen(screen, frame, r);
                            }
                        }
                        Event::RightClick | Event::Key { code: 53, .. } => stop_choosing(),
                        _ => return false,
                    }
                    true
                },
            );
            let canvas = Canvas::new(self.mtm, Rect::new(0.0, 0.0, screen.width, screen.height), scene);
            slot.replace(Some(objc2::rc::Weak::from_retained(&canvas)));
            panel.setContentView(Some(&canvas));
            panel.makeFirstResponder(Some(&canvas));
            panel.orderFrontRegardless();
            if here || panels.is_empty() {
                panel.makeKeyWindow();
            }
            panels.push(panel);
        }
        PHASE.set((!panels.is_empty()).then_some(Phase::Choosing(panels)));
    }

    fn open_session(&self, screen: Screen, frame: NSRect, area: PixelRect) {
        let mtm = self.mtm;
        let bar = hud(mtm, NSScreenSaverWindowLevel);
        let scene = Closures::boxed(
            Some(&theme::DARK),
            |ui, size, _| {
                if let (Some(app), Some(s)) = (app(), session()) {
                    draw_bar(ui, size, &s.state(), app.model.borrow().lang());
                }
            },
            |act| {
                if let Some(s) = session() {
                    s.act(act);
                }
            },
            |event| session().is_some_and(|s| s.drag_bar(&event)),
        );
        let bar_canvas = Canvas::new(mtm, Rect::new(0.0, 0.0, BAR.0, BAR.1), scene);
        bar.setContentView(Some(&bar_canvas));
        let border = hud(mtm, NSScreenSaverWindowLevel - 1);
        let scene = Closures::<()>::boxed(
            None,
            |ui, _, _| {
                if let Some(s) = session() {
                    draw_editor(ui.p, s.area.get(), s.screen, s.drag.get().is_some());
                }
            },
            |()| {},
            |event| session().is_some_and(|s| s.adjust(&event)),
        );
        let canvas = Canvas::new(mtm, Rect::new(0.0, 0.0, screen.width, screen.height), scene);
        border.setContentView(Some(&canvas));
        border.setFrame_display(frame, true);
        let s = Rc::new(Session {
            screen,
            frame,
            area: Cell::new(area),
            drag: Cell::default(),
            bar,
            bar_canvas,
            bar_origin: Cell::default(),
            border: RefCell::new(Some((border.clone(), canvas))),
            recorder: RefCell::default(),
            muted: Cell::default(),
            stopping: Cell::default(),
            canceled: Cell::default(),
            timer: RefCell::default(),
            clicks: RefCell::default(),
            shown: RefCell::default(),
        });
        PHASE.set(Some(Phase::Open(s.clone())));
        s.place_bar();
        border.orderFrontRegardless();
        s.bar.orderFrontRegardless();
        listen_for_escape(true);
        let block = block2::RcBlock::new(|_| {
            if let Some(s) = session() {
                s.refresh();
            }
        });
        // SAFETY: the block takes the timer argument that the API passes, and runs on this thread's run loop.
        let timer = unsafe { NSTimer::scheduledTimerWithTimeInterval_repeats_block(0.25, true, &block) };
        timer.setTolerance(0.05);
        s.timer.replace(Some(timer));
    }

    fn recording_done(&self, result: Result<PathBuf, String>) {
        let Some(Phase::Open(s)) = PHASE.take() else { return };
        s.close();
        self.model.borrow_mut().recording = false;
        let (key, detail) = match &result {
            Err(e) => (K::RecordFailedFmt, e.clone()),
            Ok(path) if s.canceled.get() => {
                discard(path);
                (K::RecordCanceled, String::new())
            }
            Ok(path) => {
                dialog::reveal(path);
                (K::RecordSavedFmt, path.file_name().unwrap_or_default().to_string_lossy().into_owned())
            }
        };
        self.say(key, &detail);
        if key != K::RecordSavedFmt {
            let text = self.model.borrow().lang().tf(key, &[detail.into()]);
            notify::show("recording", "MinimalAD", &text);
        }
        self.redraw_all();
    }
}

/// Moves a canceled video to the Trash: Escape is easy to press by mistake.
fn discard(video: &std::path::Path) {
    let url = NSURL::fileURLWithPath(&NSString::from_str(&video.to_string_lossy()));
    if let Err(e) = NSFileManager::defaultManager().trashItemAtURL_resultingItemURL_error(&url, None) {
        eprintln!("MinimalAD: the canceled video stays in its folder: {}", e.localizedDescription());
    }
}

fn hud(mtm: MainThreadMarker, level: NSWindowLevel) -> Retained<Panel> {
    let panel = Panel::borderless(mtm, NSRect::default());
    panel.setLevel(level);
    panel.setHasShadow(false);
    panel.setBecomesKeyOnlyIfNeeded(true);
    panel.setAnimationBehavior(NSWindowAnimationBehavior::None);
    panel.setSharingType(NSWindowSharingType::None);
    panel
}

fn bounds(s: Screen) -> PixelRect {
    PixelRect::new(0, 0, (s.width * s.scale).round() as i32, (s.height * s.scale).round() as i32)
}

fn points(r: PixelRect, scale: f64) -> Rect {
    let [x, y, w, h] = [r.x, r.y, r.w, r.h].map(|v| f64::from(v) / scale);
    Rect::new(x, y, w, h)
}

fn stop_choosing() {
    let choosing = PHASE.with_borrow(|p| matches!(p, Some(Phase::Choosing(_))));
    if let Some(Phase::Choosing(panels)) = choosing.then(|| PHASE.take()).flatten() {
        panels.iter().for_each(|p| p.orderOut(None));
        if let Some(app) = app() {
            app.later(move || drop(panels));
        }
    }
}

fn chosen(screen: Screen, frame: NSRect, r: Rect) {
    let px = |v: f64| (v * screen.scale).round() as i32;
    let area = PixelRect::new(px(r.x), px(r.y), px(r.w), px(r.h)).intersect(bounds(screen));
    // Too small to record; the user can try again.
    if area.w < MIN_SIZE || area.h < MIN_SIZE {
        return;
    }
    stop_choosing();
    if let Some(app) = app() {
        app.open_session(screen, frame, area);
    }
}

fn listen_for_escape(on: bool) {
    thread_local! {
        static LISTENING: Cell<bool> = const { Cell::new(false) };
    }
    if LISTENING.get() != on {
        if on {
            LISTENING.set(hotkey::register(ESCAPE_SLOT, ESCAPE));
        } else {
            hotkey::unregister(ESCAPE_SLOT);
            LISTENING.set(false);
        }
    }
}

/// What the control bar shows.
#[derive(Clone, PartialEq)]
pub struct BarState {
    pub started: bool,
    pub paused: bool,
    pub stopping: bool,
    pub canceled: bool,
    pub sound: bool,
    pub muted: bool,
    pub effect: MouseEffect,
    pub seconds: u64,
}

impl Session {
    fn state(&self) -> BarState {
        let r = self.recorder.borrow();
        BarState {
            started: r.is_some(),
            paused: r.as_ref().is_some_and(Recorder::is_paused),
            stopping: self.stopping.get(),
            canceled: self.canceled.get(),
            sound: r.as_ref().is_none_or(Recorder::has_sound),
            muted: self.muted.get(),
            effect: app().map(|a| a.model.borrow().config.recording_mouse_effect).unwrap_or(MouseEffect::Colors),
            seconds: r.as_ref().map_or(0.0, Recorder::elapsed) as u64,
        }
    }

    fn act(&self, act: Act) {
        let Some(app) = app().filter(|_| !self.stopping.get()) else { return };
        match act {
            Act::Effect => {
                let next = {
                    let mut m = app.model.borrow_mut();
                    m.config.recording_mouse_effect = m.config.recording_mouse_effect.next();
                    m.config.recording_mouse_effect
                };
                app.save_settings();
                if let Some(r) = &*self.recorder.borrow() {
                    r.set_effect(next);
                }
            }
            Act::Sound => {
                self.muted.set(!self.muted.get());
                if let Some(r) = &*self.recorder.borrow() {
                    r.set_muted(self.muted.get());
                }
            }
            Act::Pause => {
                if let Some(r) = &*self.recorder.borrow() {
                    r.set_paused(!r.is_paused());
                }
            }
            Act::StartOrStop if self.recorder.borrow().is_none() => self.start(&app),
            Act::StartOrStop => self.stop(),
            Act::Cancel if self.recorder.borrow().is_none() => {
                PHASE.set(None);
                self.close();
            }
            Act::Cancel => {
                self.canceled.set(true);
                self.stop();
            }
        }
        self.bar_canvas.redraw();
    }

    fn start(&self, app: &App) {
        let (folder, effect) = {
            let c = &app.model.borrow().config;
            (save_folder::current(c.recording_save_folder.as_deref()), c.recording_mouse_effect)
        };
        let stamp = time::local_stamp(time::now());
        let name =
            |i: u32| if i == 1 { format!("MinimalAD_{stamp}.mp4") } else { format!("MinimalAD_{stamp} {i}.mp4") };
        let path = (1..).map(|i| folder.join(name(i))).find(|p| !p.exists()).expect("an unused name");
        // The red frame replaces the adjustable one. It lies outside of the area and is hidden from the video.
        if let Some((panel, canvas)) = self.border.take() {
            let area = points(self.area.get(), self.screen.scale).inset(-2.0, -2.0);
            panel.setIgnoresMouseEvents(true);
            let scene = Closures::<()>::boxed(
                None,
                |ui, (w, h), _| ui.p.border(Rect::new(0.0, 0.0, w, h), 0.0, 2.0, RED),
                |()| {},
                |_| false,
            );
            let red = Canvas::new(app.mtm, Rect::new(0.0, 0.0, area.w, area.h), scene);
            panel.setContentView(Some(&red));
            panel.setFrame_display(self.on_screen(area), true);
            app.later(move || drop(canvas));
            self.border.replace(Some((panel, red)));
        }
        let mut hidden = vec![self.bar.windowNumber() as u32];
        hidden.extend(self.border.borrow().as_ref().map(|b| b.0.windowNumber() as u32));
        let job = Job { screen: self.screen, area: self.area.get(), hidden, path, effect };
        let recorder = Recorder::start(job, |result| {
            on_main(move || {
                if let Some(app) = crate::shell::app() {
                    app.recording_done(result);
                }
            });
        });
        recorder.set_muted(self.muted.get());
        self.recorder.replace(Some(recorder));
        self.watch_clicks();
        app.model.borrow_mut().recording = true;
        app.redraw_all();
    }

    fn stop(&self) {
        self.stopping.set(true);
        listen_for_escape(false);
        if let Some(r) = &*self.recorder.borrow() {
            r.stop();
        }
        if let Some((panel, _)) = &*self.border.borrow() {
            panel.orderOut(None);
        }
    }

    fn close(&self) {
        listen_for_escape(false);
        if let Some(timer) = self.timer.take() {
            timer.invalidate();
        }
        for monitor in self.clicks.take() {
            // SAFETY: an object that adding a monitor returned, removed once.
            unsafe { NSEvent::removeMonitor(&monitor) };
        }
        self.bar.orderOut(None);
        if let Some((panel, _)) = &*self.border.borrow() {
            panel.orderOut(None);
        }
        // The click that closes the bar may still run inside it.
        if let (Some(app), border) = (app(), self.border.take()) {
            let bar = (self.bar.clone(), self.bar_canvas.clone());
            app.later(move || drop((bar, border)));
        }
    }

    fn refresh(&self) {
        // Escape keeps its meaning while one of our own windows has the keyboard.
        let application = NSApplication::sharedApplication(self.bar.mtm());
        let busy = application.isActive() && application.keyWindow().is_some();
        listen_for_escape(!busy && !self.stopping.get());
        let s = self.state();
        let shown = format!("{}{}{}", s.seconds, s.sound, s.paused);
        if self.shown.replace(shown.clone()) != shown {
            self.bar_canvas.redraw();
        }
    }

    /// From points of the display to Cocoa's coordinates.
    fn on_screen(&self, r: Rect) -> NSRect {
        let top = self.frame.origin.y + self.frame.size.height;
        Rect::new(self.frame.origin.x + r.x, top - r.bottom(), r.w, r.h).into()
    }

    fn place_bar(&self) {
        let r = points(self.area.get(), self.screen.scale);
        let round = |v: f64| v.round() as i32;
        let area = PixelRect::new(round(r.x), round(r.y), round(r.w), round(r.h));
        let all = PixelRect::new(0, 0, self.screen.width as i32, self.screen.height as i32);
        let (x, y) = area.place_toolbar(BAR.0, BAR.1, 12.0, all);
        self.bar.setFrame_display(self.on_screen(Rect::new(x, y, BAR.0, BAR.1)), true);
    }

    fn drag_bar(&self, event: &Event) -> bool {
        match event {
            Event::Drag(dx, dy) => {
                let origin = self.bar_origin.get().unwrap_or_else(|| self.bar.frame().origin);
                self.bar_origin.set(Some(origin));
                self.bar.setFrameOrigin(NSPoint::new(origin.x + dx, origin.y + dy));
            }
            Event::DragEnd => self.bar_origin.set(None),
            _ => return false,
        }
        true
    }

    fn adjust(&self, event: &Event) -> bool {
        let area = points(self.area.get(), self.screen.scale);
        match *event {
            Event::Pointer(x, y) => cursor(target(area, (x, y))).set(),
            Event::Drag(dx, dy) => {
                let begin = || {
                    let now = NSEvent::mouseLocation();
                    let at =
                        (now.x - dx - self.frame.origin.x, self.frame.origin.y + self.frame.size.height - now.y + dy);
                    target(area, at).map(|t| (t, self.area.get()))
                };
                let Some((edges, start)) = self.drag.get().or_else(begin) else { return true };
                self.drag.set(Some((edges, start)));
                let (dx, dy) = (dx * self.screen.scale, -dy * self.screen.scale);
                self.area.set(if edges == Edges::default() {
                    start.moved(dx, dy, bounds(self.screen))
                } else {
                    resize_area(start, edges, dx.round() as i32, dy.round() as i32, bounds(self.screen))
                });
            }
            Event::DragEnd => {
                self.drag.set(None);
                self.place_bar();
            }
            _ => return false,
        }
        if let Some((_, canvas)) = self.border.borrow().as_ref().filter(|_| !matches!(event, Event::Pointer(..))) {
            canvas.redraw();
        }
        true
    }

    /// Clicks for the pointer effects, except those on the control bar.
    fn watch_clicks(&self) {
        fn clicked(event: std::ptr::NonNull<NSEvent>) {
            let Some(s) = session() else { return };
            if !shot::contains(s.bar.frame(), NSEvent::mouseLocation()) {
                if let Some(r) = &*s.recorder.borrow() {
                    // SAFETY: a monitor receives a valid event.
                    r.click(unsafe { event.as_ref() }.r#type() == NSEventType::RightMouseDown);
                }
            }
        }
        let mask = NSEventMask::LeftMouseDown | NSEventMask::RightMouseDown;
        let global = block2::RcBlock::new(clicked);
        let local = block2::RcBlock::new(|event: std::ptr::NonNull<NSEvent>| {
            clicked(event);
            event.as_ptr()
        });
        // SAFETY: the blocks have the signatures that the monitors expect; the local one returns its event.
        let monitors = unsafe {
            [
                NSEvent::addGlobalMonitorForEventsMatchingMask_handler(mask, &global),
                NSEvent::addLocalMonitorForEventsMatchingMask_handler(mask, &local),
            ]
        };
        self.clicks.replace(monitors.into_iter().flatten().collect());
    }
}

const MOVE: f64 = 32.0;
const HANDLE: f64 = 11.0;

fn handle(area: Rect, edges: Edges, all: (f64, f64)) -> Rect {
    let side = |low, high, start: f64, size: f64| {
        if edges.has(low) {
            start
        } else if edges.has(high) {
            start + size
        } else {
            start + size / 2.0
        }
    };
    let x = side(Edges::LEFT, Edges::RIGHT, area.x, area.w) - HANDLE / 2.0;
    let y = side(Edges::TOP, Edges::BOTTOM, area.y, area.h) - HANDLE / 2.0;
    Rect::new(x.clamp(0.0, (all.0 - HANDLE).max(0.0)), y.clamp(0.0, (all.1 - HANDLE).max(0.0)), HANDLE, HANDLE)
}

/// Strips along the edges that can be grabbed.
fn strips(r: Rect) -> [(Edges, Rect); 4] {
    let (out, width) = (9.0, 14.0);
    let (x, y, w, h) = (r.x - out, r.y - out, r.w + 2.0 * out, r.h + 2.0 * out);
    [
        (Edges::LEFT, Rect::new(x, y, width, h)),
        (Edges::RIGHT, Rect::new(r.right() - 5.0, y, width, h)),
        (Edges::TOP, Rect::new(x, y, w, width)),
        (Edges::BOTTOM, Rect::new(x, r.bottom() - 5.0, w, width)),
    ]
}

/// What a drag from `at` changes: edges, or the position for no edge at all.
fn target(area: Rect, at: (f64, f64)) -> Option<Edges> {
    let (cx, cy) = (area.x + area.w / 2.0, area.y + area.h / 2.0);
    if (at.0 - cx).hypot(at.1 - cy) <= MOVE / 2.0 + 2.0 {
        return Some(Edges::default());
    }
    let corners = Edges::HANDLES.into_iter().filter(|e| e.0.count_ones() == 2);
    let near = |e: &Edges| handle(area, *e, (f64::MAX, f64::MAX)).inset(-5.0, -5.0).contains(at);
    corners.into_iter().find(near).or_else(|| strips(area).into_iter().find(|s| s.1.contains(at)).map(|s| s.0))
}

fn cursor(target: Option<Edges>) -> Retained<NSCursor> {
    #[allow(deprecated)] // the replacements need macOS 15
    match target {
        None => NSCursor::arrowCursor(),
        Some(Edges(0)) => NSCursor::openHandCursor(),
        Some(Edges::LEFT | Edges::RIGHT) => NSCursor::resizeLeftRightCursor(),
        Some(Edges::TOP | Edges::BOTTOM) => NSCursor::resizeUpDownCursor(),
        Some(_) => NSCursor::crosshairCursor(),
    }
}

fn pill(p: &Painter, text: &str, x: f64, y: f64, font: Font) {
    let r = Rect::new(x, y, p.text_width(text, font) + 20.0, 26.0);
    p.fill(r, 7.0, NAVY);
    p.border(r, 7.0, 1.0, WHITE.alpha(0.16));
    p.text(text, r, font, WHITE, 0.5);
}

pub fn draw_chooser(p: &Painter, all: Rect, selected: Option<Rect>, scale: f64, hint: Option<&str>) {
    let dim = Color::rgb(0).alpha(0.42);
    let font = Font::new(12.5, Weight::Semibold).digits();
    match selected {
        Some(r) => {
            p.around(all, r, dim);
            p.border(r.inset(-2.0, -2.0), 0.0, 2.0, BLUE);
            let text = format!("{} × {}", (r.w * scale).round(), (r.h * scale).round());
            let y = if r.y >= 40.0 { r.y - 34.0 } else { r.y + 8.0 };
            pill(p, &text, r.x.min(all.w - 130.0).max(8.0), y, font);
        }
        None => p.rect(all, dim),
    }
    if let Some(hint) = hint {
        pill(p, hint, (all.w - p.text_width(hint, font) - 20.0) / 2.0, 42.0, font);
    }
}

/// The adjustable frame. Everything else stays fully transparent, so that clicks reach the apps below.
pub fn draw_editor(p: &Painter, area: PixelRect, screen: Screen, dragging: bool) {
    let r = points(area, screen.scale);
    // Almost invisible, but enough for macOS to send us clicks there.
    strips(r).into_iter().for_each(|s| p.rect(s.1, BLUE.alpha(0.04)));
    p.border(r.inset(-2.0, -2.0), 0.0, 2.0, BLUE);
    for edges in Edges::HANDLES {
        let mark = handle(r, edges, (screen.width, screen.height));
        p.rect(mark, WHITE);
        p.border(mark, 0.0, 1.5, BLUE);
    }
    let (x, y) = (r.x + r.w / 2.0, r.y + r.h / 2.0);
    let circle = Rect::new(x - MOVE / 2.0, y - MOVE / 2.0, MOVE, MOVE);
    p.ellipse(circle, BLUE, None);
    p.ellipse(circle.inset(0.75, 0.75), WHITE, Some(1.5));
    let symbol = "arrow.up.and.down.and.arrow.left.and.right";
    p.symbol(symbol, circle, 14.0, Weight::Semibold, WHITE);
    if dragging {
        let top = if r.y >= 42.0 { r.y - 38.0 } else { r.y + 12.0 };
        let text = format!("{} × {}", area.w, area.h);
        pill(
            p,
            &text,
            (r.x + 12.0).min(screen.width - 130.0).max(4.0),
            top,
            Font::new(12.0, Weight::Semibold).digits(),
        );
    }
}

pub fn draw_bar(ui: &mut Ui<Act>, (w, h): (f64, f64), s: &BarState, lang: minimalad_core::Lang) {
    let all = Rect::new(0.0, 0.0, w, h);
    ui.p.fill(all, 10.0, NAVY.alpha(1.0));
    ui.p.border(all, 10.0, 1.0, WHITE.alpha(0.16));
    let mut r = all.inset(14.0, 10.0);
    let dot = r.take_left(10.0);
    let live = s.started && !s.paused && !s.stopping;
    let color = if live { RED } else { Color(0xCBD9_EDFF) };
    ui.p.ellipse(Rect::new(dot.x, dot.y + (dot.h - 10.0) / 2.0, 10.0, 10.0), color, None);
    r.take_left(8.0);
    if !s.stopping {
        let main = if s.started { K::RecordStop } else { K::RecordStart };
        let hint = if s.started { K::RecordCancelHint } else { K::RecordCancelReadyHint };
        let pause = if s.paused { K::RecordResume } else { K::RecordPause };
        let (effect, tip) = match s.effect {
            MouseEffect::Colors => ("cursorarrow.click.2", K::RecordMouseColors),
            MouseEffect::Lens => ("plus.magnifyingglass", K::RecordMouseLens),
            MouseEffect::None => ("cursorarrow.slash", K::RecordMouseOff),
        };
        let (speaker, sound) = match (s.sound, s.muted) {
            (false, _) => ("speaker.slash.fill", K::RecordNoSound),
            (true, true) => ("speaker.slash.fill", K::RecordSoundOff),
            (true, false) => ("speaker.wave.2.fill", K::RecordSoundOn),
        };
        let word = |key, hint, tone| Button { text: lang.t(key), hint, tone, ..Default::default() };
        let icon =
            |symbol, tip, disabled| Button { symbol: Some(symbol), hint: lang.t(tip), disabled, ..Default::default() };
        let mut buttons = vec![
            (word(main, "", Tone::Primary), Act::StartOrStop),
            (word(K::RecordCancel, lang.t(hint), Tone::Normal), Act::Cancel),
        ];
        if s.started {
            buttons.push((word(pause, "", Tone::Normal), Act::Pause));
        }
        buttons.push((icon(speaker, sound, !s.sound), Act::Sound));
        buttons.push((icon(effect, tip, false), Act::Effect));
        for (style, act) in buttons {
            let width = if style.text.is_empty() { 34.0 } else { ui.button_width(&style) };
            ui.button(r.take_right(width), style, act);
            r.take_right(8.0);
        }
    }
    let text = match s {
        BarState { stopping: true, canceled, .. } => {
            lang.t(if *canceled { K::RecordCanceling } else { K::RecordSaving }).into()
        }
        BarState { started: false, .. } => lang.t(K::RecordReady).into(),
        _ => match (s.seconds / 3600, s.seconds / 60 % 60, s.seconds % 60) {
            (0, m, s) => format!("{m:02}:{s:02}"),
            (h, m, s) => format!("{h}:{m:02}:{s:02}"),
        },
    };
    ui.p.text(&text, r, Font::new(12.5, Weight::Semibold).digits(), WHITE, 0.0);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn handles_and_edges_are_found() {
        let r = Rect::new(100.0, 100.0, 400.0, 300.0);
        assert_eq!(target(r, (300.0, 250.0)), Some(Edges::default()), "the middle moves");
        assert_eq!(target(r, (100.0, 100.0)), Some(Edges(Edges::LEFT.0 | Edges::TOP.0)));
        assert_eq!(target(r, (503.0, 402.0)), Some(Edges(Edges::RIGHT.0 | Edges::BOTTOM.0)));
        assert_eq!(target(r, (96.0, 220.0)), Some(Edges::LEFT));
        assert_eq!(target(r, (250.0, 404.0)), Some(Edges::BOTTOM));
        assert_eq!(target(r, (180.0, 180.0)), None, "clicks inside go to the app below");
    }
}
