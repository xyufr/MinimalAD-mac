//! Small windows whose content is given by closures.
use crate::shell::app;
use minimalad_ui::{Canvas, Control, Event, Hit, Input, Painter, Rect, Scene, Tokens, Ui};
use objc2::{
    define_class, msg_send,
    rc::Retained,
    runtime::{AnyObject, ProtocolObject},
    DefinedClass, MainThreadMarker, MainThreadOnly,
};
use objc2_app_kit::*;
use objc2_foundation::{NSNotification, NSObject, NSObjectProtocol, NSPoint, NSRect, NSSize, NSString};
use std::cell::RefCell;

type Draw<A> = Box<dyn Fn(&mut Ui<A>, (f64, f64), Rect)>;

/// Draws with `draw`, runs `act` for its controls, and gives other events to `event`.
pub struct Closures<A> {
    draw: Draw<A>,
    act: Box<dyn Fn(A)>,
    event: Box<dyn Fn(Event) -> bool>,
    tokens: Option<&'static Tokens>,
    hits: RefCell<Vec<Hit<A>>>,
    tips: RefCell<Vec<(Rect, String)>>,
}

impl<A: Clone + 'static> Closures<A> {
    pub fn boxed(
        tokens: Option<&'static Tokens>,
        draw: impl Fn(&mut Ui<A>, (f64, f64), Rect) + 'static,
        act: impl Fn(A) + 'static,
        event: impl Fn(Event) -> bool + 'static,
    ) -> Box<dyn Scene> {
        Box::new(Self {
            draw: Box::new(draw),
            act: Box::new(act),
            event: Box::new(event),
            tokens,
            hits: RefCell::default(),
            tips: RefCell::default(),
        })
    }
}

/// Colors of the theme that is set now.
pub fn tokens() -> &'static Tokens {
    app().map_or(&minimalad_ui::theme::LIGHT, |a| a.model.borrow().tokens())
}

pub fn controls<A>(hits: &[Hit<A>]) -> Vec<Control> {
    hits.iter().map(|h| Control { rect: h.rect, role: h.role, label: h.label.clone(), on: h.on }).collect()
}

impl<A: Clone> Scene for Closures<A> {
    fn draw(&self, p: &Painter, size: (f64, f64), visible: Rect, input: Input) {
        let mut ui = Ui::new(p, self.tokens.unwrap_or_else(tokens), input, visible);
        (self.draw)(&mut ui, size, visible);
        self.hits.replace(ui.hits);
        self.tips.replace(ui.tips);
    }
    fn controls(&self) -> Vec<Control> {
        controls(&self.hits.borrow())
    }
    fn tips(&self) -> Vec<(Rect, String)> {
        self.tips.borrow().clone()
    }
    fn activate(&self, index: usize) {
        let action = self.hits.borrow().get(index).map(|h| h.action.clone());
        if let Some(action) = action {
            (self.act)(action);
        }
    }
    fn event(&self, event: Event) -> bool {
        (self.event)(event)
    }
}

pub struct TargetIvars {
    closed: Box<dyn Fn()>,
    fired: Box<dyn Fn()>,
}

define_class!(
    // SAFETY: NSObject has no subclassing requirements, and there is no Drop.
    #[unsafe(super(NSObject))]
    #[thread_kind = MainThreadOnly]
    #[name = "MADTarget"]
    #[ivars = TargetIvars]
    pub struct Target;

    unsafe impl NSObjectProtocol for Target {}

    unsafe impl NSWindowDelegate for Target {
        #[unsafe(method(windowWillClose:))]
        fn will_close(&self, _n: &NSNotification) {
            (self.ivars().closed)();
        }
    }

    impl Target {
        /// Action of native controls.
        #[unsafe(method(fire:))]
        fn fire(&self, _sender: Option<&AnyObject>) {
            (self.ivars().fired)();
        }
    }
);

impl Target {
    pub fn new(mtm: MainThreadMarker, closed: impl Fn() + 'static, fired: impl Fn() + 'static) -> Retained<Self> {
        let this = Self::alloc(mtm).set_ivars(TargetIvars { closed: Box::new(closed), fired: Box::new(fired) });
        // SAFETY: init is inherited from NSObject.
        unsafe { msg_send![super(this), init] }
    }
}

define_class!(
    // SAFETY: NSPanel may be subclassed; only a getter is overridden.
    #[unsafe(super(NSPanel))]
    #[thread_kind = MainThreadOnly]
    #[name = "MADPanel"]
    pub struct Panel;

    impl Panel {
        #[unsafe(method(canBecomeKeyWindow))]
        fn can_become_key(&self) -> bool {
            true
        }
    }
);

impl Panel {
    /// A borderless panel on all spaces that can take the keyboard without activating the app.
    pub fn borderless(mtm: MainThreadMarker, frame: NSRect) -> Retained<Self> {
        let style = NSWindowStyleMask::Borderless | NSWindowStyleMask::NonactivatingPanel;
        // SAFETY: the designated initializer of NSPanel, which this subclass inherits unchanged.
        let panel: Retained<Self> = unsafe {
            msg_send![Self::alloc(mtm), initWithContentRect: frame, styleMask: style,
                backing: NSBackingStoreType::Buffered, defer: false]
        };
        float(&panel);
        panel
    }
}

/// Colors are drawn as they are, and macOS converts them for the display. Otherwise the app would do it itself, with
/// tables that take 15 MB.
pub fn draw_in_srgb(window: &NSWindow) {
    window.setColorSpace(Some(&NSColorSpace::sRGBColorSpace()));
}

/// Sets up a panel that floats over the windows of all apps.
pub fn float(panel: &NSPanel) {
    draw_in_srgb(panel);
    panel.setOpaque(false);
    panel.setBackgroundColor(Some(&NSColor::clearColor()));
    panel.setHasShadow(true);
    panel.setAllowsToolTipsWhenApplicationIsInactive(true);
    panel.setLevel(NSFloatingWindowLevel);
    panel.setCollectionBehavior(
        NSWindowCollectionBehavior::CanJoinAllSpaces | NSWindowCollectionBehavior::FullScreenAuxiliary,
    );
    // SAFETY: panels are kept in a Retained, so they must not also free themselves.
    unsafe { panel.setReleasedWhenClosed(false) };
}

/// An ordinary window filled by one canvas.
pub fn window(
    mtm: MainThreadMarker,
    title: &str,
    (w, h): (f64, f64),
    min: (f64, f64),
    scene: Box<dyn Scene>,
    target: &Target,
) -> (Retained<NSWindow>, Retained<Canvas>) {
    let style = NSWindowStyleMask::Titled
        | NSWindowStyleMask::Closable
        | NSWindowStyleMask::Miniaturizable
        | NSWindowStyleMask::Resizable;
    let frame = NSRect::new(NSPoint::default(), NSSize::new(w, h));
    // SAFETY: the window is kept in a Retained, so it must not also free itself when it closes.
    let window = unsafe {
        let window = NSWindow::initWithContentRect_styleMask_backing_defer(
            NSWindow::alloc(mtm),
            frame,
            style,
            NSBackingStoreType::Buffered,
            false,
        );
        window.setReleasedWhenClosed(false);
        window
    };
    draw_in_srgb(&window);
    window.setTitle(&NSString::from_str(title));
    window.setContentMinSize(NSSize::new(min.0, min.1));
    window.setAppearance(appearance(tokens().dark).as_deref());
    window.setDelegate(Some(ProtocolObject::from_ref(target)));
    let canvas = Canvas::new(mtm, Rect::new(0.0, 0.0, w, h), scene);
    window.setContentView(Some(&canvas));
    window.center();
    (window, canvas)
}

pub fn appearance(dark: bool) -> Option<Retained<NSAppearance>> {
    // SAFETY: constants exported by AppKit.
    NSAppearance::appearanceNamed(unsafe {
        if dark {
            NSAppearanceNameDarkAqua
        } else {
            NSAppearanceNameAqua
        }
    })
}

pub fn bring_forward(mtm: MainThreadMarker, window: &NSWindow) {
    window.makeKeyAndOrderFront(None);
    #[allow(deprecated)] // the replacement cannot bring an accessory app to the front
    NSApplication::sharedApplication(mtm).activateIgnoringOtherApps(true);
}
