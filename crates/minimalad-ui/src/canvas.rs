//! One NSView per window that shows a scene, and passes mouse, keyboard and VoiceOver to its controls.
use crate::{widgets::Role, Input, Painter, Rect};
use objc2::{
    define_class, msg_send, rc::Retained, runtime::AnyObject, AnyThread, DefinedClass, MainThreadMarker, MainThreadOnly,
};
use objc2_app_kit::{
    NSAccessibilityButtonRole, NSAccessibilityCheckBoxRole, NSAccessibilityElement, NSAccessibilityGroupRole,
    NSAccessibilityRadioButtonRole, NSAccessibilityRole, NSEvent, NSEventModifierFlags, NSGraphicsContext,
    NSTrackingArea, NSTrackingAreaOptions, NSView, NSWindowSharingType,
};
use objc2_foundation::{NSArray, NSCopying, NSNumber, NSObjectProtocol, NSPoint, NSRect, NSSize, NSString};
use std::{
    cell::{Cell, RefCell},
    ffi::c_void,
};

#[derive(Clone, Debug, PartialEq)]
pub enum Event {
    Click,
    RightClick,
    DoubleClick,
    /// The wheel or two fingers, up when positive, and where the pointer is.
    Scroll(f64, (f64, f64)),
    /// Total movement since the button went down, in screen points with y pointing up.
    Drag(f64, f64),
    DragEnd,
    /// The pointer is at this position of the canvas, not over a control.
    Pointer(f64, f64),
    Key {
        code: u16,
        text: String,
        command: bool,
        shift: bool,
    },
}

/// What a control looks like from the outside.
pub struct Control {
    pub rect: Rect,
    pub role: Role,
    pub label: String,
    pub on: Option<bool>,
}

/// Content of a canvas. `index` refers to the controls of the last drawing.
pub trait Scene {
    fn draw(&self, p: &Painter, size: (f64, f64), visible: Rect, input: Input);
    fn controls(&self) -> Vec<Control>;
    /// Texts that appear when the pointer rests on a place.
    fn tips(&self) -> Vec<(Rect, String)> {
        Vec::new()
    }
    fn activate(&self, index: usize);
    /// A right click on a control. Returns whether it has a menu.
    fn secondary(&self, _index: usize) -> bool {
        false
    }
    /// Returns whether the event was used. Clicks arrive here only when no control was hit.
    fn event(&self, event: Event) -> bool;
}

pub struct Ivars {
    scene: RefCell<Box<dyn Scene>>,
    input: Cell<Input>,
    pressed: Cell<Option<usize>>,
    hovered: Cell<Option<usize>>,
    start: Cell<Option<NSPoint>>,
    dragged: Cell<bool>,
    tips: RefCell<Vec<(Rect, String)>>,
}

define_class!(
    // SAFETY: NSView has no subclassing requirements beyond the main thread, and there is no Drop.
    #[unsafe(super(NSView))]
    #[thread_kind = MainThreadOnly]
    #[name = "MADCanvas"]
    #[ivars = Ivars]
    pub struct Canvas;

    impl Canvas {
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
        fn draw_rect(&self, dirty: NSRect) {
            let Some(ctx) = NSGraphicsContext::currentContext().map(|c| c.CGContext()) else { return };
            let size = self.bounds().size;
            let scene = self.ivars().scene.borrow();
            scene.draw(&Painter::new(&ctx), (size.width, size.height), dirty.into(), self.ivars().input.get());
            let tips = scene.tips();
            drop(scene);
            self.set_tips(tips);
        }

        #[unsafe(method_id(view:stringForToolTip:point:userData:))]
        fn tip(&self, _view: &NSView, _tag: isize, at: NSPoint, _data: *mut c_void) -> Option<Retained<NSString>> {
            self.tip_at((at.x, at.y)).map(|t| NSString::from_str(&t))
        }

        #[unsafe(method(updateTrackingAreas))]
        fn update_tracking_areas(&self) {
            // SAFETY: the superclass implements this method with the same signature.
            let _: () = unsafe { msg_send![super(self), updateTrackingAreas] };
            // It follows the size of the view by itself. The other areas belong to the tooltips of AppKit.
            if self.trackingAreas().iter().any(|a| a.options().contains(NSTrackingAreaOptions::MouseMoved)) {
                return;
            }
            let options = NSTrackingAreaOptions::MouseEnteredAndExited
                | NSTrackingAreaOptions::MouseMoved
                | NSTrackingAreaOptions::ActiveAlways
                | NSTrackingAreaOptions::InVisibleRect;
            // SAFETY: the owner is this view, which implements the mouse methods and outlives its tracking areas.
            let area = unsafe {
                NSTrackingArea::initWithRect_options_owner_userInfo(
                    NSTrackingArea::alloc(),
                    self.bounds(),
                    options,
                    Some(self),
                    None,
                )
            };
            self.addTrackingArea(&area);
        }

        #[unsafe(method(mouseMoved:))]
        fn mouse_moved(&self, event: &NSEvent) {
            let at = self.position(event);
            self.point_at(Some(at));
            if self.ivars().hovered.get().is_none() {
                self.send(Event::Pointer(at.0, at.1));
            }
        }

        #[unsafe(method(mouseEntered:))]
        fn mouse_entered(&self, event: &NSEvent) {
            self.point_at(Some(self.position(event)));
        }

        #[unsafe(method(mouseExited:))]
        fn mouse_exited(&self, _event: &NSEvent) {
            self.point_at(None);
        }

        #[unsafe(method(mouseDown:))]
        fn mouse_down(&self, event: &NSEvent) {
            let at = self.position(event);
            self.ivars().start.set(Some(NSEvent::mouseLocation()));
            self.ivars().dragged.set(false);
            self.ivars().pressed.set(self.control_at(at));
            if event.clickCount() == 2 && self.ivars().pressed.get().is_none() && self.send(Event::DoubleClick) {
                self.ivars().start.set(None);
                return;
            }
            self.change_input(|i| (i.down, i.pointer, i.focus) = (true, Some(at), None));
        }

        #[unsafe(method(mouseDragged:))]
        fn mouse_dragged(&self, event: &NSEvent) {
            let Some(start) = self.ivars().start.get() else { return };
            let now = NSEvent::mouseLocation();
            let (dx, dy) = (now.x - start.x, now.y - start.y);
            if self.ivars().pressed.get().is_none() && (self.ivars().dragged.get() || dx.hypot(dy) > 3.0) {
                self.ivars().dragged.set(true);
                self.send(Event::Drag(dx, dy));
            }
            self.point_at(Some(self.position(event)));
        }

        #[unsafe(method(mouseUp:))]
        fn mouse_up(&self, event: &NSEvent) {
            let pressed = self.ivars().pressed.take();
            if self.ivars().start.take().is_none() {
                return;
            }
            self.change_input(|i| i.down = false);
            if self.ivars().dragged.replace(false) {
                self.send(Event::DragEnd);
            } else if pressed.is_none() {
                self.send(Event::Click);
            } else if pressed == self.control_at(self.position(event)) {
                self.activate(pressed.unwrap());
            }
        }

        #[unsafe(method(scrollWheel:))]
        fn scroll_wheel(&self, event: &NSEvent) {
            // A wheel counts lines, a trackpad points.
            let unit = if event.hasPreciseScrollingDeltas() { 1.0 } else { 12.0 };
            if self.send(Event::Scroll(event.scrollingDeltaY() * unit, self.position(event))) {
                // What is under the pointer has changed.
                self.ivars().hovered.set(None);
            } else {
                // SAFETY: the superclass passes the event on to a scroll view around this one.
                let _: () = unsafe { msg_send![super(self), scrollWheel: event] };
            }
        }

        #[unsafe(method(rightMouseDown:))]
        fn right_mouse_down(&self, event: &NSEvent) {
            let used = self
                .control_at(self.position(event))
                .is_some_and(|i| self.ivars().scene.borrow().secondary(i));
            if !used {
                self.send(Event::RightClick);
            }
        }

        #[unsafe(method(keyDown:))]
        fn key_down(&self, event: &NSEvent) {
            const TAB: u16 = 48;
            const RETURN: u16 = 36;
            const SPACE: u16 = 49;
            let flags = event.modifierFlags();
            let shift = flags.contains(NSEventModifierFlags::Shift);
            let command = flags.contains(NSEventModifierFlags::Command);
            let focus = self.ivars().input.get().focus;
            match (event.keyCode(), focus) {
                (TAB, _) => {
                    let count = self.ivars().scene.borrow().controls().len();
                    if count > 0 {
                        let next = match (focus, shift) {
                            (None, false) => 0,
                            (None, true) => count - 1,
                            (Some(i), false) => (i + 1) % count,
                            (Some(i), true) => (i + count - 1) % count,
                        };
                        self.change_input(|i| i.focus = Some(next));
                        if let Some(c) = self.ivars().scene.borrow().controls().get(next) {
                            self.scrollRectToVisible(c.rect.inset(-8.0, -8.0).into());
                        }
                    }
                }
                (SPACE | RETURN, Some(i)) => self.activate(i),
                (code, _) => {
                    let text = event.charactersIgnoringModifiers().map_or(String::new(), |s| s.to_string());
                    if !self.send(Event::Key { code, text, command, shift }) {
                        // SAFETY: as above.
                        let _: () = unsafe { msg_send![super(self), keyDown: event] };
                    }
                }
            }
        }

        #[unsafe(method(isAccessibilityElement))]
        fn is_accessibility_element(&self) -> bool {
            true
        }

        #[unsafe(method_id(accessibilityRole))]
        fn accessibility_role(&self) -> Option<Retained<NSAccessibilityRole>> {
            // SAFETY: a constant exported by AppKit.
            Some(unsafe { NSAccessibilityGroupRole }.copy())
        }

        #[unsafe(method_id(accessibilityChildren))]
        fn accessibility_children(&self) -> Option<Retained<NSArray>> {
            let canvas = objc2::rc::Weak::new(self);
            let press = move |i| {
                if let Some(c) = canvas.load() {
                    c.activate(i);
                }
            };
            let controls = self.ivars().scene.borrow().controls();
            Some(accessibility_children(self, controls, std::rc::Rc::new(press)))
        }
    }

    unsafe impl NSObjectProtocol for Canvas {}
);

impl Canvas {
    pub fn new(mtm: MainThreadMarker, frame: Rect, scene: Box<dyn Scene>) -> Retained<Self> {
        let this = Self::alloc(mtm).set_ivars(Ivars {
            scene: RefCell::new(scene),
            input: Cell::default(),
            pressed: Cell::default(),
            hovered: Cell::default(),
            start: Cell::default(),
            dragged: Cell::default(),
            tips: RefCell::default(),
        });
        // SAFETY: initWithFrame: is the designated initializer of NSView.
        unsafe { msg_send![super(this), initWithFrame: NSRect::from(frame)] }
    }

    pub fn redraw(&self) {
        self.setNeedsDisplay(true);
    }

    pub fn set_height(&self, height: f64) {
        let size = self.frame().size;
        if (size.height - height).abs() > 0.5 {
            self.setFrameSize(NSSize { height, ..size });
        }
    }

    /// The text that appears when the pointer rests there.
    pub fn tip_at(&self, at: (f64, f64)) -> Option<String> {
        self.ivars().tips.borrow().iter().rev().find(|t| t.0.contains(at)).map(|t| t.1.clone())
    }

    /// Only registers them again when something changed. Otherwise a text would vanish with every redraw.
    ///
    /// AppKit shows them in a window of its own, which recordings and screenshots would include. So a window that is
    /// hidden from them, such as the recording controls, has none.
    fn set_tips(&self, mut tips: Vec<(Rect, String)>) {
        if self.window().is_none_or(|w| w.sharingType() == NSWindowSharingType::None) {
            tips.clear();
        }
        if *self.ivars().tips.borrow() == tips {
            return;
        }
        self.removeAllToolTips();
        for (rect, _) in &tips {
            // SAFETY: the owner is this view, which implements the method and removes its tooltips when it goes away.
            unsafe { self.addToolTipRect_owner_userData((*rect).into(), self, std::ptr::null_mut()) };
        }
        self.ivars().tips.replace(tips);
    }

    fn position(&self, event: &NSEvent) -> (f64, f64) {
        let p = self.convertPoint_fromView(event.locationInWindow(), None);
        (p.x, p.y)
    }

    fn control_at(&self, at: (f64, f64)) -> Option<usize> {
        // Later controls are drawn on top of earlier ones.
        self.ivars().scene.borrow().controls().iter().rposition(|c| c.rect.contains(at))
    }

    fn change_input(&self, change: impl FnOnce(&mut Input)) {
        let mut input = self.ivars().input.get();
        change(&mut input);
        self.ivars().input.set(input);
        self.redraw();
    }

    /// Redraws only when the pointer enters or leaves a control, not for every movement.
    fn point_at(&self, at: Option<(f64, f64)>) {
        let mut input = self.ivars().input.get();
        let inside = |p: Option<(f64, f64)>| p.is_some();
        let entered = inside(input.pointer) != inside(at);
        input.pointer = at;
        self.ivars().input.set(input);
        let over = at.and_then(|p| self.control_at(p));
        if self.ivars().hovered.replace(over) != over || entered {
            self.redraw();
        }
    }

    fn send(&self, event: Event) -> bool {
        self.ivars().scene.borrow().event(event)
    }

    fn activate(&self, index: usize) {
        self.ivars().scene.borrow().activate(index);
        self.redraw();
    }
}

/// Describes drawn controls to VoiceOver as children of `view`, which must be flipped.
pub fn accessibility_children(view: &NSView, controls: Vec<Control>, press: Press) -> Retained<NSArray> {
    let make = |(i, c): (usize, Control)| -> Retained<AnyObject> {
        AxControl::new(view, i, &c, press.clone()).into_super().into_super().into()
    };
    let list: Vec<_> = controls.into_iter().enumerate().map(make).collect();
    NSArray::from_retained_slice(&list)
}

pub type Press = std::rc::Rc<dyn Fn(usize)>;

pub struct AxIvars {
    press: Press,
    index: usize,
}

define_class!(
    // SAFETY: NSAccessibilityElement may be subclassed freely, and there is no Drop.
    #[unsafe(super(NSAccessibilityElement))]
    #[name = "MADControl"]
    #[ivars = AxIvars]
    struct AxControl;

    impl AxControl {
        #[unsafe(method(accessibilityPerformPress))]
        fn press(&self) -> bool {
            (self.ivars().press)(self.ivars().index);
            true
        }
    }
);

impl AxControl {
    fn new(view: &NSView, index: usize, control: &Control, press: Press) -> Retained<Self> {
        let this = Self::alloc().set_ivars(AxIvars { press, index });
        // SAFETY: init is inherited from NSObject. The constants are exported by AppKit, and the parent is a view.
        unsafe {
            let this: Retained<Self> = msg_send![super(this), init];
            let role = match control.role {
                Role::Button | Role::Row => NSAccessibilityButtonRole,
                Role::Toggle => NSAccessibilityCheckBoxRole,
                Role::Tab => NSAccessibilityRadioButtonRole,
            };
            let _: () = msg_send![&*this, setAccessibilityRole: role];
            let _: () = msg_send![&*this, setAccessibilityLabel: &*NSString::from_str(&control.label)];
            let _: () = msg_send![&*this, setAccessibilityParent: view];
            if let Some(on) = control.on {
                let _: () = msg_send![&*this, setAccessibilityValue: &*NSNumber::new_bool(on)];
            }
            // Frames relative to the parent count from its lower left corner.
            let mut r = control.rect;
            r.y = view.bounds().size.height - r.bottom();
            let _: () = msg_send![&*this, setAccessibilityFrameInParentSpace: NSRect::from(r)];
            this
        }
    }
}
