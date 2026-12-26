//! Everything that talks to macOS: Mach, IOKit, sysctl, libproc and the system frameworks.
//! `unsafe` stays inside this crate's small wrappers; what they return is ordinary Rust data.
#![cfg(target_os = "macos")]
pub mod capture;
pub mod dialog;
pub mod files;
pub mod hotkey;
pub mod launchd;
pub mod login;
mod mp4;
pub mod net;
pub mod notify;
pub mod ocr;
pub mod permission;
pub mod picture;
pub mod process;
pub mod record;
pub mod signature;
pub mod telemetry;

/// Runs `work` on the main thread, soon.
pub fn on_main(work: impl FnOnce() + Send + 'static) {
    dispatch2::DispatchQueue::main().exec_async(move || pooled(work));
}

/// Like `on_main`, after a delay.
pub fn on_main_after(delay: std::time::Duration, work: impl FnOnce() + Send + 'static) {
    use dispatch2::DispatchTime;
    let when = DispatchTime::try_from(delay).unwrap_or(DispatchTime::NOW);
    let _ = dispatch2::DispatchQueue::main().after(when, move || pooled(work));
}

/// AppKit only frees temporary objects when an event arrives, which may take hours for a menu bar app. So work that
/// starts without an event brings its own pool.
pub fn pooled<R>(work: impl FnOnce() -> R) -> R {
    objc2::rc::autoreleasepool(|_| work())
}

/// Gives freed memory back to the system.
pub fn return_free_memory() {
    extern "C" {
        fn malloc_zone_pressure_relief(zone: *mut std::ffi::c_void, goal: usize) -> usize;
    }
    // SAFETY: a null zone means all zones, and a goal of 0 as much as possible.
    unsafe { malloc_zone_pressure_relief(std::ptr::null_mut(), 0) };
}

/// Notifications and login items only work for a real app bundle.
pub fn is_bundled() -> bool {
    objc2_foundation::NSBundle::mainBundle().bundleIdentifier().is_some()
}
