//! Shows recognized text, which can be edited and copied.
use crate::{
    scene::{self, Closures, Target},
    shell::App,
};
use minimalad_core::K;
use minimalad_monitor::diagnostics::{self, Task};
use minimalad_platform_macos::{dialog, ocr, on_main, picture::Picture};
use minimalad_ui::{theme, Button, Canvas, Event, Rect, Tone, Ui};
use objc2::{rc::Retained, sel, MainThreadOnly};
use objc2_app_kit::*;
use objc2_foundation::NSString;
use std::{
    cell::{Cell, RefCell},
    rc::Rc,
    sync::Arc,
};

#[derive(Clone, Copy)]
enum Act {
    Copy,
    Close,
}

struct Window {
    id: u64,
    window: Retained<NSWindow>,
    canvas: Retained<Canvas>,
    text: Retained<NSTextView>,
    popup: Retained<NSPopUpButton>,
    _target: Retained<Target>,
    picture: Picture,
    tags: RefCell<Vec<String>>,
    status: RefCell<String>,
    copied: Cell<bool>,
    cancel: RefCell<Arc<ocr::Cancel>>,
}

thread_local! {
    static WINDOWS: RefCell<Vec<Rc<Window>>> = const { RefCell::new(Vec::new()) };
    static NEXT: Cell<u64> = const { Cell::new(0) };
}

fn find(id: u64) -> Option<Rc<Window>> {
    WINDOWS.with_borrow(|w| w.iter().find(|w| w.id == id).cloned())
}

pub fn show(app: &App, picture: Picture) {
    let mtm = app.mtm;
    let id = NEXT.replace(NEXT.get() + 1);
    let target = Target::new(
        mtm,
        move || {
            let gone = find(id);
            WINDOWS.with_borrow_mut(|w| w.retain(|w| w.id != id));
            if let (Some(w), Some(app)) = (gone, crate::shell::app()) {
                w.cancel.borrow().cancel();
                app.later(move || drop(w));
            }
        },
        move || {
            if let Some(w) = find(id) {
                language_chosen(&w);
            }
        },
    );
    let scene = Closures::boxed(
        None,
        move |ui, size, _| draw(ui, size, id),
        move |act| {
            let Some(w) = find(id) else { return };
            match act {
                Act::Copy => {
                    w.copied.set(dialog::copy_text(&w.text.string().to_string()));
                }
                Act::Close => w.window.close(),
            }
        },
        move |event| {
            let closes = matches!(event, Event::Key { code: 53, .. });
            if let Some(w) = find(id).filter(|_| closes) {
                w.window.close();
            }
            closes
        },
    );
    let title = app.model.borrow().t(K::ShotOcrTitle);
    let (w, h) = (520.0, 390.0);
    let (window, canvas) = scene::window(mtm, title, (w, h), (440.0, 300.0), scene, &target);
    window.setLevel(NSFloatingWindowLevel);

    let popup = NSPopUpButton::initWithFrame_pullsDown(
        NSPopUpButton::alloc(mtm),
        Rect::new(w - 224.0, 12.0, 210.0, 26.0).into(),
        false,
    );
    popup.setAutoresizingMask(NSAutoresizingMaskOptions::ViewMinXMargin);
    popup.addItemWithTitle(&NSString::from_str(app.model.borrow().t(K::ShotOcrLangAuto)));
    // SAFETY: the target implements the selector and lives as long as this window.
    unsafe {
        popup.setTarget(Some(&target));
        popup.setAction(Some(sel!(fire:)));
    }
    let scroll = NSTextView::scrollableTextView(mtm);
    scroll.setFrame(Rect::new(14.0, 46.0, w - 28.0, h - 104.0).into());
    scroll.setAutoresizingMask(
        NSAutoresizingMaskOptions::ViewWidthSizable | NSAutoresizingMaskOptions::ViewHeightSizable,
    );
    scroll.setBorderType(NSBorderType::LineBorder);
    let text = scroll.documentView().and_then(|v| v.downcast::<NSTextView>().ok()).expect("a text view");
    text.setRichText(false);
    text.setAllowsUndo(true);
    text.setFont(Some(&NSFont::systemFontOfSize(13.0)));
    text.setTextContainerInset(objc2_foundation::NSSize::new(6.0, 8.0));
    canvas.addSubview(&popup);
    canvas.addSubview(&scroll);

    let w = Rc::new(Window {
        id,
        window: window.clone(),
        canvas,
        text: text.clone(),
        popup,
        _target: target,
        picture,
        tags: RefCell::new(vec![ocr::AUTO.into()]),
        status: RefCell::default(),
        copied: Cell::default(),
        cancel: RefCell::default(),
    });
    WINDOWS.with_borrow_mut(|all| all.push(w.clone()));
    window.makeFirstResponder(Some(&text));
    scene::bring_forward(mtm, &window);
    let saved = app.model.borrow().config.ocr_language.clone().unwrap_or_else(|| ocr::AUTO.into());
    recognize(&w, saved.clone());
    // Asking for the languages loads the models, so it does not hold up the window.
    std::thread::spawn(move || {
        let languages = ocr::languages();
        on_main(move || {
            let Some(w) = find(id) else { return };
            for (tag, name) in languages {
                w.popup.addItemWithTitle(&NSString::from_str(&name));
                w.tags.borrow_mut().push(tag);
            }
            let index = w.tags.borrow().iter().position(|t| *t == saved).unwrap_or(0);
            w.popup.selectItemAtIndex(index as isize);
        });
    });
}

fn draw(ui: &mut Ui<Act>, (w, h): (f64, f64), id: u64) {
    let Some(app) = crate::shell::app() else { return };
    let m = app.model.borrow();
    let t = ui.t;
    ui.p.rect(Rect::new(0.0, 0.0, w, h), t.window);
    let Some(window) = find(id) else { return };
    let status = window.status.borrow();
    ui.p.text(&status, Rect::new(16.0, 12.0, w - 250.0, 26.0), theme::caption(), t.text2, 0.0);
    let mut foot = Rect::new(14.0, h - 44.0, w - 28.0, 28.0);
    let copy = Button {
        text: m.t(K::ShotOcrCopyAll),
        symbol: Some("doc.on.doc"),
        tone: Tone::Primary,
        disabled: window.text.string().is_empty(),
        ..Default::default()
    };
    let width = ui.button_width(&copy);
    ui.button(foot.take_right(width), copy, Act::Copy);
    foot.take_right(8.0);
    let close = Button { text: m.t(K::ShotClose), ..Default::default() };
    let width = ui.button_width(&close);
    ui.button(foot.take_right(width), close, Act::Close);
    if window.copied.get() {
        ui.p.text(m.t(K::ShotColorCopied), foot, theme::strong(), t.accent, 0.0);
    }
}

fn language_chosen(w: &Rc<Window>) {
    let index = w.popup.indexOfSelectedItem().max(0) as usize;
    let Some(tag) = w.tags.borrow().get(index).cloned() else { return };
    if let Some(app) = crate::shell::app() {
        app.model.borrow_mut().config.ocr_language = Some(tag.clone());
        app.save_settings();
    }
    recognize(w, tag);
}

fn recognize(w: &Rc<Window>, language: String) {
    let cancel = Arc::new(ocr::Cancel::default());
    w.cancel.replace(cancel.clone()).cancel();
    say(w, K::ShotOcrRunning, None);
    let (id, picture) = (w.id, w.picture.clone());
    std::thread::spawn(move || {
        let result = diagnostics::timed(Task::Ocr, || ocr::recognize(&picture, &language, &cancel));
        // Nothing comes back from a canceled run; a newer one or nobody is waiting.
        let Some(result) = result else { return };
        on_main(move || {
            let Some(w) = find(id) else { return };
            match result {
                Ok(text) => {
                    w.text.setString(&NSString::from_str(&text));
                    if text.is_empty() {
                        say(&w, K::ShotOcrEmpty, None);
                    } else {
                        w.status.borrow_mut().clear();
                        w.canvas.redraw();
                    }
                }
                Err(e) => say(&w, K::ShotOcrFailedFmt, Some(&e)),
            }
        });
    });
}

fn say(w: &Window, key: K, detail: Option<&str>) {
    let Some(app) = crate::shell::app() else { return };
    let lang = app.model.borrow().lang();
    let text = detail.map_or_else(|| lang.t(key).into(), |d| lang.tf(key, &[d.into()]));
    w.status.replace(text);
    w.copied.set(false);
    w.canvas.redraw();
}
