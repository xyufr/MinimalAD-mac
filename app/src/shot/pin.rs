//! A picture that stays above all windows. Drag moves it, the wheel zooms, a double click or Escape closes it.
use crate::{
    scene::{Closures, Panel},
    shell::app,
};
use minimalad_core::K;
use minimalad_platform_macos::picture::Picture;
use minimalad_ui::{Canvas, Color, Event, Rect};
use objc2::{rc::Retained, MainThreadMarker};
use objc2_app_kit::NSEvent;
use objc2_foundation::{NSPoint, NSRect, NSSize};
use std::{
    cell::{Cell, RefCell},
    rc::Rc,
};

struct Pin {
    panel: Retained<Panel>,
    picture: Picture,
    scale: f64,
    size: (f64, f64),
    zoom: Cell<f64>,
    /// Where the window was when a drag began.
    origin: Cell<Option<NSPoint>>,
}

thread_local! {
    static PINS: RefCell<Vec<Rc<Pin>>> = const { RefCell::new(Vec::new()) };
}

pub fn show(mtm: MainThreadMarker, picture: Picture, scale: f64, at: NSPoint) {
    let size = (picture.width as f64 / scale, picture.height as f64 / scale);
    let panel = Panel::borderless(mtm, NSRect::new(at, NSSize::new(size.0, size.1)));
    let image = picture.image();
    let pin =
        Rc::new(Pin { panel: panel.clone(), picture, scale, size, zoom: Cell::new(1.0), origin: Cell::default() });
    let weak = Rc::downgrade(&pin);
    let scene = Closures::<()>::boxed(
        None,
        move |ui, (w, h), _| {
            let all = Rect::new(0.0, 0.0, w, h);
            ui.p.smooth(true);
            ui.p.image(&image, all);
            ui.p.border(all, 0.0, 2.0, Color(0x1A82_FFFF));
        },
        |()| {},
        move |event| weak.upgrade().is_some_and(|p| handle(&p, event)),
    );
    let canvas = Canvas::new(mtm, Rect::new(0.0, 0.0, size.0, size.1), scene);
    panel.setContentView(Some(&canvas));
    panel.makeFirstResponder(Some(&canvas));
    panel.makeKeyAndOrderFront(None);
    PINS.with_borrow_mut(|p| p.push(pin));
}

fn close(pin: &Rc<Pin>) {
    pin.panel.orderOut(None);
    PINS.with_borrow_mut(|p| p.retain(|x| !Rc::ptr_eq(x, pin)));
    // The event that closes it still runs inside its view.
    if let Some(app) = app() {
        let pin = pin.clone();
        app.later(move || drop(pin));
    }
}

fn save(pin: &Pin) {
    if let Some(app) = app() {
        app.save_picture(&pin.picture, pin.scale);
    }
}

fn handle(pin: &Rc<Pin>, event: Event) -> bool {
    const ESCAPE: u16 = 53;
    match event {
        Event::DoubleClick | Event::Key { code: ESCAPE, .. } => close(pin),
        Event::Key { command: true, text, .. } if text == "c" => super::copy(pin.picture.clone(), pin.scale),
        Event::Key { command: true, text, .. } if text == "s" => save(pin),
        Event::Drag(dx, dy) => {
            let origin = pin.origin.get().unwrap_or_else(|| pin.panel.frame().origin);
            pin.origin.set(Some(origin));
            pin.panel.setFrameOrigin(NSPoint::new(origin.x + dx, origin.y + dy));
        }
        Event::DragEnd => pin.origin.set(None),
        Event::Scroll(by, _) => {
            if by.abs() > 0.01 {
                zoom(pin, if by > 0.0 { 1.08 } else { 1.0 / 1.08 });
            }
        }
        Event::RightClick => {
            let Some(app) = app() else { return false };
            let t = |k| app.model.borrow().t(k);
            let entries = [Some(t(K::ShotCopy)), Some(t(K::ShotSave)), None, Some(t(K::ShotClose))];
            match app.choose(&entries) {
                Some(0) => super::copy(pin.picture.clone(), pin.scale),
                Some(1) => save(pin),
                Some(_) => close(pin),
                None => {}
            }
        }
        _ => return false,
    }
    true
}

/// Zooms around the pointer.
fn zoom(pin: &Pin, factor: f64) {
    let old = pin.zoom.get();
    let new = (old * factor).clamp(0.2, 5.0);
    pin.zoom.set(new);
    let (frame, mouse) = (pin.panel.frame(), NSEvent::mouseLocation());
    let ratio = new / old;
    let origin =
        NSPoint::new(mouse.x - (mouse.x - frame.origin.x) * ratio, mouse.y - (mouse.y - frame.origin.y) * ratio);
    pin.panel.setFrame_display(NSRect::new(origin, NSSize::new(pin.size.0 * new, pin.size.1 * new)), true);
}
