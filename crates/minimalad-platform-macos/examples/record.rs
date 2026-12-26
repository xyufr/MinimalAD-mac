//! Records a small animated window of its own for a few seconds and prints what the recorder used.
//! Usage: record <file.mp4> [seconds] [width] [height] [still]
use minimalad_config::MouseEffect;
use minimalad_core::PixelRect;
use minimalad_platform_macos::{
    capture::Screen,
    process,
    record::{Job, Recorder},
};
use objc2::{MainThreadMarker, MainThreadOnly};
use objc2_app_kit::*;
use objc2_foundation::{ns_string, NSDate, NSNumber, NSPoint, NSRect, NSRunLoop, NSSize};
use std::{
    sync::mpsc,
    time::{Duration, Instant},
};

fn window(mtm: MainThreadMarker, frame: NSRect, color: &NSColor) -> objc2::rc::Retained<NSWindow> {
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
}

fn spin(seconds: f64) {
    NSRunLoop::currentRunLoop().runUntilDate(&NSDate::dateWithTimeIntervalSinceNow(seconds));
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let number = |i: usize, default: f64| args.get(i).and_then(|a| a.parse().ok()).unwrap_or(default);
    let (seconds, w, h) = (number(1, 3.0), number(2, 640.0), number(3, 360.0));
    let still = args.get(4).is_some_and(|a| a == "still");
    let mtm = MainThreadMarker::new().unwrap();
    NSApplication::sharedApplication(mtm).setActivationPolicy(NSApplicationActivationPolicy::Accessory);
    let screen = NSScreen::mainScreen(mtm).unwrap();
    let id = screen.deviceDescription().objectForKey(ns_string!("NSScreenNumber")).unwrap();
    let (frame, scale) = (screen.frame(), screen.backingScaleFactor());
    let info = Screen {
        id: id.downcast_ref::<NSNumber>().unwrap().as_u32(),
        width: frame.size.width,
        height: frame.size.height,
        scale,
    };
    // Lower left corner of the screen.
    let green = window(
        mtm,
        NSRect::new(frame.origin, NSSize::new(w, h)),
        &NSColor::colorWithSRGBRed_green_blue_alpha(0.0, 0.6, 0.2, 1.0),
    );
    let box_at = |x: f64| NSRect::new(NSPoint::new(frame.origin.x + x, frame.origin.y + 20.0), NSSize::new(80.0, 80.0));
    let white = window(mtm, box_at(0.0), &NSColor::whiteColor());
    // Stands for the control bar: it must not appear in the video.
    let red = window(
        mtm,
        NSRect::new(NSPoint::new(frame.origin.x, frame.origin.y + h - 100.0), NSSize::new(w, 60.0)),
        &NSColor::colorWithSRGBRed_green_blue_alpha(1.0, 0.0, 0.0, 1.0),
    );
    spin(0.4);
    let area = PixelRect::new(0, ((frame.size.height - h) * scale) as i32, (w * scale) as i32, (h * scale) as i32);
    let job = Job {
        screen: info,
        area,
        hidden: vec![red.windowNumber() as u32],
        path: args[0].clone().into(),
        effect: MouseEffect::Colors,
    };
    let (tx, rx) = mpsc::channel();
    let before = process::own_usage();
    let start = Instant::now();
    let r = Recorder::start(job, move |result| tx.send(result).unwrap());
    while start.elapsed().as_secs_f64() < seconds {
        if !still {
            white.setFrame_display(box_at((start.elapsed().as_secs_f64() * 200.0) % (w - 80.0)), true);
        }
        spin(1.0 / 60.0);
    }
    let elapsed = r.elapsed();
    let after = process::own_usage();
    r.stop();
    let stopped = Instant::now();
    assert!(r.wait(Duration::from_secs(10)));
    let result = rx.recv().unwrap();
    println!(
        "{result:?}: {elapsed:.2} s, sound {}, finished in {:.0} ms",
        r.has_sound(),
        stopped.elapsed().as_secs_f64() * 1000.0
    );
    println!("before {before:?}\nafter  {after:?}");
    drop((green, white, red));
}
