//! Measures how long it takes to get a picture of all displays. Nothing is saved.
use minimalad_platform_macos::capture::{self, Screen};
use objc2::MainThreadMarker;
use objc2_app_kit::NSScreen;
use objc2_foundation::{ns_string, NSNumber};
use std::time::Instant;

fn main() {
    let mtm = MainThreadMarker::new().unwrap();
    let screens: Vec<Screen> = NSScreen::screens(mtm)
        .iter()
        .map(|s| {
            let id = s.deviceDescription().objectForKey(ns_string!("NSScreenNumber")).unwrap();
            let size = s.frame().size;
            let id = id.downcast_ref::<NSNumber>().unwrap().as_u32();
            Screen { id, width: size.width, height: size.height, scale: s.backingScaleFactor() }
        })
        .collect();
    println!("{screens:?}, {} windows", capture::windows().len());
    for _ in 0..8 {
        let start = Instant::now();
        match capture::all(&screens) {
            Ok(shots) => println!(
                "{:.1} ms: {:?}",
                start.elapsed().as_secs_f64() * 1000.0,
                shots.iter().map(|(_, p)| (p.width, p.height, p.stride)).collect::<Vec<_>>()
            ),
            Err(e) => return println!("{e:?}"),
        }
    }
}
