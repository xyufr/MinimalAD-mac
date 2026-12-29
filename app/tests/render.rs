//! Draws every page in every theme and language offscreen, with live values from this Mac.
//! Pictures go to `target/ui`. Also checks that controls do not overlap or leave the page.
use minimalad_app::{
    model::{Action, Model, Tab},
    views::{diagnostics, flyout, main_window, strip},
};
use minimalad_config::{AppConfig, DisplayMode, Metric, Theme};
use minimalad_core::Lang;
use minimalad_image_editor::encode;
use minimalad_platform_macos::telemetry::{Collector, Wanted};
use minimalad_ui::{Bitmap, Hit, Input, Rect, Ui};
use std::{path::PathBuf, time::Duration};

fn save(name: &str, b: &Bitmap) {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../target/ui");
    std::fs::create_dir_all(&dir).unwrap();
    let mut out = Vec::new();
    let mut rows = |y: usize, row: &mut [u32]| row.copy_from_slice(&b.pixels[y * b.width..(y + 1) * b.width]);
    encode::png(&mut out, b.width, b.height, 144.0, &mut rows).unwrap();
    std::fs::write(dir.join(format!("{name}.png")), out).unwrap();
}

fn check(name: &str, hits: &[Hit<Action>], size: (f64, f64)) {
    assert!(!hits.is_empty(), "{name}");
    for (i, a) in hits.iter().enumerate() {
        assert!(!a.label.is_empty(), "{name}: control {i} has no name for VoiceOver");
        let r = a.rect;
        assert!(r.x >= 0.0 && r.y >= 0.0 && r.right() <= size.0 && r.bottom() <= size.1, "{name}: {a:?} outside");
        for b in &hits[..i] {
            assert!(!a.rect.inset(0.5, 0.5).intersects(b.rect), "{name}: {a:?} over {b:?}");
        }
    }
}

fn model() -> Model {
    let mut m = Model::new(AppConfig::fresh());
    let mut c = Collector::new();
    m.cpu_brand = c.cpu_brand.clone();
    m.cores = c.cores;
    let all = Wanted { per_core: true, gpu: true, disk: true, network: true, processes: true };
    for _ in 0..25 {
        let s = c.sample(all);
        m.history.add(s.point());
        m.snapshot = Some(s);
        std::thread::sleep(Duration::from_millis(60));
    }
    m
}

/// A scan of this project, findings that only name made-up files, and the startup items of this Mac.
fn fill_tools(m: &mut Model) {
    use minimalad_cleaner::{Candidate, Category, Findings};
    use minimalad_disk::{scan, ScanOptions};
    use minimalad_platform_macos::{files, signature};
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").canonicalize().unwrap();
    let cancel = std::sync::atomic::AtomicBool::new(false);
    let options = ScanOptions { excludes: Default::default(), threads: 4, cancel: &cancel, progress: None };
    m.disk.volumes = files::volumes();
    m.disk.target = root.to_string_lossy().into_owned();
    m.disk.set_tree(scan(&root.to_string_lossy(), options).unwrap());
    let first = m.disk.rows[0].node;
    m.disk.apply(&minimalad_app::disk::Act::Expand(first));
    let inside = m.disk.rows[1].node;
    m.disk.apply(&minimalad_app::disk::Act::Select(inside));
    m.disk.apply(&minimalad_app::disk::Act::Mark(inside));
    m.disk.derive_now();
    for (i, c) in Category::ALL.into_iter().enumerate() {
        let n = i as u64 * 9;
        let item = |k: u64| Candidate {
            path: PathBuf::from(format!("/Users/someone/Library/Caches/example.{k}/data")).into(),
            files: 3,
            bytes: (60 - k) * 1_234_567,
            id: (1, k),
        };
        let candidates: Vec<_> = (0..n).map(item).collect();
        let bytes = candidates.iter().map(|c| c.bytes).sum();
        let found = Findings { candidates, files: n * 3, bytes, recent: 12, in_use: n, ..Default::default() };
        // As without Full Disk Access.
        let locked = Findings { denied: 1, locked: true, ..Default::default() };
        m.clean.found.insert(c, if c == Category::Trash { locked } else { found });
    }
    m.clean.open = Some(Category::Logs);
    let home = minimalad_config::home();
    let folders = minimalad_startup::default_folders(&home);
    let overrides = minimalad_app::startup_items::overrides();
    let report = minimalad_startup::read(&folders, &home, &overrides, signature::inspect);
    m.startup.selected = report
        .items
        .iter()
        .find(|i| i.access == minimalad_startup::Access::Admin)
        .or(report.items.first())
        .map(|i| i.plist.clone());
    m.startup.report = Some(report);
    (m.startup.hide_apple, m.startup.enabled_only) = (false, false);
}

#[test]
fn every_page_in_every_theme_and_language() {
    let mut m = model();
    m.config.performance.enabled_metrics = Metric::ALL.to_vec();
    fill_tools(&mut m);
    for theme in Theme::ALL {
        for lang in Lang::ALL {
            m.apply(&Action::SetTheme(Some(*theme)));
            m.apply(&Action::SetLang(lang));
            let name = format!("{theme:?}-{}", ["en", "zh", "fr"][lang as usize]).to_lowercase();
            let (w, h) = flyout::SIZE;
            let mut hits = Vec::new();
            let picture = Bitmap::draw(w, h, 2.0, |p| {
                let mut ui = Ui::new(p, m.flyout_tokens(), Input::default(), Rect::new(0.0, 0.0, w, h));
                flyout::draw(&mut ui, &m, (w, h));
                hits = ui.hits;
            });
            check("flyout", &hits, (w, h));
            save(&format!("flyout-{name}"), &picture);

            for (tab, width) in [Tab::Performance, Tab::Capture, Tab::Disk, Tab::Cleanup, Tab::Startup]
                .into_iter()
                .flat_map(|t| [(t, 740.0), (t, 960.0)])
            {
                m.apply(&Action::Tab(tab));
                let w = width - main_window::SIDEBAR;
                let mut height = 0.0;
                Bitmap::draw(1.0, 1.0, 1.0, |p| {
                    let mut ui = Ui::new(p, m.tokens(), Input::default(), Rect::default());
                    height = main_window::page(&mut ui, &m, (w, 1.0));
                });
                let (mut side, mut page) = (Vec::new(), Vec::new());
                let b = Bitmap::draw(w, height, 1.0, |p| {
                    let mut ui = Ui::new(p, m.tokens(), Input::default(), Rect::new(0.0, 0.0, w, height));
                    main_window::page(&mut ui, &m, (w, height));
                    page = ui.hits;
                });
                let s = Bitmap::draw(main_window::SIDEBAR, 580.0, 1.0, |p| {
                    let mut ui = Ui::new(p, m.tokens(), Input::default(), Rect::default());
                    main_window::sidebar(&mut ui, &m, (main_window::SIDEBAR, 580.0));
                    side = ui.hits;
                });
                check("page", &page, (w, height));
                check("sidebar", &side, (main_window::SIDEBAR, 580.0));
                save(&format!("{tab:?}-{name}-{width}"), &b);
                save(&format!("sidebar-{name}"), &s);
            }
        }
    }
    m.apply(&Action::Tab(Tab::Disk));
    for (name, view) in [("map", minimalad_app::disk::View::Map), ("files", minimalad_app::disk::View::Files)] {
        m.disk.apply(&minimalad_app::disk::Act::View(view));
        for (t, theme) in [("light", Theme::Light), ("dark", Theme::Dark)] {
            m.apply(&Action::SetTheme(Some(theme)));
            let start = std::time::Instant::now();
            let b = Bitmap::draw(1000.0, 680.0, 1.0, |p| {
                let mut ui = Ui::new(p, m.tokens(), Input::default(), Rect::default());
                main_window::page(&mut ui, &m, (1000.0, 680.0));
                check("disk", &ui.hits, (1000.0, 680.0));
            });
            println!("disk {name}: {:.1} ms", start.elapsed().as_secs_f64() * 1000.0);
            save(&format!("disk-{name}-{t}"), &b);
        }
    }
    let mut d = minimalad_monitor::diagnostics::Diagnostics::default();
    for _ in 0..8 {
        d.sample(minimalad_platform_macos::process::own_usage(), 0.0, None, 0.0);
        std::thread::sleep(Duration::from_millis(60));
    }
    m.diagnostics = Some(d);
    let (w, h) = diagnostics::SIZE;
    let picture = Bitmap::draw(w, h, 1.0, |p| {
        let mut ui = Ui::new(p, m.tokens(), Input::default(), Rect::default());
        diagnostics::draw(&mut ui, &m, (w, h));
        check("diagnostics", &ui.hits, (w, h));
    });
    save("diagnostics", &picture);
    let modes = DisplayMode::ALL;
    for &mode in modes {
        m.apply(&Action::Mode(mode));
        for dark in [false, true] {
            let w = strip::width(&m.config.performance, true);
            let b = Bitmap::draw(w, strip::FLOATING_HEIGHT, 2.0, |p| {
                strip::draw(p, &m, (w, strip::FLOATING_HEIGHT), dark, false, true);
            });
            save(&format!("strip-{mode:?}-{dark}").to_lowercase(), &b);
        }
    }
}

#[test]
fn disk_multiple_volumes() {
    use minimalad_platform_macos::files::Volume;

    let mut m = Model::new(AppConfig::fresh());
    m.apply(&Action::Tab(Tab::Disk));
    m.disk.volumes = vec![
        Volume { name: "Macintosh HD".into(), path: "/".into(), total: 494_384_795_648, available: 151_094_795_648 },
        Volume {
            name: "Data_HD".into(),
            path: "/Volumes/Data_HD".into(),
            total: 999_960_000_000,
            available: 842_960_000_000,
        },
        Volume {
            name: "Data_SSD".into(),
            path: "/Volumes/Data_SSD".into(),
            total: 999_860_000_000,
            available: 999_196_200_000,
        },
    ];
    for lang in Lang::ALL {
        let code = ["en", "zh", "fr"][lang as usize];
        m.apply(&Action::SetTheme(Some(Theme::Sunny)));
        m.apply(&Action::SetLang(lang));
        for width in [740.0, 960.0] {
            let w = width - main_window::SIDEBAR;
            let mut height = 0.0;
            Bitmap::draw(1.0, 1.0, 1.0, |p| {
                let mut ui = Ui::new(p, m.tokens(), Input::default(), Rect::default());
                height = main_window::page(&mut ui, &m, (w, 1.0));
            });
            let mut hits = Vec::new();
            let b = Bitmap::draw(w, height, 2.0, |p| {
                let mut ui = Ui::new(p, m.tokens(), Input::default(), Rect::new(0.0, 0.0, w, height));
                main_window::page(&mut ui, &m, (w, height));
                hits = ui.hits;
            });
            check(&format!("disk-volumes-{code}-{width}"), &hits, (w, height));
            save(&format!("disk-volumes-{code}-{width}"), &b);
        }
    }
}

#[test]
fn idle_cleanup_and_startup_pages() {
    let mut m = Model::new(AppConfig::fresh());
    m.apply(&Action::SetTheme(Some(Theme::Sunny)));
    for tab in [Tab::Cleanup, Tab::Startup] {
        m.apply(&Action::Tab(tab));
        for lang in Lang::ALL {
            let code = ["en", "zh", "fr"][lang as usize];
            m.apply(&Action::SetLang(lang));
            for width in [740.0, 960.0] {
                let w = width - main_window::SIDEBAR;
                let mut height = 0.0;
                Bitmap::draw(1.0, 1.0, 1.0, |p| {
                    let mut ui = Ui::new(p, m.tokens(), Input::default(), Rect::default());
                    height = main_window::page(&mut ui, &m, (w, 1.0));
                });
                let mut hits = Vec::new();
                let b = Bitmap::draw(w, height, 2.0, |p| {
                    let mut ui = Ui::new(p, m.tokens(), Input::default(), Rect::new(0.0, 0.0, w, height));
                    main_window::page(&mut ui, &m, (w, height));
                    hits = ui.hits;
                });
                check(&format!("idle-{tab:?}-{code}-{width}"), &hits, (w, height));
                save(&format!("idle-{tab:?}-{code}-{width}"), &b);
            }
        }
    }
}
