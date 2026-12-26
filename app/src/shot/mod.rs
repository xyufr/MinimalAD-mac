//! Screenshots: freezes the displays, lets the user select and annotate, and hands on the result.
pub mod output;
pub mod overlay;
mod pin;
mod result;
mod scroll;
mod text;

use crate::{
    scene::Panel,
    shell::{app, App},
    views::annotate::Backdrop,
};
use minimalad_config::save_folder;
use minimalad_core::{time, PixelRect, K};
use minimalad_image_editor::editor::{Editor, Request};
use minimalad_monitor::diagnostics::{self, Task};
use minimalad_platform_macos::{
    capture::{self, Screen},
    dialog, on_main,
    permission::{first_time, Permission},
    picture::{self, Picture},
};
use objc2::{rc::Retained, MainThreadMarker, MainThreadOnly};
use objc2_app_kit::*;
use objc2_core_foundation::CGRect;
use objc2_foundation::{ns_string, NSNumber, NSPoint, NSRect};
use overlay::Overlay;
use std::{cell::RefCell, path::Path, rc::Rc, time::Instant};

/// What needs a frozen screen.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum State {
    Idle,
    Capturing,
    Open,
}

thread_local! {
    static STATE: std::cell::Cell<State> = const { std::cell::Cell::new(State::Idle) };
    static SESSION: RefCell<Vec<(Retained<Panel>, Retained<Overlay>)>> = const { RefCell::new(Vec::new()) };
}

/// Displays with their frames in Cocoa's coordinates. The first one has the menu bar.
pub fn screens(mtm: MainThreadMarker) -> Vec<(Screen, NSRect)> {
    let number =
        |s: &NSScreen| s.deviceDescription().objectForKey(ns_string!("NSScreenNumber"))?.downcast::<NSNumber>().ok();
    let describe = |s: Retained<NSScreen>| {
        let frame = s.frame();
        let id = number(&s)?.as_u32();
        let screen = Screen { id, width: frame.size.width, height: frame.size.height, scale: s.backingScaleFactor() };
        Some((screen, frame))
    };
    NSScreen::screens(mtm).iter().filter_map(describe).collect()
}

/// `area` relative to a display, or empty when it is elsewhere.
fn on_display(area: CGRect, id: u32) -> PixelRect {
    let d = capture::display_bounds(id);
    let (x, y) = (area.origin.x - d.origin.x, area.origin.y - d.origin.y);
    let all = PixelRect::new(0, 0, d.size.width as i32, d.size.height as i32);
    let r = PixelRect::new(x as i32, y as i32, area.size.width as i32, area.size.height as i32);
    let r = r.intersect(all);
    if r.is_empty() {
        PixelRect::default()
    } else {
        r
    }
}

pub fn is_busy() -> bool {
    STATE.get() != State::Idle
}

impl App {
    /// Whether macOS lets us see the screen. Otherwise explains what to do.
    pub(crate) fn may_capture(&self) -> bool {
        if Permission::ScreenRecording.is_granted() {
            return true;
        }
        // The system explains the permission itself the first time.
        if first_time(concat!("PromptedScreenRecording.", env!("CARGO_PKG_VERSION"))) {
            Permission::ScreenRecording.request();
            return false;
        }
        self.explain_permission(Permission::ScreenRecording);
        false
    }

    /// Tells how to allow it by hand, also when an entry of an older build is in the way.
    pub(crate) fn explain_permission(&self, permission: Permission) {
        if permission.is_granted() {
            return;
        }
        let (title, text) = match permission {
            Permission::Accessibility => (K::ShotAxPermTitle, K::ShotAxPermAlertMsg),
            _ => (K::ShotPermAlertTitle, K::ShotPermAlertMsg),
        };
        let lang = self.model.borrow().lang();
        let buttons = [K::ShotPermOpenSettings, K::ShotPermRelaunch, K::ShotClose].map(|k| lang.t(k));
        match dialog::ask(self.mtm, lang.t(title), lang.t(text), &buttons, false) {
            0 => permission.open_settings(),
            1 => self.relaunch(),
            _ => {}
        }
    }

    pub(crate) fn take_screenshot(&self) {
        if STATE.get() != State::Idle || !self.may_capture() {
            return;
        }
        STATE.set(State::Capturing);
        let start = Instant::now();
        let wants_window = self.model.borrow().config.screenshot_select_active_window && !self.menu_is_open();
        // Asked before anything of ours comes to the front.
        let front = if wants_window { capture::front_app() } else { None };
        let windows = capture::windows();
        let active = front.and_then(|pid| windows.iter().find(|w| w.pid == pid)).map(|w| w.bounds);
        let list: Vec<Screen> = screens(self.mtm).into_iter().map(|s| s.0).collect();
        std::thread::spawn(move || {
            let shots = capture::all(&list);
            on_main(move || {
                let Some(app) = app() else { return };
                app.dismiss_menus();
                match shots {
                    Ok(shots) => app.show_overlays(shots, &windows, active, start),
                    Err(e) => {
                        STATE.set(State::Idle);
                        app.shot_failed(&e);
                    }
                }
            });
        });
    }

    pub(crate) fn shot_failed(&self, error: &capture::Error) {
        match error {
            capture::Error::NoPermission => {
                self.may_capture();
            }
            capture::Error::Failed(text) => self.say(K::ShotFailedFmt, text),
        }
    }

    fn show_overlays(
        &self,
        shots: Vec<(Screen, Picture)>,
        windows: &[capture::Window],
        active: Option<CGRect>,
        start: Instant,
    ) {
        let (lang, choices) = {
            let m = self.model.borrow();
            (m.lang(), m.config.screenshot_tool_choices.clone())
        };
        let frames = screens(self.mtm);
        let area = |id| active.map(|a| on_display(a, id)).map_or(0, |r| i64::from(r.w) * i64::from(r.h));
        let best = shots.iter().map(|(s, _)| s.id).max_by_key(|id| area(*id)).filter(|id| area(*id) > 0);
        let mouse = NSEvent::mouseLocation();
        let mut key = None;
        let mut session = Vec::new();
        for (screen, picture) in shots {
            let Some((_, frame)) = frames.iter().find(|(s, _)| s.id == screen.id) else { continue };
            let suggested = active.filter(|_| best == Some(screen.id)).map(|a| on_display(a, screen.id));
            let mut editor = Editor::new(screen.width as i32, screen.height as i32, choices.clone(), suggested);
            editor.windows =
                windows.iter().map(|w| on_display(w.bounds, screen.id)).filter(|r| !r.is_empty()).collect();
            let back = Rc::new(Backdrop::new(picture, screen.scale));
            let view = Overlay::new(self.mtm, editor, back.clone(), lang, |view, request| {
                if let Some(app) = app() {
                    app.shot_request(view, request);
                }
            });
            let panel = Panel::borderless(self.mtm, *frame);
            panel.setLevel(NSScreenSaverWindowLevel);
            panel.setHasShadow(false);
            panel.setAnimationBehavior(NSWindowAnimationBehavior::None);
            panel.setAcceptsMouseMovedEvents(true);
            let base = NSView::initWithFrame(NSView::alloc(self.mtm), view.frame());
            base.setWantsLayer(true);
            if let Some(layer) = base.layer() {
                // SAFETY: a CGImage is a valid content of a layer.
                unsafe { layer.setContents(Some((*back.image).as_ref())) };
            }
            base.addSubview(&view);
            panel.setContentView(Some(&base));
            panel.setFrame_display(*frame, true);
            panel.makeFirstResponder(Some(&view));
            panel.orderFrontRegardless();
            if contains(*frame, mouse) || key.is_none() {
                key = Some(panel.clone());
            }
            session.push((panel, view));
        }
        if let Some(panel) = key {
            panel.makeKeyWindow();
        }
        diagnostics::record(Task::Screenshot, start.elapsed().as_secs_f64());
        STATE.set(if session.is_empty() { State::Idle } else { State::Open });
        SESSION.replace(session);
    }

    /// Closes the overlays. They are freed after the event that closed them is done.
    pub(crate) fn close_overlays(&self) {
        let session = SESSION.take();
        for (panel, _) in &session {
            panel.orderOut(None);
        }
        STATE.set(State::Idle);
        self.later(move || drop(session));
    }

    fn shot_request(&self, view: &Overlay, request: Request) {
        match request {
            Request::SelectionStarted => {
                let others: Vec<_> = SESSION.with_borrow(|s| s.iter().map(|o| o.1.clone()).collect());
                for other in others.iter().filter(|o| !std::ptr::eq(&raw const ***o, view)) {
                    other.with(|e| {
                        e.clear_selection();
                        None
                    });
                }
            }
            Request::PickColor((x, y)) => {
                let (px, py) = view.back().pixel_at(x, y);
                let color = view.back().picture.color(px, py);
                dialog::copy_text(&format!("#{color:06X}"));
                view.with(|e| {
                    e.picked(color, (x, y));
                    None
                });
            }
            Request::ChoicesChanged => {
                self.model.borrow_mut().config.screenshot_tool_choices = view.editor(|e| e.choices.clone());
                self.save_settings();
            }
            Request::Close => self.close_overlays(),
            Request::Scroll => {
                let area = view.editor(|e| e.selection);
                let id = SESSION.with_borrow(|s| {
                    let panel = s.iter().find(|o| std::ptr::eq(&raw const *o.1, view)).map(|o| o.0.frame());
                    screens(self.mtm).into_iter().find(|(_, f)| Some(*f) == panel)
                });
                self.close_overlays();
                if let Some((screen, frame)) = id {
                    scroll::start(self, screen, frame, area);
                }
            }
            Request::Copy | Request::Save | Request::Pin | Request::Ocr => self.finish_shot(view, &request),
            Request::EditText { .. } => {}
        }
    }

    fn finish_shot(&self, view: &Overlay, request: &Request) {
        let area = overlay::area(view);
        let back = view.back().clone();
        let picture = view.editor(|e| back.render(area, e.marks()));
        match request {
            Request::Copy => {
                self.close_overlays();
                copy(picture, back.scale);
            }
            Request::Save => {
                let panels: Vec<_> = SESSION.with_borrow(|s| s.iter().map(|o| o.0.clone()).collect());
                // The save dialog has to be above the overlays.
                panels.iter().for_each(|p| p.setLevel(NSNormalWindowLevel));
                if self.save_picture(&picture, back.scale) {
                    self.close_overlays();
                } else {
                    panels.iter().for_each(|p| p.setLevel(NSScreenSaverWindowLevel));
                    if let Some(window) = view.window() {
                        window.makeKeyWindow();
                    }
                }
            }
            Request::Pin => {
                let origin = view.window().map(|w| w.frame()).unwrap_or_default();
                let at = NSPoint::new(origin.origin.x + area.x, origin.origin.y + origin.size.height - area.bottom());
                self.close_overlays();
                pin::show(self.mtm, picture, back.scale, at);
            }
            _ => {
                self.close_overlays();
                text::show(self, picture);
            }
        }
    }

    /// Asks for a name and writes in the background. Returns whether a name was chosen.
    pub(crate) fn save_picture(&self, picture: &Picture, scale: f64) -> bool {
        let Some(path) = self.ask_for_file(&output::FORMATS) else { return false };
        let picture = picture.clone();
        std::thread::spawn(move || {
            let result = output::write_picture(&path, &picture, scale);
            on_main(move || saved(&path, result));
        });
        true
    }

    fn ask_for_file(&self, formats: &[&str]) -> Option<std::path::PathBuf> {
        let (title, folder) = {
            let m = self.model.borrow();
            (m.t(K::ShotSaveTitle), save_folder::current(m.config.screenshot_save_folder.as_deref()))
        };
        let name = format!("MinimalAD_{}.{}", time::local_stamp(time::now()), formats[0]);
        dialog::save(self.mtm, title, &name, &folder, formats)
    }
}

fn saved(path: &Path, result: std::io::Result<()>) {
    let Some(app) = app() else { return };
    match result {
        Ok(()) => app.say(K::ShotSavedFmt, &path.to_string_lossy()),
        Err(e) => {
            let lang = app.model.borrow().lang();
            let text = lang.tf(K::ExportFailedFmt, &[e.to_string().into()]);
            dialog::ask(app.mtm, lang.t(K::ShotSaveTitle), &text, &[lang.t(K::ShotClose)], true);
        }
    }
}

/// Compresses in the background, so that the screen is free at once.
pub fn copy(picture: Picture, scale: f64) {
    std::thread::spawn(move || {
        let png = output::png(&picture, scale);
        on_main(move || {
            picture::copy_png(&png);
        });
    });
}

pub fn contains(r: NSRect, p: NSPoint) -> bool {
    p.x >= r.origin.x && p.x < r.origin.x + r.size.width && p.y >= r.origin.y && p.y < r.origin.y + r.size.height
}
