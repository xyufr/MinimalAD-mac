//! Runs the real app with its own settings folder, and works through its pages like a user.
//! Windows are made invisible, nothing is removed, and no system setting changes.
use minimalad_app::{
    cleaning, disk,
    model::{Action, Model, Tab},
    shell::{self, testing},
};
use minimalad_config::{AppConfig, ConfigStore, Placement};
use minimalad_core::{hotkey, Hotkey};
use minimalad_disk::Tree;
use minimalad_platform_macos::{on_main, process};
use objc2::MainThreadMarker;
use objc2_app_kit::NSApplication;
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

fn work() {
    wait("start", || main_thread(|| testing::look(|m| m.snapshot.is_some())).unwrap_or(false));
    settle();
    footprint("in the background");
    run(Action::OpenMain);
    settle();
    footprint("with the window");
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

    footprint("with the disk page");
    run(Action::Tab(Tab::Cleanup));
    wait("cleanup scan", || look(|m| m.clean.cancel.is_none() && m.clean.found.len() == 6));
    run(Action::Clean(cleaning::Act::Scan));
    run(Action::Clean(cleaning::Act::Stop));
    wait("stopped scan", || look(|m| m.clean.cancel.is_none()));

    footprint("with the cleanup page");
    run(Action::Tab(Tab::Startup));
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
