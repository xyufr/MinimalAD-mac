//! The windows around a scrolling screenshot, and the thread that runs it.
use crate::{
    scene::{Closures, Panel},
    shell::{app, App},
    views::overlay::rect,
};
use minimalad_capture::scroll::{self, Frame, Page, Signals};
use minimalad_core::{PixelRect, K};
use minimalad_platform_macos::{
    capture::{self, Content, Filter, Screen},
    on_main,
    permission::{first_time, Permission},
};
use minimalad_ui::{theme, Button, Canvas, Color, Event, Rect, Tone, Ui};
use objc2::rc::Retained;
use objc2_app_kit::*;
use objc2_foundation::NSRect;
use std::{
    cell::{Cell, RefCell},
    rc::Rc,
    sync::{atomic::Ordering::Relaxed, Arc, Mutex},
    time::Duration,
};

const BAR: (f64, f64) = (620.0, 56.0);
const GRIP: (f64, f64) = (64.0, 20.0);
const MIN_HEIGHT: i32 = 40;

struct Shared {
    signals: Signals,
    /// In points from the top left of the display.
    area: Mutex<PixelRect>,
}

struct Hud {
    shared: Arc<Shared>,
    screen: Screen,
    frame: NSRect,
    border: Retained<Panel>,
    grip: Retained<Panel>,
    bar: Retained<Panel>,
    bar_canvas: Retained<Canvas>,
    status: RefCell<(K, K, (usize, usize))>,
    adjusting: Cell<bool>,
    /// Height of the area when a drag of the grip began.
    before: Cell<Option<i32>>,
    keys: RefCell<Vec<Retained<objc2::runtime::AnyObject>>>,
}

#[derive(Clone, Copy)]
enum Act {
    Done,
    Continue,
    Enable,
}

thread_local! {
    static HUD: RefCell<Option<Rc<Hud>>> = const { RefCell::new(None) };
}

fn hud() -> Option<Rc<Hud>> {
    HUD.with_borrow(Clone::clone)
}

pub fn start(app: &App, screen: Screen, frame: NSRect, area: PixelRect) {
    if hud().is_some() {
        return;
    }
    let mtm = app.mtm;
    let shared = Arc::new(Shared { signals: Signals::default(), area: Mutex::new(area) });
    let panel = |scene, takes_mouse: bool| {
        let panel = Panel::borderless(mtm, NSRect::default());
        panel.setHasShadow(false);
        panel.setLevel(NSScreenSaverWindowLevel);
        panel.setIgnoresMouseEvents(!takes_mouse);
        panel.setBecomesKeyOnlyIfNeeded(true);
        // Other apps that record the screen do not see them either.
        panel.setSharingType(NSWindowSharingType::None);
        let canvas = Canvas::new(mtm, Rect::default(), scene);
        panel.setContentView(Some(&canvas));
        (panel, canvas)
    };
    const BLUE: Color = Color(0x3285_FFFF);
    let border = Closures::<()>::boxed(
        None,
        |ui, (w, h), _| ui.p.border(Rect::new(0.0, 0.0, w, h), 0.0, 2.0, BLUE),
        |()| {},
        |_| false,
    );
    let grip = Closures::<()>::boxed(
        None,
        |ui, (w, h), _| {
            ui.p.fill(Rect::new(0.0, 0.0, w, h), 8.0, BLUE);
            let (x, y) = (w / 2.0, h / 2.0);
            for s in [1.0, -1.0] {
                let arrow = [(x - 4.0, y + 2.0 * s), (x, y + 5.5 * s), (x + 4.0, y + 2.0 * s)];
                ui.p.polyline(arrow, 1.6, Color::rgb(0xFFFFFF));
            }
        },
        |()| {},
        |event| {
            let Some(h) = hud() else { return false };
            match event {
                Event::Drag(_, dy) => h.drag(dy),
                Event::DragEnd => {
                    h.before.set(None);
                    h.shared.signals.resized.store(true, Relaxed);
                    h.shared.signals.dragging.store(false, Relaxed);
                }
                _ => return false,
            }
            true
        },
    );
    let bar = Closures::boxed(
        Some(&theme::DARK),
        |ui, size, _| draw_bar(ui, size),
        |act| {
            let Some(h) = hud() else { return };
            match act {
                Act::Done => h.stop(),
                Act::Continue => h.shared.signals.resume.store(true, Relaxed),
                Act::Enable => {
                    Permission::Accessibility.request();
                    Permission::Accessibility.open_settings();
                }
            }
        },
        |_| false,
    );
    let (border, _) = panel(border, false);
    let (grip, _) = panel(grip, true);
    let (bar, bar_canvas) = panel(bar, true);
    let h = Rc::new(Hud {
        shared: shared.clone(),
        screen,
        frame,
        border,
        grip,
        bar,
        bar_canvas,
        status: RefCell::new((K::ShotScrollRunning, K::ShotScrollRunningHint, (0, 0))),
        adjusting: Cell::default(),
        before: Cell::default(),
        keys: RefCell::default(),
    });
    h.place();
    h.border.orderFrontRegardless();
    h.bar.orderFrontRegardless();
    h.watch_escape();
    HUD.set(Some(h));
    if !Permission::Accessibility.is_granted() && first_time("PromptedAccessibilityForScroll") {
        Permission::Accessibility.request();
    }
    std::thread::spawn(move || {
        // Until the overlay is gone from the screen.
        std::thread::sleep(Duration::from_millis(140));
        let filter = Content::load().and_then(|c| c.filter(screen.id, true));
        let result = filter.map(|filter| {
            let mut page = Live { shared, screen, filter, spot: (0.0, 0.0), shown: None };
            scroll::run(&mut page)
        });
        on_main(move || {
            let Some(app) = crate::shell::app() else { return };
            if let Some(h) = HUD.take() {
                h.close();
            }
            match result {
                Ok(Some((stitcher, note))) => super::result::show(&app, stitcher, note, screen.scale),
                Ok(None) => app.shot_failed(&capture::Error::Failed(String::new())),
                Err(e) => app.shot_failed(&e),
            }
        });
    });
}

impl Hud {
    fn stop(&self) {
        self.shared.signals.stop.store(true, Relaxed);
        if self.adjusting.get() {
            self.shared.signals.finish.store(true, Relaxed);
        }
    }

    fn drag(&self, dy: f64) {
        self.shared.signals.dragging.store(true, Relaxed);
        {
            let mut area = self.shared.area.lock().unwrap();
            let before = self.before.get().unwrap_or(area.h);
            self.before.set(Some(before));
            let most = (self.screen.height as i32 - area.y).max(MIN_HEIGHT);
            area.h = (before - dy.round() as i32).clamp(MIN_HEIGHT, most);
        }
        self.place();
    }

    fn place(&self) {
        let area = *self.shared.area.lock().unwrap();
        let r = rect(area);
        let put = |panel: &Panel, r: Rect| {
            let top = self.frame.origin.y + self.frame.size.height;
            let cocoa = Rect::new(self.frame.origin.x + r.x, top - r.bottom(), r.w, r.h);
            panel.setFrame_display(cocoa.into(), true);
        };
        put(&self.border, r.inset(-2.0, -2.0));
        let y = (r.bottom() - GRIP.1 / 2.0).min(self.screen.height - GRIP.1);
        put(&self.grip, Rect::new(r.x + (r.w - GRIP.0) / 2.0, y, GRIP.0, GRIP.1));
        let all = PixelRect::new(0, 0, self.screen.width as i32, self.screen.height as i32);
        let (x, y) = area.place_toolbar(BAR.0, BAR.1, 18.0, all);
        put(&self.bar, Rect::new(x, y, BAR.0, BAR.1));
    }

    fn show(&self, status: K, hint: K, size: (usize, usize), adjusting: bool) {
        self.status.replace((status, hint, size));
        if self.adjusting.replace(adjusting) != adjusting {
            if adjusting {
                self.place();
                self.grip.orderFrontRegardless();
            } else {
                self.grip.orderOut(None);
            }
        }
        self.bar_canvas.redraw();
    }

    /// Escape works although another app has the keyboard, if the user allowed Accessibility.
    fn watch_escape(&self) {
        const ESCAPE: u16 = 53;
        let global = block2::RcBlock::new(|event: std::ptr::NonNull<NSEvent>| {
            // SAFETY: a monitor receives a valid event.
            if unsafe { event.as_ref() }.keyCode() == ESCAPE {
                if let Some(h) = hud() {
                    h.stop();
                }
            }
        });
        let local = block2::RcBlock::new(|event: std::ptr::NonNull<NSEvent>| -> *mut NSEvent {
            // SAFETY: as above.
            if unsafe { event.as_ref() }.keyCode() == ESCAPE {
                if let Some(h) = hud() {
                    h.stop();
                    return std::ptr::null_mut();
                }
            }
            event.as_ptr()
        });
        let mask = NSEventMask::KeyDown;
        // SAFETY: the blocks have the signatures that the monitors expect.
        let monitors = unsafe {
            [
                NSEvent::addGlobalMonitorForEventsMatchingMask_handler(mask, &global),
                NSEvent::addLocalMonitorForEventsMatchingMask_handler(mask, &local),
            ]
        };
        self.keys.replace(monitors.into_iter().flatten().collect());
    }

    fn close(&self) {
        for monitor in self.keys.take() {
            // SAFETY: an object that adding a monitor returned, removed once.
            unsafe { NSEvent::removeMonitor(&monitor) };
        }
        for panel in [&self.border, &self.grip, &self.bar] {
            panel.orderOut(None);
        }
    }
}

fn draw_bar(ui: &mut Ui<Act>, (w, h): (f64, f64)) {
    let (Some(app), Some(hud)) = (app(), hud()) else { return };
    let m = app.model.borrow();
    let all = Rect::new(0.0, 0.0, w, h);
    ui.p.fill(all, 10.0, Color(0x1320_37F5));
    ui.p.border(all, 10.0, 1.0, Color(0x4762_8CCC));
    let mut r = all.inset(14.0, 8.0);
    let adjusting = hud.adjusting.get();
    let allowed = Permission::Accessibility.is_granted();
    let mut buttons = vec![(if adjusting { K::ShotScrollDone } else { K::ShotScrollStop }, Act::Done, true)];
    if !allowed {
        buttons.push((K::ShotScrollEnableAuto, Act::Enable, false));
    } else if adjusting {
        buttons.push((K::ShotScrollContinue, Act::Continue, false));
    }
    for (key, act, primary) in buttons {
        let tone = if primary { Tone::Primary } else { Tone::default() };
        let style = Button { text: m.t(key), tone, ..Default::default() };
        let width = ui.button_width(&style);
        ui.button(r.take_right(width).inset(0.0, 6.0), style, act);
        r.take_right(8.0);
    }
    let (status, hint, (width, height)) = *hud.status.borrow();
    let text = format!("{}  ·  {width} × {height}", m.t(status));
    ui.p.text(&text, r.take_top(20.0), theme::heading().digits(), Color::rgb(0xFFFFFF), 0.0);
    ui.p.text(m.t(hint), r, theme::caption(), Color(0xCBD9_EDFF), 0.0);
}

/// The real screen, used from the capture thread.
struct Live {
    shared: Arc<Shared>,
    screen: Screen,
    filter: Filter,
    /// Global position of the pointer for scrolling.
    spot: (f64, f64),
    shown: Option<(K, K, (usize, usize), bool)>,
}

impl Live {
    fn area(&self) -> Rect {
        rect(*self.shared.area.lock().unwrap())
    }
}

impl Page for Live {
    fn frame(&mut self) -> Option<Frame> {
        let r = self.area();
        let p = self.filter.capture(r.x, r.y, r.w, r.h, self.screen.scale).ok()?;
        let mut pixels = Vec::with_capacity(p.width * p.height);
        (0..p.height).for_each(|y| pixels.extend_from_slice(p.row(y)));
        Some(Frame { width: p.width, height: p.height, pixels })
    }

    fn area_height(&self) -> usize {
        (self.area().h * self.screen.scale).round() as usize
    }

    fn point_at(&mut self, spot: usize) {
        let (r, display) = (self.area(), capture::display_bounds(self.screen.id));
        let (x, y) = scroll::spots(r.w, r.h)[spot];
        self.spot = (display.origin.x + r.x + x, display.origin.y + r.y + y);
        capture::move_pointer(self.spot.0, self.spot.1);
    }

    fn scroll(&mut self, lines: i32) {
        capture::scroll(-lines, self.spot.0, self.spot.1);
    }

    fn pointer_inside(&self) -> bool {
        let display = capture::display_bounds(self.screen.id);
        let p = capture::pointer();
        self.area().contains((p.0 - display.origin.x, p.1 - display.origin.y))
    }

    fn may_scroll(&self) -> bool {
        Permission::Accessibility.is_granted()
    }

    fn pause(&mut self, ms: u64) {
        std::thread::sleep(Duration::from_millis(ms));
    }

    fn show(&mut self, status: K, hint: K, size: (usize, usize), adjusting: bool) {
        if self.shown.replace((status, hint, size, adjusting)) != Some((status, hint, size, adjusting)) {
            on_main(move || {
                if let Some(h) = hud() {
                    h.show(status, hint, size, adjusting);
                }
            });
        }
    }

    fn signals(&self) -> &Signals {
        &self.shared.signals
    }
}
