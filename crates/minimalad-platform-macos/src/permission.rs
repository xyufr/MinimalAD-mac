//! Permissions that the user manages in System Settings.
use objc2_app_kit::NSWorkspace;
use objc2_core_foundation::{CFBoolean, CFDictionary, CFString};
use objc2_core_graphics::{CGPreflightScreenCaptureAccess, CGRequestScreenCaptureAccess};
use objc2_foundation::{NSString, NSUserDefaults, NSURL};

#[link(name = "ApplicationServices", kind = "framework")]
extern "C" {
    fn AXIsProcessTrusted() -> u8;
    fn AXIsProcessTrustedWithOptions(options: *const CFDictionary) -> u8;
    static kAXTrustedCheckOptionPrompt: &'static CFString;
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Permission {
    ScreenRecording,
    Accessibility,
    FullDiskAccess,
}

impl Permission {
    /// Never shows a dialog. There is no way to ask about full disk access, so it counts as missing.
    pub fn is_granted(self) -> bool {
        match self {
            Self::ScreenRecording => CGPreflightScreenCaptureAccess(),
            // SAFETY: takes no arguments.
            Self::Accessibility => unsafe { AXIsProcessTrusted() != 0 },
            Self::FullDiskAccess => false,
        }
    }

    /// Lets macOS ask the user, or opens System Settings where it cannot ask.
    pub fn request(self) {
        match self {
            Self::ScreenRecording => {
                CGRequestScreenCaptureAccess();
            }
            // SAFETY: the key is exported by the framework, and the dictionary has the type it expects.
            Self::Accessibility => unsafe {
                let options = CFDictionary::from_slices(&[kAXTrustedCheckOptionPrompt], &[CFBoolean::new(true)]);
                AXIsProcessTrustedWithOptions(options.as_opaque());
            },
            Self::FullDiskAccess => self.open_settings(),
        }
    }

    pub fn open_settings(self) {
        let page = match self {
            Self::ScreenRecording => "Privacy_ScreenCapture",
            Self::Accessibility => "Privacy_Accessibility",
            Self::FullDiskAccess => "Privacy_AllFiles",
        };
        let url = format!("x-apple.systempreferences:com.apple.preference.security?{page}");
        if let Some(url) = NSURL::URLWithString(&NSString::from_str(&url)) {
            NSWorkspace::sharedWorkspace().openURL(&url);
        }
    }
}

/// Whether `what` happens for the first time on this Mac; remembers it.
pub fn first_time(what: &str) -> bool {
    let key = NSString::from_str(&format!("MinimalAD.{what}"));
    let defaults = NSUserDefaults::standardUserDefaults();
    let first = !defaults.boolForKey(&key);
    if first {
        defaults.setBool_forKey(true, &key);
    }
    first
}
