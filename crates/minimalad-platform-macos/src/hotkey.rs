//! Global shortcuts.
//!
//! Carbon hotkeys need no permission, but do not arrive while a menu is open anywhere. If the user has
//! already granted Accessibility or Input Monitoring, an event tap covers that case too. It only compares
//! key codes with the shortcuts below; nothing is stored, and no permission is requested for it.
use minimalad_core::{hotkey, Hotkey};
use objc2_app_kit::{NSEvent, NSEventMask, NSEventModifierFlags};
use objc2_core_foundation::{kCFAllocatorDefault, kCFRunLoopCommonModes, CFMachPort, CFRetained, CFRunLoop};
use objc2_core_graphics::{
    CGEvent, CGEventField, CGEventFlags, CGEventTapLocation, CGEventTapOptions, CGEventTapPlacement, CGEventTapProxy,
    CGEventType, CGPreflightListenEventAccess,
};
use std::{
    cell::RefCell,
    collections::HashMap,
    ffi::c_void,
    ptr::{null, null_mut, NonNull},
    rc::Rc,
    sync::{
        atomic::{AtomicBool, AtomicPtr, Ordering},
        Mutex,
    },
    time::{Duration, Instant},
};

const SIGNATURE: u32 = u32::from_be_bytes(*b"MADS");

#[repr(C)]
#[derive(Clone, Copy)]
struct HotKeyId {
    signature: u32,
    id: u32,
}

#[repr(C)]
struct EventType {
    class: u32,
    kind: u32,
}

type Handler = unsafe extern "C" fn(*mut c_void, *mut c_void, *mut c_void) -> i32;

#[link(name = "Carbon", kind = "framework")]
extern "C" {
    fn GetApplicationEventTarget() -> *mut c_void;
    fn RegisterEventHotKey(k: u32, m: u32, id: HotKeyId, t: *mut c_void, o: u32, out: *mut *mut c_void) -> i32;
    fn UnregisterEventHotKey(hotkey: *mut c_void) -> i32;
    fn InstallEventHandler(
        target: *mut c_void,
        handler: Handler,
        count: usize,
        types: *const EventType,
        data: *mut c_void,
        out: *mut *mut c_void,
    ) -> i32;
    fn GetEventParameter(
        event: *mut c_void,
        name: u32,
        kind: u32,
        actual_kind: *mut u32,
        size: usize,
        actual_size: *mut usize,
        out: *mut c_void,
    ) -> i32;
}

#[link(name = "ApplicationServices", kind = "framework")]
extern "C" {
    fn AXIsProcessTrusted() -> u8;
}

type Callback = Rc<dyn Fn(u32)>;

#[derive(Default)]
struct State {
    callback: Option<Callback>,
    carbon: HashMap<u32, *mut c_void>,
    wanted: HashMap<u32, Hotkey>,
    last: HashMap<u32, Instant>,
    suspended: bool,
}

thread_local! {
    static STATE: RefCell<State> = RefCell::default();
}

/// Shortcuts for the tap's thread.
static BINDINGS: Mutex<Vec<(u32, Hotkey)>> = Mutex::new(Vec::new());
static TAP_RUNNING: AtomicBool = AtomicBool::new(false);
static TAP: AtomicPtr<CFMachPort> = AtomicPtr::new(null_mut());

/// Calls `callback` on the main thread with the slot of each shortcut that is pressed. Call once.
pub fn install(callback: impl Fn(u32) + 'static) {
    STATE.with_borrow_mut(|s| s.callback = Some(Rc::new(callback)));
    let pressed = EventType { class: u32::from_be_bytes(*b"keyb"), kind: 5 };
    // SAFETY: the handler has the signature Carbon expects, and stays installed for the life of the app.
    unsafe { InstallEventHandler(GetApplicationEventTarget(), on_carbon, 1, &pressed, null_mut(), null_mut()) };
    // While our own menu is open, keys arrive here instead.
    let block = block2::RcBlock::new(|event: NonNull<NSEvent>| -> *mut NSEvent {
        // SAFETY: AppKit passes a valid event for the duration of the call.
        let e = unsafe { event.as_ref() };
        let suspended = STATE.with_borrow(|s| s.suspended);
        let slot = suspended.then(|| find(u32::from(e.keyCode()), modifiers(e.modifierFlags()))).flatten();
        match slot {
            Some(slot) => {
                fire(slot);
                null_mut()
            }
            None => event.as_ptr(),
        }
    });
    // SAFETY: the block returns the event it was given, or null to drop it.
    let monitor = unsafe { NSEvent::addLocalMonitorForEventsMatchingMask_handler(NSEventMask::KeyDown, &block) };
    // Lives as long as the app.
    std::mem::forget(monitor);
    start_tap();
}

/// Returns whether the shortcut works; another app may already own it.
pub fn register(slot: u32, key: Hotkey) -> bool {
    unregister(slot);
    let ok = register_carbon(slot, key);
    if ok {
        STATE.with_borrow_mut(|s| s.wanted.insert(slot, key));
        share_bindings();
        start_tap();
    }
    ok
}

pub fn unregister(slot: u32) {
    let old = STATE.with_borrow_mut(|s| {
        s.wanted.remove(&slot);
        s.carbon.remove(&slot)
    });
    if let Some(old) = old {
        // SAFETY: a reference that RegisterEventHotKey returned and that was not unregistered yet.
        unsafe { UnregisterEventHotKey(old) };
    }
    share_bindings();
}

/// Runs `track`, which shows one of our menus, with shortcuts still working.
pub fn while_menu_is_open(track: impl FnOnce()) {
    let wanted: Vec<_> = STATE.with_borrow_mut(|s| {
        s.suspended = true;
        // SAFETY: as in `unregister`.
        s.carbon.drain().for_each(|(_, r)| unsafe {
            UnregisterEventHotKey(r);
        });
        s.wanted.iter().map(|(slot, key)| (*slot, *key)).collect()
    });
    track();
    STATE.with_borrow_mut(|s| s.suspended = false);
    for (slot, key) in wanted {
        register_carbon(slot, key);
    }
}

fn register_carbon(slot: u32, key: Hotkey) -> bool {
    let mut out = null_mut();
    let id = HotKeyId { signature: SIGNATURE, id: slot };
    // SAFETY: `out` is valid for the write.
    let status = unsafe { RegisterEventHotKey(key.key, key.mods, id, GetApplicationEventTarget(), 0, &mut out) };
    if status == 0 && !out.is_null() {
        STATE.with_borrow_mut(|s| s.carbon.insert(slot, out));
    }
    status == 0
}

fn share_bindings() {
    let list = STATE.with_borrow(|s| s.wanted.iter().map(|(slot, key)| (*slot, *key)).collect());
    *BINDINGS.lock().unwrap() = list;
}

fn find(key: u32, mods: u32) -> Option<u32> {
    BINDINGS.lock().unwrap().iter().find(|(_, k)| k.matches(key, mods)).map(|(slot, _)| *slot)
}

/// A press can arrive from Carbon and from the tap; it counts once.
fn fire(slot: u32) {
    let callback = STATE.with_borrow_mut(|s| {
        let now = Instant::now();
        let again = s.last.insert(slot, now).is_some_and(|t| now - t < Duration::from_millis(250));
        s.callback.clone().filter(|_| !again)
    });
    if let Some(callback) = callback {
        callback(slot);
    }
}

unsafe extern "C" fn on_carbon(_: *mut c_void, event: *mut c_void, _: *mut c_void) -> i32 {
    let mut id = HotKeyId { signature: 0, id: 0 };
    let (name, kind) = (u32::from_be_bytes(*b"----"), u32::from_be_bytes(*b"hkid"));
    // SAFETY: Carbon passes a valid event, and `id` has the size that is passed.
    let status = unsafe {
        GetEventParameter(event, name, kind, null_mut(), size_of::<HotKeyId>(), null_mut(), (&raw mut id).cast())
    };
    if status == 0 && id.signature == SIGNATURE {
        fire(id.id);
    }
    status
}

/// Carbon modifier bits.
pub fn modifiers(flags: NSEventModifierFlags) -> u32 {
    [
        (NSEventModifierFlags::Command, hotkey::CMD),
        (NSEventModifierFlags::Shift, hotkey::SHIFT),
        (NSEventModifierFlags::Option, hotkey::OPTION),
        (NSEventModifierFlags::Control, hotkey::CONTROL),
    ]
    .iter()
    .filter(|(flag, _)| flags.contains(*flag))
    .fold(0, |all, (_, bit)| all | bit)
}

/// Starts the tap if permission exists. Runs on its own thread, so a busy main thread never delays typing.
pub fn start_tap() {
    // SAFETY: takes no arguments.
    let trusted = unsafe { AXIsProcessTrusted() } != 0;
    if !(trusted || CGPreflightListenEventAccess()) || TAP_RUNNING.swap(true, Ordering::AcqRel) {
        return;
    }
    let started = std::thread::Builder::new().name("hotkey-tap".into()).stack_size(256 << 10).spawn(move || {
        run_tap(trusted);
        TAP.store(null_mut(), Ordering::Release);
        TAP_RUNNING.store(false, Ordering::Release);
    });
    if started.is_err() {
        TAP_RUNNING.store(false, Ordering::Release);
    }
}

fn run_tap(can_swallow: bool) {
    let options = if can_swallow { CGEventTapOptions::Default } else { CGEventTapOptions::ListenOnly };
    // The callback learns from its last argument whether it may swallow the key.
    let info = if can_swallow { std::ptr::dangling_mut::<c_void>() } else { null_mut() };
    // SAFETY: the callback has the right signature and uses `info` only as a flag.
    let tap = unsafe {
        CGEvent::tap_create(
            CGEventTapLocation::SessionEventTap,
            CGEventTapPlacement::HeadInsertEventTap,
            options,
            1 << CGEventType::KeyDown.0,
            Some(on_tap),
            info,
        )
    };
    let Some(tap) = tap else { return };
    TAP.store(CFRetained::as_ptr(&tap).as_ptr(), Ordering::Release);
    // SAFETY: the allocator constant is valid.
    let source = CFMachPort::new_run_loop_source(unsafe { kCFAllocatorDefault }, Some(&tap), 0);
    let Some(run_loop) = CFRunLoop::current() else { return };
    // SAFETY: a constant exported by CoreFoundation.
    run_loop.add_source(source.as_deref(), unsafe { kCFRunLoopCommonModes });
    CGEvent::tap_enable(&tap, true);
    CFRunLoop::run();
}

unsafe extern "C-unwind" fn on_tap(
    _: CGEventTapProxy,
    kind: CGEventType,
    event: NonNull<CGEvent>,
    info: *mut c_void,
) -> *mut CGEvent {
    let pass = event.as_ptr();
    if kind == CGEventType::TapDisabledByTimeout || kind == CGEventType::TapDisabledByUserInput {
        // SAFETY: the tap lives as long as this thread's run loop, which is what calls us.
        if let Some(tap) = unsafe { TAP.load(Ordering::Acquire).as_ref() } {
            CGEvent::tap_enable(tap, true);
        }
        return pass;
    }
    // SAFETY: the system passes a valid event for the duration of the call.
    let e = Some(unsafe { event.as_ref() });
    let flags = CGEvent::flags(e);
    let mods = [
        (CGEventFlags::MaskCommand, hotkey::CMD),
        (CGEventFlags::MaskShift, hotkey::SHIFT),
        (CGEventFlags::MaskAlternate, hotkey::OPTION),
        (CGEventFlags::MaskControl, hotkey::CONTROL),
    ]
    .iter()
    .filter(|(flag, _)| flags.contains(*flag))
    .fold(0, |all, (_, bit)| all | bit);
    let key = CGEvent::integer_value_field(e, CGEventField::KeyboardEventKeycode) as u32;
    let Some(slot) = find(key, mods) else { return pass };
    if CGEvent::integer_value_field(e, CGEventField::KeyboardEventAutorepeat) == 0 {
        crate::on_main(move || fire(slot));
    }
    if info.is_null() {
        pass
    } else {
        null::<CGEvent>().cast_mut()
    }
}
