//! Runs the real app with its own settings folder, and works through its pages like a user.
//! Windows are made invisible, nothing is removed except files of its own, and no system setting changes.
use minimalad_app::{
    cleaning, disk,
    model::{Action, Model, Tab},
    shell::{self, testing},
    startup_items,
};
use minimalad_config::{AppConfig, ConfigStore, Placement};
use minimalad_core::{hotkey, Hotkey, Lang, K};
use minimalad_disk::Tree;
use minimalad_platform_macos::{on_main, process};
use minimalad_ui::{Canvas, ScrollBar};
use objc2::MainThreadMarker;
use objc2_app_kit::{NSApplication, NSButton, NSScrollView};
use objc2_foundation::NSPoint;
use std::{
    sync::mpsc,
    time::{Duration, Instant},
};

/// Runs `work` on the main thread and waits for it.
fn main_thread<R: Send + 'static>(work: impl FnOnce() -> R + Send + 'static) -> R {
    let (tx, rx) = mpsc::channel();
    on_main(move || {
        tx.send(work()).unwrap();
        let mtm = MainThreadMarker::new().unwrap();
        for w in NSApplication::sharedApplication(mtm).windows() {
            w.setAlphaValue(0.0);
            w.setIgnoresMouseEvents(true);
        }
    });
    rx.recv_timeout(Duration::from_secs(20)).expect("the main thread answers")
}

fn run(action: Action) {
    main_thread(move || testing::drive(action));
}

fn look<R: Send + 'static>(at: impl FnOnce(&Model) -> R + Send + 'static) -> R {
    main_thread(move || testing::look(at).expect("the app runs"))
}

fn wait(what: &str, mut done: impl FnMut() -> bool) {
    let start = Instant::now();
    while !done() {
        assert!(start.elapsed() < Duration::from_secs(60), "{what} takes too long");
        std::thread::sleep(Duration::from_millis(40));
    }
    println!("{what}: {:.0} ms", start.elapsed().as_secs_f64() * 1000.0);
}

fn footprint(when: &str) -> f64 {
    let mb = process::own_usage().footprint as f64 / 1048576.0;
    println!("  footprint {when}: {mb:.1} MB");
    // For finding out what the memory is used for.
    if std::env::var("MINIMALAD_INSPECT").is_ok_and(|w| when.contains(&w)) {
        let pid = std::process::id().to_string();
        let out = std::process::Command::new("/bin/sh")
            .args(["-c", &std::env::var("MINIMALAD_TOOL").unwrap(), &pid])
            .output()
            .unwrap();
        println!("{}", String::from_utf8_lossy(&out.stdout));
    }
    mb
}

fn settle() {
    std::thread::sleep(Duration::from_millis(900));
}

/// Waits for a dialog and presses the button with this text. In a question, Return must not delete.
fn answer(button: K, cancel: K) {
    let (button, cancel, action) =
        look(move |m| (m.t(button).to_string(), m.t(cancel).to_string(), m.t(K::DiskPermAction).to_string()));
    let start = Instant::now();
    loop {
        let (button, cancel, action) = (button.clone(), cancel.clone(), action.clone());
        let pressed = main_thread(move || {
            let mtm = MainThreadMarker::new().unwrap();
            let window = NSApplication::sharedApplication(mtm).modalWindow()?;
            let mut found = Vec::new();
            let mut views = vec![window.contentView()?];
            while let Some(v) = views.pop() {
                views.extend(v.subviews());
                found.extend(v.downcast::<NSButton>());
            }
            let find = |title: &str| found.iter().find(|b| b.title().to_string() == title).expect("the button");
            let key = |title: &str| find(title).keyEquivalent().to_string();
            assert!(["\r", "\u{1b}"].contains(&key(&cancel).as_str()), "Escape or Return cancels");
            if found.len() > 1 {
                assert_ne!(key(&action), "\r", "Return never deletes");
            }
            // SAFETY: the argument is optional.
            unsafe { find(&button).performClick(None) };
            Some(())
        });
        if pressed.is_some() {
            return;
        }
        assert!(start.elapsed() < Duration::from_secs(10), "no question");
        std::thread::sleep(Duration::from_millis(40));
    }
}

/// The bar of our own is in place and follows the page.
fn scroll_bar() {
    let at = |y: f64| {
        main_thread(move || {
            let mtm = MainThreadMarker::new().unwrap();
            let windows = NSApplication::sharedApplication(mtm).windows();
            let views = windows.iter().filter_map(|w| w.contentView()).flat_map(|v| v.subviews());
            let scroll = views.filter_map(|v| v.downcast::<NSScrollView>().ok()).next().expect("the page scrolls");
            let clip = scroll.contentView();
            let most = scroll.documentView().unwrap().frame().size.height - clip.bounds().size.height;
            assert!(most > 0.0, "the page is longer than the window");
            clip.scrollToPoint(NSPoint::new(0.0, y * most));
            scroll.reflectScrolledClipView(&clip);
            let bar = scroll.verticalScroller().unwrap().downcast::<ScrollBar>().expect("our own scroll bar");
            assert!(bar.knobProportion() < 1.0);
            bar.doubleValue()
        })
    };
    assert!((at(1.0) - 1.0).abs() < 0.01);
    assert!((at(0.5) - 0.5).abs() < 0.01);
    assert!(at(0.0) < 0.01);
}

/// Every icon of the disk page explains itself, in the language that is set, also after a redraw.
fn icon_texts() {
    let folder = look(|m| m.disk.rows[0].node);
    run(Action::Disk(disk::Act::Select(folder)));
    for language in [Lang::Zh, Lang::Fr, Lang::En] {
        run(Action::SetLang(language));
        settle();
        let expected = look(|m| {
            [K::DiskReveal, K::DiskCopyPath, K::DiskDeletePermanently, K::DiskMoveToTrash].map(|k| m.t(k).to_string())
        });
        let shown = main_thread(|| {
            let mtm = MainThreadMarker::new().unwrap();
            let windows = NSApplication::sharedApplication(mtm).windows();
            let views = windows.iter().filter_map(|w| w.contentView()).flat_map(|v| v.subviews());
            let scroll = views.filter_map(|v| v.downcast::<NSScrollView>().ok()).next().unwrap();
            let page = scroll.documentView().unwrap().downcast::<Canvas>().unwrap();
            let size = page.frame().size;
            let mut found = Vec::new();
            for y in (0..size.height as i32).step_by(6) {
                for x in (0..size.width as i32).step_by(6) {
                    found.extend(page.tip_at((f64::from(x), f64::from(y))));
                }
            }
            found
        });
        for text in expected {
            assert!(shown.contains(&text), "{text} is missing in {shown:?}");
        }
    }
}

/// Deletes a file and a folder that were made for this.
fn erase() {
    let root =
        std::env::temp_dir().canonicalize().unwrap().join(format!("minimalad-test-erase-{}", std::process::id()));
    std::fs::create_dir_all(root.join("folder/deep")).unwrap();
    std::fs::write(root.join("folder/deep/file"), "1").unwrap();
    std::fs::write(root.join("keep"), "2").unwrap();
    run(Action::Disk(disk::Act::Scan(Some(root.to_str().unwrap().into()))));
    let scanned = root.clone();
    wait("own folder", move || {
        let path = scanned.to_str().unwrap().to_string();
        look(move |m| m.disk.cancel.is_none() && m.disk.tree.as_ref().unwrap().read().unwrap().root_path == path)
    });
    let folder = look(|m| {
        let tree = m.disk.tree.as_ref().unwrap().read().unwrap();
        let found = tree.children(Tree::ROOT).find(|&c| tree.name(c) == "folder").unwrap();
        found
    });
    for (button, there) in [(K::ShotCancel, true), (K::DiskPermAction, false)] {
        main_thread(move || testing::drive_dialog(Action::Disk(disk::Act::Erase(Some(folder)))));
        answer(button, K::ShotCancel);
        settle();
        wait("removal", || look(|m| !m.disk.removing));
        assert_eq!(root.join("folder").exists(), there);
    }
    assert!(look(move |m| m.disk.tree.as_ref().unwrap().read().unwrap().node(folder).is_none()), "gone from the page");
    assert!(root.join("keep").exists());

    // What fails says so in a dialog.
    run(Action::Startup(startup_items::Act::Reveal(root.join("missing"))));
    answer(K::ShotClose, K::ShotClose);
    settle();
    assert!(main_thread(|| NSApplication::sharedApplication(MainThreadMarker::new().unwrap()).modalWindow().is_none()));
}

fn work() {
    wait("start", || main_thread(|| testing::look(|m| m.snapshot.is_some())).unwrap_or(false));
    settle();
    footprint("in the background");
    run(Action::OpenMain);
    settle();
    footprint("with the window");
    scroll_bar();
    for tab in [Tab::Capture, Tab::Performance] {
        run(Action::Tab(tab));
        settle();
    }

    run(Action::Tab(Tab::Disk));
    assert!(look(|m| !m.disk.volumes.is_empty() && m.disk.tree.is_none()), "nothing is scanned unasked");
    let project = concat!(env!("CARGO_MANIFEST_DIR"), "/../crates");
    run(Action::Disk(disk::Act::Scan(Some(project.into()))));
    wait("disk scan", || look(|m| m.disk.tree.is_some() && m.disk.cancel.is_none()));
    wait("file types", || look(|m| m.disk.types.iter().any(|t| t.ext == ".rs")));
    run(Action::Disk(disk::Act::Type(Some(".rs".into()))));
    wait("large files", || {
        look(|m| {
            let tree = m.disk.tree.as_ref().unwrap().read().unwrap();
            !m.disk.files.is_empty() && m.disk.files.iter().all(|&i| tree.name(i).ends_with(".rs"))
        })
    });
    let file = look(|m| m.disk.files[0]);
    run(Action::Disk(disk::Act::Locate(file)));
    assert!(look(move |m| m.disk.rows.iter().any(|r| r.node == file)));
    main_thread(|| testing::search("no such name"));
    assert!(look(|m| m.disk.rows.is_empty()));
    main_thread(|| testing::search(""));
    run(Action::Disk(disk::Act::View(disk::View::Map)));
    let folder = look(|m| m.disk.rows[0].node);
    run(Action::Disk(disk::Act::RescanFolder(folder)));
    wait("folder scan", || look(|m| m.disk.cancel.is_none()));
    let totals = look(|m| {
        let tree = m.disk.tree.as_ref().unwrap().read().unwrap();
        (tree.node(Tree::ROOT).unwrap().files, tree.children(Tree::ROOT).count())
    });
    assert!(totals.0 > 30 && totals.1 > 10, "{totals:?}");
    settle();

    icon_texts();
    footprint("with the disk page");
    erase();
    run(Action::Tab(Tab::Cleanup));
    assert!(look(|m| m.clean.cancel.is_none() && m.clean.found.is_empty()), "cleanup is not scanned unasked");
    run(Action::Clean(cleaning::Act::Scan));
    wait("cleanup scan", || look(|m| m.clean.cancel.is_none() && m.clean.found.len() == 6));
    run(Action::Clean(cleaning::Act::Scan));
    run(Action::Clean(cleaning::Act::Stop));
    wait("stopped scan", || look(|m| m.clean.cancel.is_none()));

    footprint("with the cleanup page");
    run(Action::Tab(Tab::Startup));
    assert!(look(|m| !m.startup.busy && m.startup.report.is_none()), "startup is not scanned unasked");
    run(Action::Startup(startup_items::Act::Refresh));
    wait("startup items", || look(|m| m.startup.report.is_some() && !m.startup.busy));
    settle();

    footprint("with the startup page");
    run(Action::ToggleFlyout);
    settle();
    footprint("with the flyout");
    run(Action::CloseFlyout);
    run(Action::Diagnostics);
    settle();
    assert!(look(|m| m.diagnostics.is_some()));
    run(Action::Diagnostics);
    main_thread(|| {
        let mtm = MainThreadMarker::new().unwrap();
        for w in NSApplication::sharedApplication(mtm).windows() {
            if w.styleMask().contains(objc2_app_kit::NSWindowStyleMask::Closable) {
                w.close();
            }
        }
    });
    std::thread::sleep(Duration::from_millis(3000));
    footprint("after closing the window");
    println!("native shell: ok");
    std::process::exit(0);
}

fn main() {
    // The app itself reads the arguments, and opens its window at once without this one.
    if !std::env::args().any(|a| a == "--minimized") {
        let me = std::env::current_exe().unwrap();
        let status = std::process::Command::new(me).arg("--minimized").status().unwrap();
        std::process::exit(status.code().unwrap_or(1));
    }
    let dir = std::env::temp_dir().join(format!("minimalad-test-shell-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let mut config = AppConfig::fresh();
    config.auto_check_updates = false;
    config.performance.placement_mode = Placement::IconOnly;
    // Other keys than a copy that the user runs.
    let mods = hotkey::CMD | hotkey::OPTION | hotkey::CONTROL | hotkey::SHIFT;
    (config.screenshot_hotkey, config.recording_hotkey) = (Hotkey { key: 122, mods }, Hotkey { key: 120, mods });
    ConfigStore::at(&dir).save(&config).unwrap();
    std::env::set_var("MINIMALAD_CONFIG_DIR", &dir);
    std::panic::set_hook(Box::new(|info| {
        eprintln!("native shell: {info}");
        std::process::exit(1);
    }));
    std::thread::spawn(work);
    shell::run();
}
