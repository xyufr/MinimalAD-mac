//! A slim, rounded scroll bar in the colors of the theme. Scrolling, dragging and accessibility stay those of AppKit.
use crate::{Painter, Rect, Tokens};
use objc2::{define_class, msg_send, rc::Retained, AnyThread, DefinedClass, MainThreadMarker, MainThreadOnly};
use objc2_app_kit::{
    NSControlSize, NSEvent, NSGraphicsContext, NSScroller, NSScrollerPart, NSScrollerStyle, NSTrackingArea,
    NSTrackingAreaOptions, NSView,
};
use objc2_foundation::{NSObjectProtocol, NSRect};
use std::cell::Cell;

const WIDTH: f64 = 14.0;

pub struct Ivars {
    tokens: Cell<&'static Tokens>,
    hovered: Cell<bool>,
    pressed: Cell<bool>,
}

define_class!(
    // SAFETY: NSScroller allows subclasses that draw themselves, and there is no Drop.
    #[unsafe(super(NSScroller))]
    #[thread_kind = MainThreadOnly]
    #[name = "MADScrollBar"]
    #[ivars = Ivars]
    pub struct ScrollBar;

    impl ScrollBar {
        /// macOS shows it beside the page with a mouse, and over the page with a trackpad.
        #[unsafe(method(isCompatibleWithOverlayScrollers))]
        fn is_compatible_with_overlay() -> bool {
            true
        }

        #[unsafe(method(scrollerWidthForControlSize:scrollerStyle:))]
        fn width(_size: NSControlSize, _style: NSScrollerStyle) -> f64 {
            WIDTH
        }

        /// Otherwise macOS shows its own picture and never calls the methods below.
        #[unsafe(method(wantsUpdateLayer))]
        fn wants_update_layer(&self) -> bool {
            false
        }

        /// The background is that of the scroll view.
        #[unsafe(method(drawRect:))]
        fn draw_rect(&self, _dirty: NSRect) {}

        #[unsafe(method(drawKnobSlotInRect:highlight:))]
        fn draw_slot(&self, _slot: NSRect, _highlight: bool) {}

        #[unsafe(method(drawKnob))]
        fn draw_knob(&self) {
            let knob: Rect = self.rectForPart(NSScrollerPart::Knob).into();
            let s = self.ivars();
            let (w, strength) = match (s.pressed.get(), s.hovered.get()) {
                (true, _) => (8.0, 0.9),
                (_, true) => (8.0, 0.7),
                _ => (6.0, 0.4),
            };
            let bar = Rect::new(self.bounds().size.width - 3.0 - w, knob.y + 2.0, w, (knob.h - 4.0).max(w));
            self.paint(|p| p.fill(bar, w / 2.0, s.tokens.get().text3.alpha(strength)));
        }

        #[unsafe(method(updateTrackingAreas))]
        fn update_tracking_areas(&self) {
            // SAFETY: the superclass implements this method with the same signature.
            let _: () = unsafe { msg_send![super(self), updateTrackingAreas] };
            if self.trackingAreas().iter().any(|a| a.options().contains(NSTrackingAreaOptions::ActiveAlways)) {
                return;
            }
            let options = NSTrackingAreaOptions::MouseEnteredAndExited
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

        #[unsafe(method(mouseEntered:))]
        fn mouse_entered(&self, event: &NSEvent) {
            // SAFETY: as above.
            let _: () = unsafe { msg_send![super(self), mouseEntered: event] };
            self.set(&self.ivars().hovered, true);
        }

        #[unsafe(method(mouseExited:))]
        fn mouse_exited(&self, event: &NSEvent) {
            // SAFETY: as above.
            let _: () = unsafe { msg_send![super(self), mouseExited: event] };
            self.set(&self.ivars().hovered, false);
        }

        #[unsafe(method(mouseDown:))]
        fn mouse_down(&self, event: &NSEvent) {
            self.set(&self.ivars().pressed, true);
            // SAFETY: as above. It returns when the button is released.
            let _: () = unsafe { msg_send![super(self), mouseDown: event] };
            self.set(&self.ivars().pressed, false);
        }
    }

    unsafe impl NSObjectProtocol for ScrollBar {}
);

impl ScrollBar {
    /// A vertical one. The scroll view gives it its place.
    pub fn new(mtm: MainThreadMarker, tokens: &'static Tokens) -> Retained<Self> {
        let ivars = Ivars { tokens: Cell::new(tokens), hovered: Cell::default(), pressed: Cell::default() };
        // The shape tells NSScroller that it is vertical.
        let frame: NSRect = Rect::new(0.0, 0.0, WIDTH, 100.0).into();
        // SAFETY: initWithFrame is the designated initializer of NSScroller.
        unsafe { msg_send![super(Self::alloc(mtm).set_ivars(ivars)), initWithFrame: frame] }
    }

    pub fn set_tokens(&self, tokens: &'static Tokens) {
        self.ivars().tokens.set(tokens);
        NSView::setNeedsDisplay(self, true);
    }

    fn paint(&self, draw: impl FnOnce(&Painter)) {
        if let Some(context) = NSGraphicsContext::currentContext() {
            draw(&Painter::new(&context.CGContext()));
        }
    }

    fn set(&self, state: &Cell<bool>, value: bool) {
        state.set(value);
        NSView::setNeedsDisplay(self, true);
    }
}
