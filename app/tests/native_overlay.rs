//! Drives the real screenshot view with mouse and key events, in a window that is never shown.
use minimalad_app::{
    shot::{output, overlay::Overlay},
    views::annotate::Backdrop,
};
use minimalad_config::ToolChoices;
use minimalad_core::{Lang, PixelRect};
use minimalad_image_editor::editor::{Command, Editor, Kind, Request, Tool};
use minimalad_platform_macos::picture::Picture;
use objc2::{rc::Retained, MainThreadMarker, MainThreadOnly};
use objc2_app_kit::*;
use objc2_foundation::{NSPoint, NSRect, NSSize, NSString};
use std::{cell::RefCell, rc::Rc, time::Instant};

const SIZE: (f64, f64) = (1720.0, 720.0);

struct Desk {
    window: Retained<NSWindow>,
    view: Retained<Overlay>,
}

impl Desk {
    fn mouse(&self, kind: NSEventType, (x, y): (f64, f64), clicks: isize) {
        let e = NSEvent::mouseEventWithType_location_modifierFlags_timestamp_windowNumber_context_eventNumber_clickCount_pressure(
            kind, NSPoint::new(x, SIZE.1 - y), NSEventModifierFlags::empty(), 0.0, self.window.windowNumber(), None, 0, clicks, 1.0,
        ).unwrap();
        match kind {
            NSEventType::LeftMouseDown => self.view.mouseDown(&e),
            NSEventType::LeftMouseDragged => self.view.mouseDragged(&e),
            NSEventType::LeftMouseUp => self.view.mouseUp(&e),
            NSEventType::RightMouseDown => self.view.rightMouseDown(&e),
            _ => self.view.mouseMoved(&e),
        }
    }

    fn stroke(&self, from: (f64, f64), to: (f64, f64)) {
        self.mouse(NSEventType::LeftMouseDown, from, 1);
        self.mouse(NSEventType::LeftMouseDragged, to, 1);
        self.mouse(NSEventType::LeftMouseUp, to, 1);
    }

    fn click(&self, at: (f64, f64)) {
        self.mouse(NSEventType::LeftMouseDown, at, 1);
        self.mouse(NSEventType::LeftMouseUp, at, 1);
    }

    fn key(&self, code: u16, text: &str, command: bool) {
        let flags = if command { NSEventModifierFlags::Command } else { NSEventModifierFlags::empty() };
        let text = NSString::from_str(text);
        let e = NSEvent::keyEventWithType_location_modifierFlags_timestamp_windowNumber_context_characters_charactersIgnoringModifiers_isARepeat_keyCode(
            NSEventType::KeyDown, NSPoint::default(), flags, 0.0, self.window.windowNumber(), None, &text, &text, false, code,
        ).unwrap();
        if command {
            assert!(self.view.performKeyEquivalent(&e));
        } else {
            self.view.keyDown(&e);
        }
    }

    /// Lets AppKit draw into memory, as it would for the screen.
    fn draw(&self) {
        let rep = self.view.bitmapImageRepForCachingDisplayInRect(self.view.bounds()).unwrap();
        self.view.cacheDisplayInRect_toBitmapImageRep(self.view.bounds(), &rep);
    }

    fn selection(&self) -> PixelRect {
        self.view.editor(|e| e.selection)
    }
}

fn main() {
    let mtm = MainThreadMarker::new().unwrap();
    NSApplication::sharedApplication(mtm).setActivationPolicy(NSApplicationActivationPolicy::Prohibited);
    let pixels = (0..3440 * 1440).map(|i: u32| 0xFF00_0000 | (i / 7).wrapping_mul(2_654_435_761) >> 8).collect();
    let back = Rc::new(Backdrop::new(Picture::new(3440, 1440, pixels), 2.0));
    let asked = Rc::new(RefCell::new(Vec::new()));
    let log = asked.clone();
    let editor = Editor::new(1720, 720, ToolChoices::default(), None);
    let view = Overlay::new(mtm, editor, back, Lang::Fr, move |_, r| log.borrow_mut().push(r));
    let frame = NSRect::new(NSPoint::default(), NSSize::new(SIZE.0, SIZE.1));
    // SAFETY: the window is kept in a Retained, so it must not also free itself.
    let window = unsafe {
        let w = NSWindow::initWithContentRect_styleMask_backing_defer(
            NSWindow::alloc(mtm),
            frame,
            NSWindowStyleMask::Borderless,
            NSBackingStoreType::Buffered,
            true,
        );
        w.setReleasedWhenClosed(false);
        w
    };
    window.setContentView(Some(&view));
    let desk = Desk { window, view };

    desk.stroke((100.0, 100.0), (900.0, 500.0));
    assert_eq!(desk.selection(), PixelRect::new(100, 100, 800, 400));
    desk.draw();
    let command = |c| desk.view.with(|e| e.command(c));
    command(Command::Tool(Tool::Shape));
    desk.stroke((200.0, 200.0), (400.0, 300.0));
    assert_eq!(desk.view.editor(|e| e.marks().len()), 1);

    // The native text field, with text that an input method would insert.
    command(Command::Tool(Tool::Text));
    desk.click((300.0, 350.0));
    let field = |d: &Desk| d.view.subviews().iter().find_map(|v| v.downcast::<NSTextField>().ok());
    field(&desk).expect("a text field").setStringValue(&NSString::from_str("你好 MinimalAD"));
    desk.mouse(NSEventType::MouseMoved, (500.0, 380.0), 0);
    assert!(field(&desk).is_some(), "moving the pointer must not end typing");
    desk.click((950.0, 650.0));
    assert!(field(&desk).is_none(), "a click elsewhere ends it");
    let text = desk.view.editor(|e| e.marks().last().unwrap().kind.clone());
    assert_eq!(text, Kind::Text("你好 MinimalAD".into()));
    desk.key(6, "z", true);
    assert_eq!(desk.view.editor(|e| e.marks().len()), 1, "undo");

    // Every button of the toolbar is reachable for VoiceOver.
    desk.draw();
    let children = desk.view.accessibilityChildren().unwrap();
    assert!(children.len() >= 16, "{}", children.len());

    desk.key(53, "", false);
    assert!(asked.borrow().iter().all(|r| *r == Request::SelectionStarted), "Escape first leaves the tool");
    desk.key(36, "", false);
    desk.key(1, "s", true);
    desk.key(17, "t", true);
    desk.mouse(NSEventType::RightMouseDown, (50.0, 50.0), 1);
    assert_eq!(asked.borrow()[1..], [Request::Copy, Request::Save, Request::Ocr, Request::Close]);

    // Cost of following the pointer while drawing, and of the final picture.
    command(Command::Tool(Tool::Pencil));
    desk.mouse(NSEventType::LeftMouseDown, (150.0, 150.0), 1);
    let mut times: Vec<f64> = (0..200)
        .map(|i| {
            let start = Instant::now();
            desk.mouse(NSEventType::LeftMouseDragged, (150.0 + f64::from(i) * 3.0, 150.0 + f64::from(i % 40) * 5.0), 1);
            desk.draw();
            start.elapsed().as_secs_f64() * 1000.0
        })
        .collect();
    times.sort_by(f64::total_cmp);
    let start = Instant::now();
    let area = minimalad_app::shot::overlay::area(&desk.view);
    let out = desk.view.editor(|e| desk.view.back().render(area, e.marks()));
    let render = start.elapsed().as_secs_f64() * 1000.0;
    let start = Instant::now();
    let png = output::png(&out, 2.0);
    println!(
        "full redraw at 3440x1440: median {:.1} ms, P95 {:.1} ms; render {}x{}: {render:.1} ms; PNG of noise: {:.1} ms, {} KB",
        times[100], times[190], out.width, out.height, start.elapsed().as_secs_f64() * 1000.0, png.len() / 1024
    );
    println!("native overlay: ok");
}
