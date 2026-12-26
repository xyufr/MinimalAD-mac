//! Pictures of the screen, from ScreenCaptureKit.
use crate::picture::Picture;
use block2::RcBlock;
use objc2::{rc::Retained, AnyThread};
use objc2_app_kit::NSWorkspace;
use objc2_core_foundation::{CFDictionary, CFNumber, CFRetained, CFString, CGPoint, CGRect, CGSize};
use objc2_core_graphics::{
    kCGColorSpaceSRGB, kCGNullWindowID, kCGWindowAlpha, kCGWindowBounds, kCGWindowLayer, kCGWindowOwnerPID,
    CGAssociateMouseAndMouseCursorPosition, CGDisplayBounds, CGEvent, CGEventTapLocation,
    CGPreflightScreenCaptureAccess, CGRectMakeWithDictionaryRepresentation, CGScrollEventUnit,
    CGWarpMouseCursorPosition, CGWindowListCopyWindowInfo, CGWindowListOption,
};
use objc2_core_media::CMSampleBuffer;
use objc2_core_video::{kCVPixelFormatType_32BGRA, CVPixelBuffer};
use objc2_foundation::{NSArray, NSError};
use objc2_screen_capture_kit::{
    SCContentFilter, SCDisplay, SCRunningApplication, SCScreenshotManager, SCShareableContent, SCStreamConfiguration,
    SCWindow,
};
use std::{
    sync::{mpsc, Mutex},
    time::Duration,
};

/// A display, with its size in points.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Screen {
    pub id: u32,
    pub width: f64,
    pub height: f64,
    pub scale: f64,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Error {
    NoPermission,
    Failed(String),
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        match self {
            Self::NoPermission => f.write_str("no permission for screen recording"),
            Self::Failed(text) => f.write_str(text),
        }
    }
}

impl Error {
    /// # Safety
    /// `error` must be a valid error or null, as a completion handler receives it.
    unsafe fn received(error: *mut NSError) -> Self {
        // SAFETY: the caller promises it.
        let text = unsafe { error.as_ref() }.map(|e| e.localizedDescription().to_string());
        Self::Failed(text.unwrap_or_default())
    }
}

/// Objects of ScreenCaptureKit that are handed from its queues to the thread that asked.
struct Passed<T>(T);
// SAFETY: these objects are immutable once ScreenCaptureKit delivered them, and only one thread holds them.
unsafe impl<T> Send for Passed<T> {}

fn wait<T>(rx: &mpsc::Receiver<Result<T, Error>>) -> Result<T, Error> {
    rx.recv_timeout(Duration::from_secs(10)).unwrap_or_else(|_| Err(Error::Failed("timeout".into())))
}

/// What can be captured. Blocks, so call it on a background thread.
pub struct Content(Passed<Retained<SCShareableContent>>);

impl Content {
    pub fn load() -> Result<Self, Error> {
        if !CGPreflightScreenCaptureAccess() {
            return Err(Error::NoPermission);
        }
        let (tx, rx) = mpsc::channel();
        let tx = Mutex::new(tx);
        let block = RcBlock::new(move |content: *mut SCShareableContent, error: *mut NSError| {
            // SAFETY: the framework passes a valid object or null.
            let content =
                unsafe { Retained::retain(content) }.map(Passed).ok_or_else(|| unsafe { Error::received(error) });
            let _ = tx.lock().unwrap().send(content);
        });
        // SAFETY: the block has the signature of the completion handler.
        unsafe {
            SCShareableContent::getShareableContentExcludingDesktopWindows_onScreenWindowsOnly_completionHandler(
                false, true, &block,
            );
        }
        wait(&rx).map(Self)
    }

    /// A display with everything on it, or without the windows of this app.
    pub fn filter(&self, display: u32, without_us: bool) -> Result<Filter, Error> {
        let content = &self.0 .0;
        // SAFETY: plain getters on valid objects.
        unsafe {
            let missing = || Error::Failed("display".into());
            let display: Retained<SCDisplay> =
                content.displays().iter().find(|d| d.displayID() == display).ok_or_else(missing)?;
            let us = std::process::id() as i32;
            let apps: Vec<Retained<SCRunningApplication>> =
                content.applications().iter().filter(|a| without_us && a.processID() == us).collect();
            let none = NSArray::<SCWindow>::new();
            let filter = SCContentFilter::alloc();
            Ok(Filter(Passed(if apps.is_empty() {
                SCContentFilter::initWithDisplay_excludingWindows(filter, &display, &none)
            } else {
                let apps = NSArray::from_retained_slice(&apps);
                SCContentFilter::initWithDisplay_excludingApplications_exceptingWindows(filter, &display, &apps, &none)
            })))
        }
    }
}

impl Content {
    /// A display without some windows, given by their numbers.
    pub fn filter_without(&self, display: u32, hidden: &[u32]) -> Result<Filter, Error> {
        let content = &self.0 .0;
        // SAFETY: plain getters on valid objects.
        unsafe {
            let missing = || Error::Failed("display".into());
            let display = content.displays().iter().find(|d| d.displayID() == display).ok_or_else(missing)?;
            let windows: Vec<_> = content.windows().iter().filter(|w| hidden.contains(&w.windowID())).collect();
            let windows = NSArray::from_retained_slice(&windows);
            Ok(Filter(Passed(SCContentFilter::initWithDisplay_excludingWindows(
                SCContentFilter::alloc(),
                &display,
                &windows,
            ))))
        }
    }
}

pub struct Filter(Passed<Retained<SCContentFilter>>);

impl Filter {
    pub fn native(&self) -> &SCContentFilter {
        &self.0 .0
    }

    /// Starts to capture `area` (in points from the top left of the display) at full resolution.
    fn start(&self, area: CGRect, scale: f64, tx: mpsc::Sender<Result<Picture, Error>>) {
        let tx = Mutex::new(tx);
        // SAFETY: setters with valid values; the block has the signature of the completion handler.
        unsafe {
            let config = SCStreamConfiguration::new();
            config.setWidth((area.size.width * scale).round().max(1.0) as usize);
            config.setHeight((area.size.height * scale).round().max(1.0) as usize);
            config.setSourceRect(area);
            config.setShowsCursor(false);
            config.setPixelFormat(kCVPixelFormatType_32BGRA);
            config.setColorSpaceName(kCGColorSpaceSRGB);
            let block = RcBlock::new(move |sample: *mut CMSampleBuffer, error: *mut NSError| {
                let picture = sample.as_ref().and_then(|s| s.image_buffer()).and_then(|image| {
                    // The image buffer of a screen sample is always a pixel buffer, which is the same type.
                    let buffer: CFRetained<CVPixelBuffer> = image;
                    Picture::from_buffer(buffer)
                });
                let _ = tx.lock().unwrap().send(picture.ok_or_else(|| Error::received(error)));
            });
            SCScreenshotManager::captureSampleBufferWithFilter_configuration_completionHandler(
                self.native(),
                &config,
                Some(&block),
            );
        }
    }

    /// Captures a part of the display. Blocks.
    pub fn capture(&self, x: f64, y: f64, width: f64, height: f64, scale: f64) -> Result<Picture, Error> {
        let (tx, rx) = mpsc::channel();
        self.start(CGRect::new(CGPoint::new(x, y), CGSize::new(width, height)), scale, tx);
        wait(&rx)
    }
}

/// Captures all displays at the same time. Blocks.
pub fn all(screens: &[Screen]) -> Result<Vec<(Screen, Picture)>, Error> {
    let content = Content::load()?;
    let started: Vec<_> = screens
        .iter()
        .map(|s| {
            let (tx, rx) = mpsc::channel();
            let area = CGRect::new(CGPoint::ZERO, CGSize::new(s.width, s.height));
            content.filter(s.id, false).map(|f| {
                f.start(area, s.scale, tx);
                (*s, rx)
            })
        })
        .collect();
    started.into_iter().map(|r| r.and_then(|(s, rx)| wait(&rx).map(|p| (s, p)))).collect()
}

/// Position of a display among all displays, in points from the top left of the main one.
pub fn display_bounds(id: u32) -> CGRect {
    CGDisplayBounds(id)
}

/// A normal window of another app: process and bounds.
#[derive(Clone, Copy, Debug)]
pub struct Window {
    pub pid: i32,
    pub bounds: CGRect,
}

/// Windows from front to back.
pub fn windows() -> Vec<Window> {
    let options = CGWindowListOption::OptionOnScreenOnly | CGWindowListOption::ExcludeDesktopElements;
    let Some(list) = CGWindowListCopyWindowInfo(options, kCGNullWindowID) else { return Vec::new() };
    // SAFETY: documented to be an array of dictionaries with string keys.
    let list = unsafe { list.cast_unchecked::<CFDictionary<CFString, objc2_core_foundation::CFType>>() };
    let us = std::process::id() as i32;
    list.iter()
        .filter_map(|info| {
            let number = |key: &CFString| info.get(key)?.downcast_ref::<CFNumber>()?.as_f64();
            // SAFETY: the keys are exported by CoreGraphics; the bounds are a dictionary made from a rectangle.
            unsafe {
                let pid = number(kCGWindowOwnerPID)? as i32;
                let visible = number(kCGWindowAlpha).unwrap_or(1.0) > 0.05;
                if number(kCGWindowLayer)? != 0.0 || !visible || pid == us {
                    return None;
                }
                let value = info.get(kCGWindowBounds)?;
                let mut bounds = CGRect::ZERO;
                let ok = CGRectMakeWithDictionaryRepresentation(value.downcast_ref::<CFDictionary>(), &mut bounds);
                (ok && bounds.size.width >= 40.0 && bounds.size.height >= 40.0).then_some(Window { pid, bounds })
            }
        })
        .collect()
}

/// The process of the app that is in front, unless it is this one.
pub fn front_app() -> Option<i32> {
    let pid = NSWorkspace::sharedWorkspace().frontmostApplication()?.processIdentifier();
    (pid != std::process::id() as i32).then_some(pid)
}

/// Global position of the pointer, from the top left of the main display.
pub fn pointer() -> (f64, f64) {
    let p = CGEvent::location(CGEvent::new(None).as_deref());
    (p.x, p.y)
}

/// Moves the pointer to a global position.
pub fn move_pointer(x: f64, y: f64) {
    CGAssociateMouseAndMouseCursorPosition(true);
    CGWarpMouseCursorPosition(CGPoint::new(x, y));
}

/// Turns the mouse wheel at a global position, up for positive lines. Needs the Accessibility permission. Blocks.
pub fn scroll(lines: i32, x: f64, y: f64) {
    for _ in 0..lines.abs() {
        let event = CGEvent::new_scroll_wheel_event2(None, CGScrollEventUnit::Line, 1, lines.signum(), 0, 0);
        CGEvent::set_location(event.as_deref(), CGPoint::new(x, y));
        CGEvent::post(CGEventTapLocation::HIDEventTap, event.as_deref());
        // Apps merge or drop ticks that arrive faster.
        std::thread::sleep(Duration::from_millis(16));
    }
}
