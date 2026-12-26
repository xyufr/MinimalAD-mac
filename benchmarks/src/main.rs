//! The same scenarios as `swift-baseline`, for the Rust version. Every scenario runs in its own process, so that the
//! peak memory belongs to it alone.
use minimalad_capture::{Step, Stitcher};
use minimalad_config::MouseEffect;
use minimalad_core::PixelRect;
use minimalad_disk::{default_excludes, scan, ScanOptions, Tree};
use minimalad_platform_macos::{
    capture::{self, Screen},
    ocr,
    picture::Picture,
    process,
    record::{Job, Recorder},
};
use objc2::{rc::Retained, MainThreadMarker, MainThreadOnly};
use objc2_app_kit::*;
use objc2_foundation::{ns_string, NSDate, NSNumber, NSPoint, NSRect, NSRunLoop, NSSize};
use rayon::prelude::*;
use std::{
    path::Path,
    sync::atomic::AtomicBool,
    time::{Duration, Instant},
};

fn ms(start: Instant) -> f64 {
    start.elapsed().as_secs_f64() * 1000.0
}

fn peak() -> f64 {
    process::own_usage().peak_footprint as f64 / 1_048_576.0
}

/// `folders` folders with 100 empty files each, 100 folders per level.
fn make_tree(root: &str, files: usize) {
    (0..files / 100).into_par_iter().for_each(|i| {
        let dir = Path::new(root).join(format!("group-{}/folder-{i}", i / 100));
        std::fs::create_dir_all(&dir).unwrap();
        for k in 0..100 {
            std::fs::File::create(dir.join(format!("file-{k}.{}", ["txt", "jpg", "rs", "bin"][k % 4]))).unwrap();
        }
    });
}

fn disk(path: &str) {
    let cancel = AtomicBool::new(false);
    let start = Instant::now();
    let tree =
        scan(path, ScanOptions { excludes: default_excludes(path), threads: 6, cancel: &cancel, progress: None })
            .unwrap();
    let time = ms(start);
    println!("disk: {} files in {time:.0} ms, peak {:.1} MB", tree.node(Tree::ROOT).unwrap().files, peak());
}

/// A page of text-like blocks. The same formula is in `swift-baseline`.
fn page(width: usize, rows: usize, top: usize) -> Vec<u32> {
    let mut out = vec![u32::MAX; width * rows];
    for (y, row) in out.chunks_exact_mut(width).enumerate() {
        let line = top + y;
        if line % 24 >= 14 {
            continue;
        }
        for (x, p) in row.iter_mut().enumerate().take(width - 40).skip(40) {
            let mut h = (x as u32 / 3).wrapping_mul(0x9E37_79B1) ^ (line as u32 / 3).wrapping_mul(0x85EB_CA77);
            h ^= h >> 15;
            h = h.wrapping_mul(0xC2B2_AE3D);
            h ^= h >> 13;
            if h & 3 == 0 {
                *p = 0xFF20_2020;
            }
        }
    }
    out
}

fn stitch(width: usize, height: usize, total: usize) {
    let mut s = Stitcher::new(width, height, &page(width, height, 0));
    let step = height / 2;
    let (mut top, mut time) = (step, 0.0);
    while top + height <= total {
        let frame = page(width, height, top);
        let start = Instant::now();
        let result = s.add(&frame, step, 1.0);
        time += ms(start);
        assert_eq!(result, Step::Added, "at {top}");
        top += step;
    }
    let per_frame = time / (top / step - 1) as f64;
    println!("stitch: {width} x {}, {time:.0} ms, {per_frame:.1} ms per frame, peak {:.1} MB", s.height, peak());
}

fn screen(s: &NSScreen) -> Screen {
    let id = s.deviceDescription().objectForKey(ns_string!("NSScreenNumber")).unwrap();
    let (id, size) = (id.downcast_ref::<NSNumber>().unwrap().as_u32(), s.frame().size);
    Screen { id, width: size.width, height: size.height, scale: s.backingScaleFactor() }
}

fn shot(mtm: MainThreadMarker) {
    let screens: Vec<Screen> = NSScreen::screens(mtm).iter().map(|s| screen(&s)).collect();
    let mut times = Vec::new();
    for _ in 0..12 {
        let start = Instant::now();
        assert!(!capture::all(&screens).expect("permission for screen recording").is_empty());
        times.push(ms(start));
    }
    let first = times.remove(0);
    times.sort_by(f64::total_cmp);
    let (median, slowest) = (times[times.len() / 2], times[times.len() - 1]);
    println!("shot: first {first:.0} ms, then median {median:.0} ms, slowest {slowest:.0} ms, peak {:.0} MB", peak());
}

fn cpu() -> f64 {
    // SAFETY: `t` is a valid place for the result.
    unsafe {
        let mut t: libc::rusage = std::mem::zeroed();
        libc::getrusage(libc::RUSAGE_SELF, &mut t);
        let s = |v: libc::timeval| v.tv_sec as f64 + f64::from(v.tv_usec) / 1e6;
        s(t.ru_utime) + s(t.ru_stime)
    }
}

fn spin(seconds: f64) {
    NSRunLoop::currentRunLoop().runUntilDate(&NSDate::dateWithTimeIntervalSinceNow(seconds));
}

fn record(mtm: MainThreadMarker, path: &str, seconds: f64, width: i32, height: i32) {
    NSApplication::sharedApplication(mtm).setActivationPolicy(NSApplicationActivationPolicy::Accessory);
    let main = screen(&NSScreen::mainScreen(mtm).unwrap());
    let area = PixelRect::new(0, (main.height * main.scale) as i32 - height, width, height);
    let job = Job { screen: main, area, hidden: Vec::new(), path: path.into(), effect: MouseEffect::Colors };
    let r = Recorder::start(job, |result| assert!(result.is_ok(), "{result:?}"));
    spin(1.5); // starting up does not count
    let before = cpu();
    spin(seconds);
    let share = (cpu() - before) / seconds * 100.0;
    r.stop();
    assert!(r.wait(Duration::from_secs(10)));
    println!("record: {width} x {height}, CPU {share:.1}% of one core, peak {:.0} MB", peak());
}

/// Something that moves, in the lower left corner of the screen, for the recorders to look at.
fn stage(mtm: MainThreadMarker, seconds: f64, width: f64, height: f64) {
    NSApplication::sharedApplication(mtm).setActivationPolicy(NSApplicationActivationPolicy::Accessory);
    let corner = NSScreen::mainScreen(mtm).unwrap().frame().origin;
    let window = |frame: NSRect, color: &NSColor| -> Retained<NSWindow> {
        // SAFETY: the window is kept in a Retained, so it must not also free itself.
        let w = unsafe {
            let w = NSWindow::initWithContentRect_styleMask_backing_defer(
                NSWindow::alloc(mtm),
                frame,
                NSWindowStyleMask::Borderless,
                NSBackingStoreType::Buffered,
                false,
            );
            w.setReleasedWhenClosed(false);
            w
        };
        w.setBackgroundColor(Some(color));
        w.setLevel(NSFloatingWindowLevel);
        w.setIgnoresMouseEvents(true);
        w.orderFrontRegardless();
        w
    };
    let _back = window(NSRect::new(corner, NSSize::new(width, height)), &NSColor::darkGrayColor());
    let at = |x: f64| NSRect::new(NSPoint::new(corner.x + x, corner.y + 40.0), NSSize::new(160.0, 160.0));
    let front = window(at(0.0), &NSColor::whiteColor());
    let start = Instant::now();
    while start.elapsed().as_secs_f64() < seconds {
        front.setFrame_display(at((start.elapsed().as_secs_f64() * 300.0) % (width - 160.0)), true);
        spin(1.0 / 60.0);
    }
}

/// Reads the text in a picture file.
fn read_text(path: &str) {
    let data = objc2_foundation::NSData::with_bytes(&std::fs::read(path).unwrap());
    let rep = NSBitmapImageRep::imageRepWithData(&data).expect("a picture");
    let (w, h, bytes) = (rep.pixelsWide() as usize, rep.pixelsHigh() as usize, rep.bitsPerPixel() as usize / 8);
    assert!(rep.bitsPerSample() == 8 && bytes >= 3, "only 8-bit color pictures");
    // SAFETY: the representation owns `bytesPerRow` bytes for each of its rows and outlives the slice.
    let raw = unsafe { std::slice::from_raw_parts(rep.bitmapData(), rep.bytesPerRow() as usize * h) };
    let pixels = raw
        .chunks_exact(rep.bytesPerRow() as usize)
        .flat_map(|row| row[..w * bytes].chunks_exact(bytes))
        .map(|p| u32::from_be_bytes([255, p[0], p[1], p[2]]))
        .collect();
    let picture = Picture::new(w, h, pixels);
    let mut letters = 0;
    let mut times: Vec<f64> = (0..6)
        .map(|_| {
            let start = Instant::now();
            letters = ocr::recognize(&picture, ocr::AUTO, &ocr::Cancel::default()).unwrap().unwrap().chars().count();
            ms(start)
        })
        .collect();
    let first = times.remove(0);
    times.sort_by(f64::total_cmp);
    println!(
        "ocr: {w} x {h}, {letters} characters, first {first:.0} ms, then median {:.0} ms, peak {:.0} MB",
        times[2],
        peak()
    );
}

/// Time from starting a program until macOS says that it has finished launching, and what it used by then.
/// Works for any app, so both versions are measured in the same way.
fn launch(program: &str, runs: usize) {
    let mut times = Vec::new();
    for _ in 0..runs {
        let start = Instant::now();
        let mut child = std::process::Command::new(program)
            .arg("--minimized")
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        loop {
            // The properties of a running app only change while the run loop runs.
            spin(0.001);
            let app = NSRunningApplication::runningApplicationWithProcessIdentifier(child.id() as i32);
            if app.is_some_and(|a| a.isFinishedLaunching()) {
                break;
            }
            assert!(start.elapsed().as_secs() < 20, "does not finish launching");
        }
        times.push(ms(start));
        spin(0.7);
        child.kill().unwrap();
        child.wait().unwrap();
        spin(0.3);
    }
    let first = times[0];
    times.sort_by(f64::total_cmp);
    println!("launch: first {first:.0} ms, median {:.0} ms, slowest {:.0} ms", times[runs / 2], times[runs - 1]);
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let n = |s: &str| s.parse::<usize>().expect("a number");
    let mtm = MainThreadMarker::new().unwrap();
    match args[..] {
        ["make-tree", root, files] => make_tree(root, n(files)),
        ["disk", path] => disk(path),
        ["stitch", w, h, rows] => stitch(n(w), n(h), n(rows)),
        ["shot"] => shot(mtm),
        ["ocr", picture] => read_text(picture),
        ["launch", program, runs] => launch(program, n(runs)),
        ["record", path, s, w, h] => record(mtm, path, n(s) as f64, n(w) as i32, n(h) as i32),
        ["stage", s, w, h] => stage(mtm, n(s) as f64, n(w) as f64, n(h) as f64),
        _ => println!(
            "minimalad-bench disk <folder> | stitch <w> <h> <rows> | shot | ocr <picture> | record <mp4> <s> <w> <h> | launch <program> <runs>\n\
             helpers: make-tree <folder> <files> | stage <s> <w> <h>"
        ),
    }
}
