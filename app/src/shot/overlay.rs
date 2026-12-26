//! The view over a frozen display: passes the mouse and keyboard to the editor, and draws what changed.
use crate::{
    scene,
    views::{annotate::Backdrop, overlay},
};
use minimalad_core::Lang;
use minimalad_image_editor::editor::{Command, Cursor, Editor, Point, Request};
use minimalad_ui::{Hit, Input, Painter, Rect};
use objc2::{
    define_class, msg_send, rc::Retained, runtime::AnyObject, runtime::Sel, sel, AnyThread, DefinedClass,
    MainThreadMarker, MainThreadOnly,
};
use objc2_app_kit::*;
use objc2_foundation::{NSArray, NSObjectProtocol, NSPoint, NSRange, NSRect, NSSize, NSString};
use std::{
    cell::{Cell, RefCell},
    rc::Rc,
};

const ESCAPE: u16 = 53;
const RETURN: u16 = 36;
const ENTER: u16 = 76;

struct Entry {
    field: Retained<NSTextField>,
    at: Point,
    size: f64,
    color: u32,
}

pub struct Ivars {
    editor: RefCell<Editor>,
    back: Rc<Backdrop>,
    lang: Lang,
    input: Cell<Input>,
    hits: RefCell<Vec<Hit<Command>>>,
    parts: RefCell<Vec<(Rect, u64)>>,
    pressed: Cell<Option<Command>>,
    entry: RefCell<Option<Entry>>,
    #[allow(clippy::type_complexity)]
    handler: Box<dyn Fn(&Overlay, Request)>,
}

define_class!(
    // SAFETY: NSView has no subclassing requirements beyond the main thread, and there is no Drop.
    #[unsafe(super(NSView))]
    #[thread_kind = MainThreadOnly]
    #[name = "MADOverlay"]
    #[ivars = Ivars]
    pub struct Overlay;

    impl Overlay {
        #[unsafe(method(isFlipped))]
        fn is_flipped(&self) -> bool {
            true
        }

        #[unsafe(method(acceptsFirstResponder))]
        fn accepts_first_responder(&self) -> bool {
            true
        }

        #[unsafe(method(acceptsFirstMouse:))]
        fn accepts_first_mouse(&self, _event: Option<&NSEvent>) -> bool {
            true
        }

        #[unsafe(method(drawRect:))]
        fn draw_rect(&self, _dirty: NSRect) {
            let Some(ctx) = NSGraphicsContext::currentContext().map(|c| c.CGContext()) else { return };
            let v = self.ivars();
            // AppKit limits drawing to the parts that were marked.
            let hits = overlay::draw(&Painter::new(&ctx), &v.editor.borrow(), &v.back, v.lang, v.input.get());
            v.hits.replace(hits);
        }

        #[unsafe(method(updateTrackingAreas))]
        fn update_tracking_areas(&self) {
            // SAFETY: the superclass implements this method with the same signature.
            let _: () = unsafe { msg_send![super(self), updateTrackingAreas] };
            for area in self.trackingAreas() {
                self.removeTrackingArea(&area);
            }
            let options = NSTrackingAreaOptions::MouseEnteredAndExited
                | NSTrackingAreaOptions::MouseMoved
                | NSTrackingAreaOptions::CursorUpdate
                | NSTrackingAreaOptions::ActiveAlways
                | NSTrackingAreaOptions::InVisibleRect;
            // SAFETY: the owner is this view, which implements the mouse methods and outlives its tracking areas.
            let area = unsafe {
                NSTrackingArea::initWithRect_options_owner_userInfo(
                    NSTrackingArea::alloc(), self.bounds(), options, Some(self), None,
                )
            };
            self.addTrackingArea(&area);
        }

        #[unsafe(method(mouseMoved:))]
        fn mouse_moved(&self, event: &NSEvent) {
            let p = self.position(event);
            self.change(p, |e| {
                e.hover(p, shift(event));
                None
            });
        }

        #[unsafe(method(mouseExited:))]
        fn mouse_exited(&self, _event: &NSEvent) {
            self.ivars().editor.borrow_mut().cursor = None;
            self.refresh();
        }

        #[unsafe(method(cursorUpdate:))]
        fn cursor_update(&self, _event: &NSEvent) {
            self.show_cursor();
        }

        #[unsafe(method(mouseDown:))]
        fn mouse_down(&self, event: &NSEvent) {
            self.commit_text();
            let p = self.position(event);
            let v = self.ivars();
            let mut input = v.input.get();
            (input.down, input.pointer) = (true, Some(p));
            v.input.set(input);
            if self.over_bar(p) {
                v.pressed.set(self.command_at(p));
                return self.refresh();
            }
            self.change(p, |e| e.down(p, event.clickCount(), shift(event)));
        }

        #[unsafe(method(mouseDragged:))]
        fn mouse_dragged(&self, event: &NSEvent) {
            let p = self.position(event);
            if self.ivars().pressed.get().is_none() {
                self.change(p, |e| {
                    e.drag(p, shift(event));
                    None
                });
            }
        }

        #[unsafe(method(mouseUp:))]
        fn mouse_up(&self, event: &NSEvent) {
            let p = self.position(event);
            let v = self.ivars();
            let mut input = v.input.get();
            input.down = false;
            v.input.set(input);
            match v.pressed.take() {
                Some(command) if self.command_at(p) == Some(command) => self.change(p, |e| e.command(command)),
                Some(_) => self.refresh(),
                None => self.change(p, |e| {
                    e.up();
                    None
                }),
            }
        }

        #[unsafe(method(rightMouseDown:))]
        fn right_mouse_down(&self, event: &NSEvent) {
            if self.end_text().is_none() {
                self.change(self.position(event), Editor::right_click);
            }
        }

        #[unsafe(method(keyDown:))]
        fn key_down(&self, event: &NSEvent) {
            match event.keyCode() {
                ESCAPE => self.with(Editor::cancel),
                RETURN | ENTER => self.with(|e| e.key(None, false)),
                _ => {}
            }
        }

        /// Arrives before the menu of the app sees the key.
        #[unsafe(method(performKeyEquivalent:))]
        fn key_equivalent(&self, event: &NSEvent) -> bool {
            let command = event.modifierFlags().contains(NSEventModifierFlags::Command);
            let ours = command && self.ivars().entry.borrow().is_none();
            if ours {
            let text = event.charactersIgnoringModifiers().map_or(String::new(), |s| s.to_string());
            let letter = text.chars().next().map(|c| c.to_ascii_lowercase());
            self.with(|e| e.key(Some(letter.unwrap_or(' ')), shift(event)));
            }
            ours
        }

        #[unsafe(method(commitText:))]
        fn commit_action(&self, _sender: Option<&AnyObject>) {
            self.commit_text();
        }

        #[unsafe(method(isAccessibilityElement))]
        fn is_accessibility_element(&self) -> bool {
            true
        }

        #[unsafe(method_id(accessibilityChildren))]
        fn accessibility_children(&self) -> Option<Retained<NSArray>> {
            let view = objc2::rc::Weak::new(self);
            let press = move |i: usize| {
                let Some(view) = view.load() else { return };
                let command = view.ivars().hits.borrow().get(i).map(|h| h.action);
                if let Some(command) = command {
                    view.with(|e| e.command(command));
                }
            };
            let controls = scene::controls(&self.ivars().hits.borrow());
            Some(minimalad_ui::accessibility_children(self, controls, Rc::new(press)))
        }
    }

    unsafe impl NSObjectProtocol for Overlay {}
    unsafe impl NSTextFieldDelegate for Overlay {}

    unsafe impl NSControlTextEditingDelegate for Overlay {
        #[unsafe(method(control:textView:doCommandBySelector:))]
        fn text_command(&self, _control: &NSControl, _view: &NSTextView, command: Sel) -> bool {
            let cancels = command == sel!(cancelOperation:);
            if cancels {
                self.end_text();
            }
            cancels
        }
    }
);

fn shift(event: &NSEvent) -> bool {
    event.modifierFlags().contains(NSEventModifierFlags::Shift)
}

impl Overlay {
    pub fn new(
        mtm: MainThreadMarker,
        editor: Editor,
        back: Rc<Backdrop>,
        lang: Lang,
        handler: impl Fn(&Self, Request) + 'static,
    ) -> Retained<Self> {
        let frame = NSRect::new(NSPoint::default(), NSSize::new(back.size.0, back.size.1));
        let this = Self::alloc(mtm).set_ivars(Ivars {
            editor: RefCell::new(editor),
            back,
            lang,
            input: Cell::default(),
            hits: RefCell::default(),
            parts: RefCell::default(),
            pressed: Cell::default(),
            entry: RefCell::default(),
            handler: Box::new(handler),
        });
        // SAFETY: initWithFrame: is the designated initializer of NSView.
        unsafe { msg_send![super(this), initWithFrame: frame] }
    }

    pub fn back(&self) -> &Rc<Backdrop> {
        &self.ivars().back
    }

    pub fn editor<R>(&self, read: impl FnOnce(&Editor) -> R) -> R {
        read(&self.ivars().editor.borrow())
    }

    /// Changes the editor, draws what became different, and then does what the editor asks for.
    pub fn with(&self, change: impl FnOnce(&mut Editor) -> Option<Request>) {
        self.commit_text();
        let request = change(&mut self.ivars().editor.borrow_mut());
        self.refresh();
        match request {
            Some(Request::EditText { at, size, color }) => self.edit_text(at, size, color),
            Some(request) => (self.ivars().handler)(self, request),
            None => {}
        }
    }

    fn change(&self, p: Point, change: impl FnOnce(&mut Editor) -> Option<Request>) {
        let mut input = self.ivars().input.get();
        input.pointer = Some(p);
        self.ivars().input.set(input);
        self.with_open_text(change);
    }

    /// Like `with`, but moving the pointer does not end typing.
    fn with_open_text(&self, change: impl FnOnce(&mut Editor) -> Option<Request>) {
        if self.ivars().entry.borrow().is_some() {
            change(&mut self.ivars().editor.borrow_mut());
            self.refresh();
        } else {
            self.with(change);
        }
    }

    fn refresh(&self) {
        let v = self.ivars();
        let now = overlay::parts(&v.editor.borrow(), v.input.get());
        let before = v.parts.replace(now.clone());
        // A part that appears or goes away can uncover the dimmed screen elsewhere.
        let selected = |parts: &[(Rect, u64)]| parts.first().is_some_and(|p| p.1 != 0);
        let window = |parts: &[(Rect, u64)]| parts.get(5).map_or(0, |p| p.1);
        if before.len() != now.len() || selected(&before) != selected(&now) || window(&before) != window(&now) {
            self.setNeedsDisplay(true);
        } else {
            for (old, new) in before.iter().zip(&now).filter(|(a, b)| a != b) {
                for r in [old.0, new.0].into_iter().filter(|r| r.w > 0.0) {
                    self.setNeedsDisplayInRect(r.into());
                }
            }
        }
        self.show_cursor();
    }

    fn show_cursor(&self) {
        let Some(p) = self.ivars().input.get().pointer else { return };
        let shape = if self.over_bar(p) { Cursor::Arrow } else { self.ivars().editor.borrow().cursor_shape(p) };
        #[allow(deprecated)] // the replacements need macOS 15
        let cursor = match shape {
            Cursor::Arrow => NSCursor::arrowCursor(),
            Cursor::Cross => NSCursor::crosshairCursor(),
            Cursor::Hand => NSCursor::openHandCursor(),
            Cursor::Text => NSCursor::IBeamCursor(),
            Cursor::LeftRight => NSCursor::resizeLeftRightCursor(),
            Cursor::UpDown => NSCursor::resizeUpDownCursor(),
        };
        cursor.set();
    }

    fn position(&self, event: &NSEvent) -> Point {
        let p = self.convertPoint_fromView(event.locationInWindow(), None);
        (p.x, p.y)
    }

    fn over_bar(&self, p: Point) -> bool {
        let e = self.ivars().editor.borrow();
        let (bar, options) = overlay::bars(&e);
        e.is_idle() && [bar, options].iter().flatten().any(|r| r.contains(p))
    }

    fn command_at(&self, p: Point) -> Option<Command> {
        self.ivars().hits.borrow().iter().find(|h| h.rect.contains(p)).map(|h| h.action)
    }

    /// Typing uses a native field, so that input methods for Chinese and others work.
    fn edit_text(&self, at: Point, size: f64, color: u32) {
        let mtm = self.mtm();
        let selection = overlay::rect(self.ivars().editor.borrow().selection);
        let width = (selection.right() - at.0).max(120.0);
        let at = (at.0, at.1 - size * 0.6);
        let field =
            NSTextField::initWithFrame(NSTextField::alloc(mtm), Rect::new(at.0 - 2.0, at.1, width, size * 1.5).into());
        field.setBordered(false);
        field.setDrawsBackground(false);
        field.setFocusRingType(NSFocusRingType::None);
        field.setFont(Some(&NSFont::systemFontOfSize(size)));
        let [r, g, b, _] = minimalad_ui::Color::rgb(color).parts();
        field.setTextColor(Some(&NSColor::colorWithSRGBRed_green_blue_alpha(r, g, b, 1.0)));
        field.setPlaceholderString(Some(&NSString::from_str("…")));
        // SAFETY: this view implements the selector, and it owns the field.
        unsafe {
            field.setTarget(Some(self));
            field.setAction(Some(sel!(commitText:)));
            field.setDelegate(Some(objc2::runtime::ProtocolObject::from_ref(self)));
        }
        self.addSubview(&field);
        if let Some(window) = self.window() {
            window.makeFirstResponder(Some(&field));
        }
        if let Some(editor) = field.currentEditor() {
            editor.setSelectedRange(NSRange::new(0, 0));
        }
        self.ivars().entry.replace(Some(Entry { field, at, size, color }));
    }

    fn end_text(&self) -> Option<Entry> {
        let entry = self.ivars().entry.take()?;
        // SAFETY: clears the references to this view.
        unsafe {
            entry.field.setAction(None);
            entry.field.setDelegate(None);
        }
        entry.field.validateEditing();
        entry.field.removeFromSuperview();
        if let Some(window) = self.window() {
            window.makeFirstResponder(Some(self));
        }
        Some(entry)
    }

    pub fn commit_text(&self) {
        let Some(e) = self.end_text() else { return };
        self.ivars().editor.borrow_mut().add_text(&e.field.stringValue().to_string(), e.at, e.size, e.color);
        self.setNeedsDisplay(true);
        self.refresh();
    }
}

/// The selected area in points.
pub fn area(view: &Overlay) -> Rect {
    view.editor(|e| overlay::rect(e.selection))
}
