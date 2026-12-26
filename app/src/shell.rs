//! Windows, the menu bar item, the timer and menus. All of it lives on the main thread.
use crate::{
    disk,
    model::{Action, Folder, Model, Slot, Tab},
    recording,
    scene::{self, float, Panel, Target},
    views::{self, flyout, main_window, strip},
};
use block2::RcBlock;
use minimalad_config::{save_folder, ConfigStore, DisplayMode, Metric, Placement};
use minimalad_core::{time, Hotkey, Lang, K};
use minimalad_monitor::{
    diagnostics::{self, Diagnostics},
    SpikeTracker,
};
use minimalad_platform_macos::{
    dialog, hotkey, login, net, notify, on_main, on_main_after,
    permission::Permission,
    pooled, process, return_free_memory,
    telemetry::{Collector, Wanted},
};
use minimalad_ui::{Canvas, Event, Input, Painter, Rect, Scene, ScrollBar, Ui};
use objc2::{
    define_class, msg_send,
    rc::Retained,
    runtime::{AnyObject, ProtocolObject},
    sel, MainThreadMarker, MainThreadOnly,
};
use objc2_app_kit::*;
use objc2_foundation::{
    ns_string, NSLocale, NSNotification, NSObject, NSObjectProtocol, NSPoint, NSProcessInfo, NSRect, NSSize, NSString,
    NSTimer, NSURL,
};
use std::{
    cell::{Cell, RefCell},
    rc::Rc,
    time::{Duration, Instant},
};

thread_local! {
    static APP: RefCell<Option<Rc<App>>> = const { RefCell::new(None) };
}

pub(crate) fn app() -> Option<Rc<App>> {
    APP.with_borrow(Clone::clone)
}

pub(crate) struct App {
    pub(crate) mtm: MainThreadMarker,
    delegate: Retained<Delegate>,
    store: ConfigStore,
    pub(crate) model: RefCell<Model>,
    collector: RefCell<Collector>,
    spikes: RefCell<SpikeTracker>,
    /// Whether the last sample took over the slower values of the one before.
    reused: Cell<bool>,
    timer: RefCell<Option<Retained<NSTimer>>>,
    item: RefCell<Option<Retained<NSStatusItem>>>,
    strip: RefCell<Option<Retained<Canvas>>>,
    floating: RefCell<Option<Retained<NSPanel>>>,
    strip_key: RefCell<String>,
    flyout: RefCell<Option<(Retained<Panel>, Retained<Canvas>)>>,
    flyout_closed: Cell<Option<Instant>>,
    clicks: RefCell<Option<Retained<AnyObject>>>,
    main: RefCell<Option<MainWindow>>,
    open_menu: RefCell<Option<Retained<NSMenu>>>,
    chosen: Cell<Option<usize>>,
    pub(crate) download: RefCell<Option<net::Download>>,
    diagnostics: RefCell<Option<(Retained<Panel>, Retained<Canvas>)>>,
    /// Seconds that a message to the main thread last waited.
    latency: Cell<f64>,
    color_index: Cell<usize>,
}

struct MainWindow {
    /// Native, so that every input method works. Only visible on the disk page.
    search: Retained<NSSearchField>,
    _search_target: Retained<Target>,
    window: Retained<NSWindow>,
    sidebar: Retained<Canvas>,
    page: Retained<Canvas>,
    scroll: Retained<NSScrollView>,
    scroll_bar: Retained<ScrollBar>,
}

#[derive(Clone, Copy, PartialEq)]
enum PageKind {
    Strip { floating: bool },
    Flyout,
    Sidebar,
    Main,
    Diagnostics,
}

struct Page {
    kind: PageKind,
    hits: RefCell<Vec<minimalad_ui::Hit<Action>>>,
    tips: RefCell<Vec<(Rect, String)>>,
    /// Where the floating strip was when a drag began.
    origin: Cell<Option<NSPoint>>,
}

impl Page {
    fn boxed(kind: PageKind) -> Box<dyn Scene> {
        Box::new(Self { kind, hits: RefCell::default(), tips: RefCell::default(), origin: Cell::default() })
    }
}

fn is_dark() -> bool {
    let appearance = NSAppearance::currentDrawingAppearance();
    appearance.name().to_string().contains("Dark")
}

impl Scene for Page {
    fn draw(&self, p: &Painter, size: (f64, f64), visible: Rect, input: Input) {
        let Some(app) = app() else { return };
        let start = Instant::now();
        let m = app.model.borrow();
        let tokens = if self.kind == PageKind::Flyout { m.flyout_tokens() } else { m.tokens() };
        let mut ui = Ui::new(p, tokens, input, visible);
        match self.kind {
            PageKind::Strip { floating } => strip::draw(p, &m, size, is_dark(), input.pointer.is_some(), floating),
            PageKind::Flyout => flyout::draw(&mut ui, &m, size),
            PageKind::Sidebar => main_window::sidebar(&mut ui, &m, size),
            PageKind::Main => {
                main_window::page(&mut ui, &m, size);
            }
            PageKind::Diagnostics => views::diagnostics::draw(&mut ui, &m, size),
        }
        if diagnostics::enabled() {
            diagnostics::frame(start.elapsed().as_secs_f64());
        }
        self.hits.replace(ui.hits);
        self.tips.replace(ui.tips);
    }

    fn tips(&self) -> Vec<(Rect, String)> {
        self.tips.borrow().clone()
    }

    fn controls(&self) -> Vec<minimalad_ui::Control> {
        let control = |h: &minimalad_ui::Hit<Action>| minimalad_ui::Control {
            rect: h.rect,
            role: h.role,
            label: h.label.clone(),
            on: h.on,
        };
        self.hits.borrow().iter().map(control).collect()
    }

    fn activate(&self, index: usize) {
        let action = self.hits.borrow().get(index).map(|h| h.action.clone());
        if let (Some(action), Some(app)) = (action, app()) {
            app.run(action);
        }
    }

    fn secondary(&self, index: usize) -> bool {
        let action = self.hits.borrow().get(index).map(|h| h.action.clone());
        let (Some(Action::Disk(disk::Act::Select(i))), Some(app)) = (action, app()) else { return false };
        // The menu runs its own event loop, and the drawing below it must be able to go on.
        app.later(move || {
            if let Some(app) = crate::shell::app() {
                app.disk_menu(i);
            }
        });
        true
    }

    fn event(&self, event: Event) -> bool {
        const ESCAPE: u16 = 53;
        let Some(app) = app() else { return false };
        match (self.kind, event) {
            (PageKind::Strip { .. }, Event::Click) => app.run(Action::ToggleFlyout),
            (PageKind::Strip { .. }, Event::RightClick) => app.show_menu(),
            (PageKind::Main, Event::Key { code, .. }) => {
                if app.on_disk_page() && app.model.borrow_mut().disk.key(code) {
                    app.redraw_page();
                    return true;
                }
                return app.key_for_hotkey(code);
            }
            (PageKind::Main, Event::Scroll(by, at)) => {
                if !app.on_disk_page() || !app.model.borrow().disk.scroll(by, at) {
                    return false;
                }
                app.redraw_page();
            }
            (PageKind::Strip { floating: true } | PageKind::Diagnostics, Event::Drag(dx, dy)) => {
                let window: Option<Retained<NSPanel>> = match self.kind {
                    PageKind::Diagnostics => app.diagnostics.borrow().as_ref().map(|p| p.0.clone().into_super()),
                    _ => app.floating.borrow().clone(),
                };
                if let Some(panel) = window {
                    let origin = self.origin.get().unwrap_or_else(|| panel.frame().origin);
                    self.origin.set(Some(origin));
                    panel.setFrameOrigin(NSPoint::new(origin.x + dx, origin.y + dy));
                }
            }
            (PageKind::Diagnostics, Event::DragEnd) => self.origin.set(None),
            (PageKind::Diagnostics, Event::Key { code: ESCAPE, .. }) => app.run(Action::Diagnostics),
            (PageKind::Strip { floating: true }, Event::DragEnd) => {
                self.origin.set(None);
                app.save_position();
            }
            (PageKind::Flyout, Event::Key { code: ESCAPE, .. }) => app.close_flyout(),
            _ => return false,
        }
        true
    }
}

define_class!(
    // SAFETY: NSObject has no subclassing requirements, and there is no Drop.
    #[unsafe(super(NSObject))]
    #[thread_kind = MainThreadOnly]
    #[name = "MADDelegate"]
    #[ivars = ()]
    struct Delegate;

    unsafe impl NSObjectProtocol for Delegate {}

    unsafe impl NSApplicationDelegate for Delegate {
        #[unsafe(method(applicationDidFinishLaunching:))]
        fn launched(&self, _n: &NSNotification) {
            App::start(self);
        }

        #[unsafe(method(applicationWillTerminate:))]
        fn will_terminate(&self, _n: &NSNotification) {
            recording::finish();
        }

        #[unsafe(method(applicationShouldHandleReopen:hasVisibleWindows:))]
        fn reopen(&self, _app: &NSApplication, _visible: bool) -> bool {
            if let Some(app) = app() {
                app.run(Action::OpenMain);
            }
            true
        }
    }

    unsafe impl NSWindowDelegate for Delegate {
        #[unsafe(method(windowWillClose:))]
        fn will_close(&self, _n: &NSNotification) {
            if let Some(app) = app() {
                app.main_closed();
            }
        }

        #[unsafe(method(windowDidResize:))]
        fn did_resize(&self, _n: &NSNotification) {
            if let Some(app) = app() {
                app.layout_main();
            }
        }

        #[unsafe(method(windowDidResignKey:))]
        fn resigned(&self, n: &NSNotification) {
            let Some(app) = app() else { return };
            let window = n.object().map(|o| Retained::as_ptr(&o).cast::<Panel>());
            let ours = app.flyout.borrow().as_ref().is_some_and(|f| window == Some(Retained::as_ptr(&f.0)));
            if ours && !app.model.borrow().pinned {
                app.close_flyout();
            }
        }
    }

    impl Delegate {
        #[unsafe(method(willSleep:))]
        fn will_sleep(&self, _n: &NSNotification) {
            if let Some(app) = app() {
                app.stop_timer();
            }
        }

        #[unsafe(method(didWake:))]
        fn did_wake(&self, _n: &NSNotification) {
            if let Some(app) = app() {
                app.start_timer();
            }
        }

        #[unsafe(method(colorChanged:))]
        fn color_changed(&self, panel: &NSColorPanel) {
            let Some(app) = app() else { return };
            let Some(c) = panel.color().colorUsingColorSpace(&NSColorSpace::sRGBColorSpace()) else { return };
            let [r, g, b] = [c.redComponent(), c.greenComponent(), c.blueComponent()]
                .map(|v| (v.clamp(0.0, 1.0) * 255.0).round() as u8);
            app.run(Action::Color(app.color_index.get(), format!("#{r:02X}{g:02X}{b:02X}")));
        }

        #[unsafe(method(becameActive:))]
        fn became_active(&self, _n: &NSNotification) {
            if let Some(app) = app() {
                app.read_permissions();
            }
        }

        #[unsafe(method(pick:))]
        fn pick(&self, item: &NSMenuItem) {
            if let Some(app) = app() {
                app.chosen.set(usize::try_from(item.tag()).ok());
            }
        }
    }
);

/// Starts the app and returns when it quits.
pub fn run() {
    let mtm = MainThreadMarker::new().expect("main runs on the main thread");
    let application = NSApplication::sharedApplication(mtm);
    application.setActivationPolicy(NSApplicationActivationPolicy::Accessory);
    // SAFETY: init is inherited from NSObject.
    let delegate: Retained<Delegate> = unsafe { msg_send![super(Delegate::alloc(mtm).set_ivars(())), init] };
    application.setDelegate(Some(ProtocolObject::from_ref(&*delegate)));
    application.run();
}

fn system_language() -> Lang {
    Lang::from_preferences(NSLocale::preferredLanguages().iter().map(|l| l.to_string()))
}

impl App {
    fn start(delegate: &Delegate) {
        let mtm = delegate.mtm();
        let store = ConfigStore::default();
        let mut model = Model::new(store.load());
        let collector = Collector::new();
        model.cpu_brand.clone_from(&collector.cpu_brand);
        model.cores = collector.cores;
        model.system_lang = system_language();
        let spikes = SpikeTracker::new(Some(store.spike_log_path()));
        model.spikes = spikes.recent(5).cloned().collect();
        let this = Rc::new(Self {
            mtm,
            // SAFETY: `delegate` is a live object that the runtime handed to its own method.
            delegate: unsafe { Retained::retain(std::ptr::from_ref(delegate).cast_mut()) }.expect("not null"),
            store,
            model: RefCell::new(model),
            collector: RefCell::new(collector),
            spikes: RefCell::new(spikes),
            timer: RefCell::default(),
            item: RefCell::default(),
            strip: RefCell::default(),
            floating: RefCell::default(),
            strip_key: RefCell::default(),
            flyout: RefCell::default(),
            flyout_closed: Cell::default(),
            clicks: RefCell::default(),
            reused: Cell::default(),
            download: RefCell::default(),
            main: RefCell::default(),
            open_menu: RefCell::default(),
            chosen: Cell::default(),
            diagnostics: RefCell::default(),
            latency: Cell::default(),
            color_index: Cell::default(),
        });
        APP.with_borrow_mut(|a| *a = Some(this.clone()));
        let center = NSWorkspace::sharedWorkspace().notificationCenter();
        // SAFETY: the delegate implements both selectors with one notification argument and is never freed.
        unsafe {
            for (selector, name) in
                [(sel!(willSleep:), NSWorkspaceWillSleepNotification), (sel!(didWake:), NSWorkspaceDidWakeNotification)]
            {
                center.addObserver_selector_name_object(delegate, selector, Some(name), None);
            }
        }
        // SAFETY: as above.
        unsafe {
            objc2_foundation::NSNotificationCenter::defaultCenter().addObserver_selector_name_object(
                delegate,
                sel!(becameActive:),
                Some(NSApplicationDidBecomeActiveNotification),
                None,
            );
        }
        this.place_strip();
        this.tick();
        this.start_timer();
        // The menu bar shows first. What takes longer follows right after.
        on_main(|| {
            if let Some(app) = app() {
                app.finish_start();
            }
        });
        if this.model.borrow().config.auto_check_updates {
            this.check_updates_later(Duration::from_secs(5));
        }
        this.forget_previous_version();
        if !std::env::args().any(|a| a == "--minimized") {
            this.open_main();
        }
        if std::env::var_os("MINIMALAD_TRACE").is_some() {
            eprintln!("ready {:.6}", minimalad_core::time::now());
        }
    }

    fn finish_start(&self) {
        hotkey::install(|slot| {
            if let Some(app) = app() {
                app.hotkey_pressed(slot);
            }
        });
        for slot in [Slot::Diagnostics, Slot::Recording, Slot::Screenshot] {
            let key = self.model.borrow().hotkey(slot);
            let note = if slot == Slot::Recording { K::RecordHotkeyInUse } else { K::ShotHotkeyInUse };
            if !hotkey::register(slot as u32, key) && slot != Slot::Diagnostics {
                self.model.borrow_mut().hotkey_note = Some((slot, note));
            }
        }
        self.read_permissions();
    }

    fn start_timer(&self) {
        self.stop_timer();
        let (enabled, ms) = {
            let c = &self.model.borrow().config.performance;
            (c.enabled, c.refresh_interval_ms as f64)
        };
        if !enabled {
            return;
        }
        let slow = if NSProcessInfo::processInfo().isLowPowerModeEnabled() { 2.0 } else { 1.0 };
        let seconds = ms / 1000.0 * slow;
        let block = RcBlock::new(|_| {
            if let Some(app) = app() {
                pooled(|| app.tick());
            }
        });
        // SAFETY: the block takes the timer argument that the API passes, and runs on this thread's run loop.
        let timer = unsafe { NSTimer::scheduledTimerWithTimeInterval_repeats_block(seconds, true, &block) };
        // Lets the system wake up for several timers at once.
        timer.setTolerance(seconds * 0.15);
        self.timer.replace(Some(timer));
    }

    fn stop_timer(&self) {
        if let Some(timer) = self.timer.take() {
            timer.invalidate();
        }
    }

    fn window_visible(&self) -> bool {
        let main = self.main.borrow();
        main.as_ref().is_some_and(|m| m.window.occlusionState().contains(NSWindowOcclusionState::Visible))
    }

    /// Takes one sample and redraws only what changed.
    fn tick(&self) {
        let details = self.flyout.borrow().is_some();
        let window = self.window_visible();
        {
            let mut m = self.model.borrow_mut();
            let c = &m.config.performance;
            let details = details || m.diagnostics.is_some();
            // With only the menu bar to look at, the slower half of the values is read every other time.
            let every = window || details || m.snapshot.is_none() || !self.reused.replace(!self.reused.get());
            let shows = |metric| window || details || every && c.shows(metric);
            let want = Wanted {
                per_core: details,
                gpu: shows(Metric::Gpu),
                disk: shows(Metric::Ssd),
                network: shows(Metric::Net),
                // The alert log names the busiest programs, so they are also needed while use is high.
                processes: details || self.spikes.borrow().is_high(),
            };
            let mut s = self.collector.borrow_mut().sample(want);
            if let (false, Some(last)) = (every, &m.snapshot) {
                s.gpu = last.gpu.clone();
                (s.disk_read_bps, s.disk_write_bps) = (last.disk_read_bps, last.disk_write_bps);
                (s.net_down_bps, s.net_up_bps) = (last.net_down_bps, last.net_up_bps);
            }
            m.history.add(s.point());
            let mut spikes = self.spikes.borrow_mut();
            if let Some(spike) = spikes.evaluate(s.timestamp, s.cpu, &s.top_cpu, &m.config.performance) {
                let args = [spike.peak_cpu_percent.into(), spike.duration_seconds.into()];
                notify::show("cpu-spike", m.t(K::PerfAlertTitle), &m.lang().tf(K::PerfAlertBodyFmt, &args));
                m.spikes = spikes.recent(5).cloned().collect();
            }
            if let Some(d) = &mut m.diagnostics {
                d.sample(process::own_usage(), self.latency.get(), s.gpu.percent, s.net_down_bps + s.net_up_bps);
                let sent = Instant::now();
                on_main(move || {
                    if let Some(app) = app() {
                        app.latency.set(sent.elapsed().as_secs_f64());
                    }
                });
            }
            m.snapshot = Some(s);
            m.system_dark =
                NSApplication::sharedApplication(self.mtm).effectiveAppearance().name().to_string().contains("Dark");
        }
        self.refresh_strip();
        if let Some((_, canvas)) = &*self.flyout.borrow() {
            canvas.redraw();
        }
        if let Some((_, canvas)) = &*self.diagnostics.borrow() {
            canvas.redraw();
        }
        if window && self.model.borrow().tab == Tab::Performance {
            if let Some(main) = &*self.main.borrow() {
                main.page.redraw();
            }
        }
    }

    fn refresh_strip(&self) {
        let key = strip::key(&self.model.borrow());
        if *self.strip_key.borrow() != key {
            self.strip_key.replace(key);
            if let Some(strip) = &*self.strip.borrow() {
                strip.redraw();
            }
        }
    }

    fn run(&self, action: Action) {
        let before = self.model.borrow().tab;
        if self.model.borrow_mut().apply(&action) {
            self.settings_changed(&action);
            if let Action::Tab(tab) = action {
                self.tab_changed(before, tab);
            }
            return;
        }
        match action {
            Action::ToggleFlyout => {
                let just_closed = self.flyout_closed.get().is_some_and(|t| t.elapsed() < Duration::from_millis(200));
                if self.flyout.borrow().is_some() {
                    self.close_flyout();
                } else if !just_closed {
                    self.open_flyout();
                }
            }
            Action::CloseFlyout => self.close_flyout(),
            Action::OpenMain => {
                self.close_flyout();
                self.open_main();
            }
            Action::Screenshot | Action::Record => {
                self.close_flyout();
                // Until the button and the panel are gone from the screen.
                on_main_after(Duration::from_millis(180), move || match app() {
                    Some(app) if action == Action::Record => app.toggle_recording(),
                    Some(app) => app.take_screenshot(),
                    None => {}
                });
            }
            Action::Disk(act) => self.disk(act),
            Action::Clean(act) => self.clean(act),
            Action::Startup(act) => self.startup(act),
            Action::ActivityMonitor => {
                let url = NSURL::fileURLWithPath(ns_string!("/System/Applications/Utilities/Activity Monitor.app"));
                NSWorkspace::sharedWorkspace().openURL(&url);
            }
            Action::ClearSpikes => {
                self.spikes.borrow_mut().clear();
                self.model.borrow_mut().spikes.clear();
                self.redraw_all();
            }
            Action::Diagnostics => self.toggle_diagnostics(),
            Action::ExportDiagnostics { json } => {
                let text = self.model.borrow().diagnostics.as_ref().map(|d| if json { d.json() } else { d.csv() });
                self.export("MinimalAD_Diagnostics", if json { "json" } else { "csv" }, &text.unwrap_or_default());
            }
            Action::ExportHistory => {
                let text = {
                    let m = self.model.borrow();
                    m.history.csv(m.range, time::now())
                };
                self.export("MinimalAD_Performance", "csv", &text);
            }
            Action::LoginItem(on) => {
                if let Err(e) = login::set_enabled(on) {
                    self.fail(K::LoginItemFailedFmt, &e);
                }
                self.model.borrow_mut().login_item = login::is_enabled();
                self.redraw_all();
            }
            Action::CheckUpdate => self.check_updates(),
            Action::OpenRelease => self.offer_update(),
            Action::CancelUpdate => self.cancel_update(),
            Action::PickColor(index) => self.pick_color(index),
            Action::RecordHotkey(slot) => {
                let mut m = self.model.borrow_mut();
                m.recording_hotkey = if m.recording_hotkey == Some(slot) { None } else { Some(slot) };
                m.hotkey_note = None;
                drop(m);
                self.redraw_all();
            }
            Action::SetHotkey(slot, key) => self.set_hotkey(slot, key),
            Action::ChooseFolder(folder) => self.choose_folder(folder),
            Action::AskPermission(p) => {
                p.request();
                // macOS asks only once, and not at all while it knows an older build of this app.
                self.later(move || {
                    if let Some(app) = app() {
                        app.explain_permission(p);
                    }
                });
            }
            Action::PermissionSettings(p) => p.open_settings(),
            Action::Quit => NSApplication::sharedApplication(self.mtm).terminate(None),
            _ => {}
        }
    }

    fn tab_changed(&self, from: Tab, to: Tab) {
        if from == Tab::Disk && to != Tab::Disk {
            self.disk_left();
        }
        self.tab_shown(to);
    }

    fn tab_shown(&self, tab: Tab) {
        match tab {
            Tab::Disk => self.disk_opened(),
            Tab::Cleanup => self.cleanup_opened(),
            Tab::Startup => self.startup_opened(),
            _ => {}
        }
        self.redraw_all();
    }

    pub(crate) fn redraw_page(&self) {
        if let Some(main) = &*self.main.borrow() {
            main.page.redraw();
        }
    }

    fn settings_changed(&self, action: &Action) {
        // These only change what a page shows; there is nothing to save.
        if !Model::is_transient(action) {
            if let Err(e) = self.store.save(&self.model.borrow().config) {
                self.fail(K::SettingsSaveFailedFmt, &e.to_string());
            }
            if matches!(action, Action::Enable(_) | Action::Interval(_) | Action::RestoreDefaults) {
                self.start_timer();
            }
            self.place_strip();
        }
        if matches!(action, Action::SetLang(_)) {
            self.build_main_menu();
        }
        self.redraw_all();
    }

    pub(crate) fn redraw_all(&self) {
        self.strip_key.borrow_mut().clear();
        self.refresh_strip();
        if let Some((_, canvas)) = &*self.flyout.borrow() {
            canvas.redraw();
        }
        self.layout_main();
        if let Some(main) = &*self.main.borrow() {
            main.sidebar.redraw();
            main.page.redraw();
        }
    }

    /// Puts the readings where the settings want them, and only rebuilds when the place changes.
    fn place_strip(&self) {
        let (enabled, placement, width) = {
            let m = self.model.borrow();
            let c = &m.config.performance;
            let width = strip::width(c, c.placement_mode == Placement::FloatingDocked);
            (c.enabled, c.placement_mode, width)
        };
        // The menu bar item always exists, because it is the way back into the app.
        let item = self
            .item
            .borrow_mut()
            .get_or_insert_with(|| NSStatusBar::systemStatusBar().statusItemWithLength(28.0))
            .clone();
        let Some(button) = item.button(self.mtm) else { return };
        let in_menu_bar = enabled && placement == Placement::MenuBar;
        let floating = enabled && placement == Placement::FloatingDocked;
        for view in button.subviews() {
            view.removeFromSuperview();
        }
        self.strip.replace(None);
        if let Some(panel) = self.floating.take() {
            panel.orderOut(None);
        }
        // Without readings in the menu bar an empty strip draws the app's symbol there.
        let length = if in_menu_bar { width } else { 28.0 };
        item.setLength(length);
        let height = button.bounds().size.height;
        if in_menu_bar {
            let canvas = Canvas::new(
                self.mtm,
                Rect::new(0.0, 0.0, length, height),
                Page::boxed(PageKind::Strip { floating: false }),
            );
            button.setImage(None);
            button.addSubview(&canvas);
            self.strip.replace(Some(canvas));
        } else {
            let symbol = ns_string!("waveform.path.ecg");
            let image =
                NSImage::imageWithSystemSymbolName_accessibilityDescription(symbol, Some(ns_string!("MinimalAD")));
            button.setImage(image.as_deref());
            // SAFETY: the delegate implements the selector and outlives the button.
            unsafe {
                button.setTarget(Some(&self.delegate));
                button.setAction(Some(sel!(pick:)));
            }
            let click = Canvas::new(self.mtm, Rect::new(0.0, 0.0, length, height), Box::new(IconClicks));
            button.addSubview(&click);
        }
        if floating {
            self.show_floating(width);
        }
        self.strip_key.borrow_mut().clear();
    }

    fn show_floating(&self, width: f64) {
        let size = NSSize::new(width, strip::FLOATING_HEIGHT);
        let screen = NSScreen::mainScreen(self.mtm).map(|s| s.visibleFrame()).unwrap_or_default();
        let c = self.model.borrow().config.performance.clone();
        let origin = match (c.floating_x, c.floating_y) {
            (Some(x), Some(y)) => NSPoint::new(x, y),
            _ => NSPoint::new(
                screen.origin.x + (screen.size.width - width) / 2.0,
                screen.origin.y + screen.size.height - size.height - 8.0,
            ),
        };
        let style = NSWindowStyleMask::Borderless | NSWindowStyleMask::NonactivatingPanel;
        let panel = NSPanel::initWithContentRect_styleMask_backing_defer(
            NSPanel::alloc(self.mtm),
            NSRect::new(origin, size),
            style,
            NSBackingStoreType::Buffered,
            false,
        );
        float(&panel);
        let canvas = Canvas::new(
            self.mtm,
            Rect::new(0.0, 0.0, size.width, size.height),
            Page::boxed(PageKind::Strip { floating: true }),
        );
        panel.setContentView(Some(&canvas));
        panel.orderFrontRegardless();
        self.strip.replace(Some(canvas));
        self.floating.replace(Some(panel));
    }

    fn save_position(&self) {
        let Some(origin) = self.floating.borrow().as_ref().map(|p| p.frame().origin) else { return };
        let mut m = self.model.borrow_mut();
        (m.config.performance.floating_x, m.config.performance.floating_y) = (Some(origin.x), Some(origin.y));
        if let Err(e) = self.store.save(&m.config) {
            eprintln!("MinimalAD: settings could not be saved: {e}");
        }
    }

    /// Frame of the strip or the menu bar item on the screen.
    fn anchor(&self) -> Option<NSRect> {
        if let Some(panel) = &*self.floating.borrow() {
            return Some(panel.frame());
        }
        let button = self.item.borrow().as_ref()?.button(self.mtm)?;
        Some(button.window()?.frame())
    }

    fn open_flyout(&self) {
        let (w, h) = flyout::SIZE;
        let (panel, canvas) = self.panel(NSRect::new(NSPoint::default(), NSSize::new(w, h)), PageKind::Flyout);
        panel.setDelegate(Some(ProtocolObject::from_ref(&*self.delegate)));
        let anchor = self.anchor().unwrap_or_default();
        let center = anchor.origin.x + anchor.size.width / 2.0;
        let screens = NSScreen::screens(self.mtm);
        let on = |s: &Retained<NSScreen>| {
            let f = s.frame();
            center >= f.origin.x && center < f.origin.x + f.size.width
        };
        let screen = screens.iter().find(on).or_else(|| NSScreen::mainScreen(self.mtm));
        let visible = screen.map(|s| s.visibleFrame()).unwrap_or_default();
        let right = visible.origin.x + visible.size.width - w - 8.0;
        let x = (center - w / 2.0).min(right).max(visible.origin.x + 8.0);
        let mut y = anchor.origin.y - h - 6.0;
        if y < visible.origin.y + 8.0 {
            y = (anchor.origin.y + anchor.size.height + 6.0).min(visible.origin.y + visible.size.height - h - 8.0);
        }
        panel.setFrameOrigin(NSPoint::new(x, y));
        self.flyout.replace(Some((panel.clone(), canvas.clone())));
        self.tick();
        panel.makeKeyAndOrderFront(None);
        panel.makeFirstResponder(Some(&canvas));
        let block = RcBlock::new(|_| {
            if let Some(app) = app() {
                if !app.model.borrow().pinned {
                    app.close_flyout();
                }
            }
        });
        let mask = NSEventMask::LeftMouseDown | NSEventMask::RightMouseDown;
        self.clicks.replace(NSEvent::addGlobalMonitorForEventsMatchingMask_handler(mask, &block));
    }

    /// The panel is freed, not hidden, so it costs no memory while closed.
    fn close_flyout(&self) {
        if let Some(monitor) = self.clicks.take() {
            // SAFETY: this is the object that adding the monitor returned, and it is removed once.
            unsafe { NSEvent::removeMonitor(&monitor) };
        }
        let Some((panel, _)) = self.flyout.take() else { return };
        self.flyout_closed.set(Some(Instant::now()));
        panel.setDelegate(None);
        panel.orderOut(None);
        self.tidy_soon();
    }

    fn open_main(&self) {
        let application = NSApplication::sharedApplication(self.mtm);
        application.setActivationPolicy(NSApplicationActivationPolicy::Regular);
        if self.main.borrow().is_none() {
            self.build_main_menu();
            self.main.replace(Some(self.build_main()));
            let tab = self.model.borrow().tab;
            self.tab_shown(tab);
        }
        if let Some(main) = &*self.main.borrow() {
            main.window.makeKeyAndOrderFront(None);
        }
        #[allow(deprecated)] // the replacement cannot bring an accessory app to the front
        application.activateIgnoringOtherApps(true);
    }

    fn build_main(&self) -> MainWindow {
        let mtm = self.mtm;
        let (w, h) = (960.0, 680.0);
        let style = NSWindowStyleMask::Titled
            | NSWindowStyleMask::Closable
            | NSWindowStyleMask::Miniaturizable
            | NSWindowStyleMask::Resizable
            | NSWindowStyleMask::FullSizeContentView;
        // SAFETY: the window is kept in a Retained, so it must not also free itself when it closes.
        let window = unsafe {
            let window = NSWindow::initWithContentRect_styleMask_backing_defer(
                NSWindow::alloc(mtm),
                NSRect::new(NSPoint::default(), NSSize::new(w, h)),
                style,
                NSBackingStoreType::Buffered,
                false,
            );
            window.setReleasedWhenClosed(false);
            window
        };
        scene::draw_in_srgb(&window);
        window.setTitle(ns_string!("MinimalAD"));
        window.setTitlebarAppearsTransparent(true);
        window.setTitleVisibility(NSWindowTitleVisibility::Hidden);
        window.setContentMinSize(NSSize::new(740.0, 580.0));
        window.center();
        window.setDelegate(Some(ProtocolObject::from_ref(&*self.delegate)));
        let sidebar = Canvas::new(mtm, Rect::default(), Page::boxed(PageKind::Sidebar));
        let page = Canvas::new(mtm, Rect::default(), Page::boxed(PageKind::Main));
        let scroll = NSScrollView::initWithFrame(NSScrollView::alloc(mtm), NSRect::default());
        let scroll_bar = ScrollBar::new(mtm, self.model.borrow().tokens());
        scroll.setVerticalScroller(Some(&scroll_bar));
        scroll.setHasVerticalScroller(true);
        scroll.setAutohidesScrollers(true);
        scroll.setScrollerStyle(NSScrollerStyle::Overlay);
        scroll.setAutomaticallyAdjustsContentInsets(false);
        scroll.setDocumentView(Some(&page));
        let content = NSView::initWithFrame(NSView::alloc(mtm), NSRect::default());
        content.addSubview(&scroll);
        content.addSubview(&sidebar);
        window.setContentView(Some(&content));
        window.makeFirstResponder(Some(&page));
        let search = NSSearchField::new(mtm);
        search.setSendsSearchStringImmediately(true);
        search.setHidden(true);
        let target = Target::new(
            mtm,
            || {},
            || {
                let Some(app) = app() else { return };
                let text = app.main.borrow().as_ref().map(|m| m.search.stringValue().to_string());
                app.search_disk(text.unwrap_or_default());
            },
        );
        // SAFETY: the target implements the selector and lives as long as the window.
        unsafe {
            search.setTarget(Some(&target));
            search.setAction(Some(sel!(fire:)));
        }
        page.addSubview(&search);
        MainWindow { search, _search_target: target, window, sidebar, page, scroll, scroll_bar }
    }

    fn layout_main(&self) {
        let main = self.main.borrow();
        let Some(main) = &*main else { return };
        let Some(content) = main.window.contentView() else { return };
        let size = content.bounds().size;
        let side = main_window::SIDEBAR;
        main.sidebar.setFrame(NSRect::new(NSPoint::default(), NSSize::new(side, size.height)));
        let width = size.width - side;
        main.scroll.setFrame(NSRect::new(NSPoint::new(side, 0.0), NSSize::new(width, size.height)));
        let mut height = 0.0;
        minimalad_ui::Bitmap::draw(1.0, 1.0, 1.0, |p| {
            let m = self.model.borrow();
            let mut ui = Ui::new(p, m.tokens(), Input::default(), Rect::default());
            height = main_window::page(&mut ui, &m, (width, 1.0));
        });
        main.page.setFrameSize(NSSize::new(width, height.max(size.height)));
        let on_disk = self.on_disk_page();
        main.search.setHidden(!on_disk);
        if on_disk {
            let m = self.model.borrow();
            main.search.setFrame(views::disk_page::search_rect(width).into());
            main.search.setPlaceholderString(Some(&NSString::from_str(m.t(K::DiskSearchPlaceholder))));
            let field = main.search.stringValue().to_string();
            // Emptied by the page, for example to show an item that the filter hides.
            if m.disk.query.is_empty() && !field.is_empty() {
                main.search.setStringValue(ns_string!(""));
            }
        }
        let tokens = self.model.borrow().tokens();
        main.scroll_bar.set_tokens(tokens);
        // It shows beside the page, under the scroll bar.
        let [r, g, b, a] = tokens.window.parts();
        main.scroll.setBackgroundColor(&NSColor::colorWithSRGBRed_green_blue_alpha(r, g, b, a));
        main.window.setAppearance(scene::appearance(tokens.dark).as_deref());
    }

    fn main_closed(&self) {
        // Called while the window is still closing, so it is freed right after that.
        on_main(|| {
            if let Some(app) = app() {
                app.main.replace(None);
                if app.on_disk_page() {
                    app.disk_left();
                }
                {
                    let m = &mut *app.model.borrow_mut();
                    m.clean.clear();
                    if !m.startup.busy {
                        (m.startup.report, m.startup.selected) = (None, None);
                    }
                }
                app.tidy_soon();
                let application = NSApplication::sharedApplication(app.mtm);
                application.setActivationPolicy(NSApplicationActivationPolicy::Accessory);
            }
        });
    }

    /// Frees what closed windows leave behind, once nothing is open.
    pub fn tidy_soon(&self) {
        on_main_after(Duration::from_millis(500), || {
            let Some(app) = app() else { return };
            if app.main.borrow().is_some() || app.flyout.borrow().is_some() {
                return;
            }
            minimalad_ui::clear_caches();
            // Any event makes AppKit release the objects of the last one, the closed windows among them.
            let event =
                NSEvent::otherEventWithType_location_modifierFlags_timestamp_windowNumber_context_subtype_data1_data2(
                    NSEventType::ApplicationDefined,
                    NSPoint::ZERO,
                    NSEventModifierFlags::empty(),
                    0.0,
                    0,
                    None,
                    0,
                    0,
                    0,
                );
            if let Some(event) = event {
                NSApplication::sharedApplication(app.mtm).postEvent_atStart(&event, false);
            }
            on_main_after(Duration::from_millis(500), return_free_memory);
        });
    }

    fn show_menu(&self) {
        let m = self.model.borrow();
        let c = &m.config.performance;
        let mode = |d, key| Some((m.t(key), c.display_mode == d, Action::Mode(d)));
        let place = |p, key| Some((m.t(key), c.placement_mode == p, Action::Place(p)));
        let plain = |key, action| Some((m.t(key), false, action));
        let mut entries = vec![
            plain(K::MenuScreenshot, Action::Screenshot),
            plain(if m.recording { K::MenuRecordStop } else { K::MenuRecord }, Action::Record),
            None,
            plain(K::MenuOpenDetail, Action::ToggleFlyout),
            plain(K::MenuOpenMainWindow, Action::OpenMain),
            None,
            mode(DisplayMode::Compact, K::MenuModeCompact),
            mode(DisplayMode::Standard, K::MenuModeStandard),
            mode(DisplayMode::Graph, K::MenuModeGraph),
            None,
            place(Placement::MenuBar, K::MenuPlaceMenuBar),
            place(Placement::FloatingDocked, K::MenuPlaceFloating),
            place(Placement::IconOnly, K::MenuPlaceIconOnly),
        ];
        if c.placement_mode == Placement::FloatingDocked {
            entries.push(plain(K::MenuResetPos, Action::ResetPosition));
        }
        entries.extend([
            None,
            plain(K::MenuActivityMonitor, Action::ActivityMonitor),
            None,
            plain(K::MenuQuit, Action::Quit),
        ]);
        let shown: Vec<_> = entries.iter().map(|e| e.as_ref().map(|(title, on, _)| (*title, *on))).collect();
        let actions: Vec<Action> = entries.into_iter().flatten().map(|e| e.2).collect();
        drop(m);
        if let Some(action) = self.popup(&shown).and_then(|i| actions.get(i).cloned()) {
            self.run(action);
        }
    }

    /// Shows a menu at the pointer until the user is done. Separators do not count for the result.
    fn popup(&self, entries: &[Option<(&str, bool)>]) -> Option<usize> {
        let menu = NSMenu::new(self.mtm);
        let mut count = 0;
        for entry in entries {
            let Some((title, on)) = entry else {
                menu.addItem(&NSMenuItem::separatorItem(self.mtm));
                continue;
            };
            // SAFETY: the delegate implements the selector with the item as its argument, and outlives the menu.
            let item = unsafe {
                let item = NSMenuItem::initWithTitle_action_keyEquivalent(
                    NSMenuItem::alloc(self.mtm),
                    &NSString::from_str(title),
                    Some(sel!(pick:)),
                    ns_string!(""),
                );
                item.setTarget(Some(&self.delegate));
                item
            };
            item.setTag(count);
            item.setState(if *on { NSControlStateValueOn } else { NSControlStateValueOff });
            count += 1;
            menu.addItem(&item);
        }
        self.chosen.set(None);
        self.open_menu.replace(Some(menu.clone()));
        // Tracking the menu runs a nested event loop, so nothing may be borrowed here.
        hotkey::while_menu_is_open(|| {
            menu.popUpMenuPositioningItem_atLocation_inView(None, NSEvent::mouseLocation(), None);
        });
        self.open_menu.replace(None);
        self.chosen.take()
    }

    pub(crate) fn choose(&self, titles: &[Option<&str>]) -> Option<usize> {
        let entries: Vec<_> = titles.iter().map(|t| t.map(|t| (t, false))).collect();
        self.popup(&entries)
    }

    pub(crate) fn menu_is_open(&self) -> bool {
        self.open_menu.borrow().is_some()
    }

    /// Closes what would lie above a screenshot. It is already in the picture.
    pub(crate) fn dismiss_menus(&self) {
        if let Some(menu) = &*self.open_menu.borrow() {
            menu.cancelTrackingWithoutAnimation();
        }
        if !self.model.borrow().pinned {
            self.close_flyout();
        }
    }

    /// Runs `work` on the next turn of the run loop, after the current event.
    pub(crate) fn later(&self, work: impl FnOnce() + 'static) {
        let work = Cell::new(Some(work));
        let block = RcBlock::new(move || {
            if let Some(work) = work.take() {
                work();
            }
        });
        let run_loop = objc2_foundation::NSRunLoop::mainRunLoop();
        // SAFETY: the block only runs once on this thread.
        unsafe { run_loop.performBlock(&block) };
        // Adding a block does not wake a sleeping loop.
        run_loop.getCFRunLoop().wake_up();
    }

    pub(crate) fn save_settings(&self) {
        let saved = self.store.save(&self.model.borrow().config);
        if let Err(e) = saved {
            self.fail(K::SettingsSaveFailedFmt, &e.to_string());
        }
    }

    /// Starts a second copy and quits, so that macOS applies a new permission.
    pub(crate) fn relaunch(&self) {
        let path = objc2_foundation::NSBundle::mainBundle().bundlePath().to_string();
        if std::process::Command::new("/usr/bin/open").args(["-n", &path]).spawn().is_ok() {
            self.run(Action::Quit);
        }
    }

    /// The menu bar of the app, which also makes the usual shortcuts work in text fields.
    fn build_main_menu(&self) {
        let m = self.model.borrow();
        let t = |k| NSString::from_str(m.t(k));
        let bar = NSMenu::new(self.mtm);
        let edit = [
            (K::EditUndo, sel!(undo:), "z"),
            (K::EditRedo, sel!(redo:), "Z"),
            (K::EditCut, sel!(cut:), "x"),
            (K::EditCopy, sel!(copy:), "c"),
            (K::EditPaste, sel!(paste:), "v"),
            (K::EditSelectAll, sel!(selectAll:), "a"),
        ];
        let window = [(K::WindowMinimize, sel!(performMiniaturize:), "m"), (K::WindowClose, sel!(performClose:), "w")];
        let app: [(K, objc2::runtime::Sel, &str); 1] = [(K::MenuQuit, sel!(terminate:), "q")];
        for (title, items) in [(K::AppTitle, &app[..]), (K::EditMenu, &edit[..]), (K::WindowMenu, &window[..])] {
            let menu = NSMenu::initWithTitle(NSMenu::alloc(self.mtm), &t(title));
            for (key, action, letter) in items {
                // SAFETY: standard actions that the responder chain or the application implements.
                unsafe {
                    menu.addItemWithTitle_action_keyEquivalent(&t(*key), Some(*action), &NSString::from_str(letter));
                }
            }
            let item = NSMenuItem::new(self.mtm);
            item.setSubmenu(Some(&menu));
            bar.addItem(&item);
        }
        NSApplication::sharedApplication(self.mtm).setMainMenu(Some(&bar));
    }
}

impl App {
    /// Tells what did not work. Success needs no words. The dialog waits until the current event is done.
    pub(crate) fn fail(&self, key: K, detail: &str) {
        let text = self.model.borrow().lang().tf(key, &[detail.into()]);
        self.fail_with(text);
    }

    pub(crate) fn fail_with(&self, text: String) {
        self.later(move || {
            if let Some(app) = app() {
                let close = app.model.borrow().t(K::ShotClose);
                dialog::ask(app.mtm, "MinimalAD", &text, &[close], false);
            }
        });
    }

    fn read_permissions(&self) {
        let mut m = self.model.borrow_mut();
        m.screen_allowed = Permission::ScreenRecording.is_granted();
        m.accessibility_allowed = Permission::Accessibility.is_granted();
        m.login_item = login::is_enabled();
        drop(m);
        // Permission may have been granted since the last time.
        hotkey::start_tap();
        if let Some(main) = &*self.main.borrow() {
            main.page.redraw();
        }
    }

    fn hotkey_pressed(&self, slot: u32) {
        match slot {
            s if s == Slot::Diagnostics as u32 => self.toggle_diagnostics(),
            s if s == Slot::Screenshot as u32 => self.take_screenshot(),
            s if s == Slot::Recording as u32 => self.toggle_recording(),
            s if s == recording::ESCAPE_SLOT => self.cancel_recording(),
            _ => {}
        }
    }

    /// Takes the next key press as the shortcut that the user is changing.
    fn key_for_hotkey(&self, code: u16) -> bool {
        const ESCAPE: u16 = 53;
        let Some(slot) = self.model.borrow().recording_hotkey else { return false };
        if code == ESCAPE {
            self.model.borrow_mut().recording_hotkey = None;
            self.redraw_all();
        } else {
            let flags = NSEvent::modifierFlags_class();
            self.set_hotkey(slot, Hotkey { key: u32::from(code), mods: hotkey::modifiers(flags) });
        }
        true
    }

    fn set_hotkey(&self, slot: Slot, key: Hotkey) {
        let mut m = self.model.borrow_mut();
        m.recording_hotkey = None;
        let other = if slot == Slot::Screenshot { Slot::Recording } else { Slot::Screenshot };
        let problem = if !key.is_allowed() {
            Some(K::ShotHotkeyNotAllowed)
        } else if key == m.hotkey(other) || key == m.hotkey(Slot::Diagnostics) {
            Some(K::HotkeysSame)
        } else if !hotkey::register(slot as u32, key) {
            hotkey::register(slot as u32, m.hotkey(slot));
            Some(if slot == Slot::Screenshot { K::ShotHotkeyInUse } else { K::RecordHotkeyInUse })
        } else {
            None
        };
        m.hotkey_note = problem.map(|p| (slot, p));
        if problem.is_none() {
            match slot {
                Slot::Screenshot => m.config.screenshot_hotkey = key,
                _ => m.config.recording_hotkey = key,
            }
        }
        let saved = self.store.save(&m.config);
        drop(m);
        if let Err(e) = saved {
            self.fail(K::SettingsSaveFailedFmt, &e.to_string());
        }
        self.redraw_all();
    }

    fn choose_folder(&self, folder: Folder) {
        let (title, start) = {
            let m = self.model.borrow();
            let (key, path) = match folder {
                Folder::Screenshots => (K::SaveFolderScreenshots, &m.config.screenshot_save_folder),
                Folder::Recordings => (K::SaveFolderRecordings, &m.config.recording_save_folder),
            };
            (m.t(key), save_folder::current(path.as_deref()))
        };
        let Some(path) = dialog::choose_folder(self.mtm, title, &start) else { return };
        let text = path.to_string_lossy().into_owned();
        if !save_folder::is_writable(&path) {
            return self.fail(K::SaveFolderNotWritableFmt, &text);
        }
        let mut m = self.model.borrow_mut();
        let stored = save_folder::for_storage(&text);
        match folder {
            Folder::Screenshots => m.config.screenshot_save_folder = stored,
            Folder::Recordings => m.config.recording_save_folder = stored,
        }
        let saved = self.store.save(&m.config);
        drop(m);
        if let Err(e) = saved {
            self.fail(K::SettingsSaveFailedFmt, &e.to_string());
        }
        self.redraw_all();
    }

    fn export(&self, name: &str, extension: &str, text: &str) {
        let title = self.model.borrow().t(K::PerfExportCsvTitle);
        let name = format!("{name}_{}.{extension}", time::local_stamp(time::now()));
        let Some(path) = dialog::save(self.mtm, title, &name, &save_folder::desktop(), &[extension]) else { return };
        if let Err(e) = minimalad_config::write_atomic(&path, text.as_bytes()) {
            self.fail(K::ExportFailedFmt, &e.to_string());
        }
    }

    fn pick_color(&self, index: usize) {
        self.color_index.set(index);
        let c = self.model.borrow().config.performance.clone();
        let hex = [c.color_low, c.color_medium, c.color_high, c.color_critical][index].clone();
        let panel = NSColorPanel::sharedColorPanel(self.mtm);
        let [r, g, b, _] = minimalad_ui::Color::parse(&hex).unwrap_or(minimalad_ui::Color::rgb(0)).parts();
        // Set first, so that choosing the current color is not reported as a change.
        // SAFETY: the delegate implements the selector and lives as long as the app.
        unsafe {
            panel.setTarget(None);
            panel.setColor(&NSColor::colorWithSRGBRed_green_blue_alpha(r, g, b, 1.0));
            panel.setTarget(Some(&self.delegate));
            panel.setAction(Some(sel!(colorChanged:)));
        }
        panel.setShowsAlpha(false);
        panel.makeKeyAndOrderFront(None);
    }

    /// Checks after `delay`, and then once per day while the setting is on.
    fn check_updates_later(&self, delay: Duration) {
        on_main_after(delay, || {
            let Some(app) = app() else { return };
            if app.model.borrow().config.auto_check_updates {
                app.check_updates();
                app.check_updates_later(Duration::from_secs(24 * 3600));
            }
        });
    }

    fn toggle_diagnostics(&self) {
        if let Some((panel, _)) = self.diagnostics.take() {
            panel.orderOut(None);
            self.model.borrow_mut().diagnostics = None;
            diagnostics::set_enabled(false);
            self.redraw_all();
            return;
        }
        diagnostics::set_enabled(true);
        self.model.borrow_mut().diagnostics = Some(Diagnostics::default());
        let (w, h) = views::diagnostics::SIZE;
        let screen = NSScreen::mainScreen(self.mtm).map(|s| s.visibleFrame()).unwrap_or_default();
        let origin = NSPoint::new(screen.origin.x + 20.0, screen.origin.y + screen.size.height - h - 20.0);
        let (panel, canvas) = self.panel(NSRect::new(origin, NSSize::new(w, h)), PageKind::Diagnostics);
        panel.orderFrontRegardless();
        self.diagnostics.replace(Some((panel, canvas)));
        self.tick();
        self.redraw_all();
    }

    /// A borderless panel that can take the keyboard without activating the app.
    fn panel(&self, frame: NSRect, kind: PageKind) -> (Retained<Panel>, Retained<Canvas>) {
        let panel = Panel::borderless(self.mtm, frame);
        let canvas = Canvas::new(self.mtm, Rect::new(0.0, 0.0, frame.size.width, frame.size.height), Page::boxed(kind));
        panel.setContentView(Some(&canvas));
        (panel, canvas)
    }
}

/// Clicks on the plain menu bar icon.
struct IconClicks;

impl Scene for IconClicks {
    fn draw(&self, _: &Painter, _: (f64, f64), _: Rect, _: Input) {}
    fn controls(&self) -> Vec<minimalad_ui::Control> {
        Vec::new()
    }
    fn activate(&self, _: usize) {}
    fn event(&self, event: Event) -> bool {
        let Some(app) = app() else { return false };
        match event {
            Event::Click => app.run(Action::ToggleFlyout),
            Event::RightClick => app.show_menu(),
            _ => return false,
        }
        true
    }
}

/// For integration tests that run the real app.
pub mod testing {
    use super::{app, Action, Model};

    /// Does what a click would do. Main thread only.
    pub fn drive(action: Action) {
        if let Some(app) = app() {
            app.run(action);
        }
    }

    /// The same for an action that asks something. It runs outside of the main queue, which goes on during the dialog.
    pub fn drive_dialog(action: Action) {
        if let Some(app) = app() {
            app.clone().later(move || app.run(action));
        }
    }

    pub fn look<R>(at: impl FnOnce(&Model) -> R) -> Option<R> {
        app().map(|a| at(&a.model.borrow()))
    }

    pub fn search(text: &str) {
        if let Some(app) = app() {
            app.search_disk(text.into());
        }
    }
}
