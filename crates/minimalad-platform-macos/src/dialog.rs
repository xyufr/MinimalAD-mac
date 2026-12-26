//! System dialogs. They run on the main thread and return when the user is done.
use objc2::MainThreadMarker;
use objc2_app_kit::{
    NSAlert, NSAlertFirstButtonReturn, NSAlertSecondButtonReturn, NSAlertStyle, NSApplication, NSModalResponseOK,
    NSOpenPanel, NSPasteboard, NSPasteboardTypeString, NSSavePanel, NSWorkspace,
};
use objc2_foundation::{NSArray, NSString, NSURL};
use std::path::{Path, PathBuf};

fn url(path: &Path) -> objc2::rc::Retained<NSURL> {
    NSURL::fileURLWithPath(&NSString::from_str(&path.to_string_lossy()))
}

fn bring_forward(mtm: MainThreadMarker) {
    #[allow(deprecated)] // the replacement cannot bring an accessory app to the front
    NSApplication::sharedApplication(mtm).activateIgnoringOtherApps(true);
}

/// Asks where to save. The extension of the result tells the format among `extensions`.
pub fn save(mtm: MainThreadMarker, title: &str, name: &str, folder: &Path, extensions: &[&str]) -> Option<PathBuf> {
    let panel = NSSavePanel::savePanel(mtm);
    panel.setTitle(Some(&NSString::from_str(title)));
    panel.setNameFieldStringValue(&NSString::from_str(name));
    panel.setDirectoryURL(Some(&url(folder)));
    panel.setExtensionHidden(false);
    let types: Vec<_> = extensions.iter().map(|e| NSString::from_str(e)).collect();
    #[allow(deprecated)] // takes plain extensions, without another framework
    panel.setAllowedFileTypes(Some(&NSArray::from_retained_slice(&types)));
    bring_forward(mtm);
    (panel.runModal() == NSModalResponseOK).then(|| panel.URL()?.path()).flatten().map(|p| p.to_string().into())
}

pub fn choose_folder(mtm: MainThreadMarker, title: &str, start: &Path) -> Option<PathBuf> {
    let panel = NSOpenPanel::openPanel(mtm);
    panel.setTitle(Some(&NSString::from_str(title)));
    panel.setMessage(Some(&NSString::from_str(title)));
    panel.setCanChooseFiles(false);
    panel.setCanChooseDirectories(true);
    panel.setCanCreateDirectories(true);
    panel.setDirectoryURL(Some(&url(start)));
    bring_forward(mtm);
    (panel.runModal() == NSModalResponseOK).then(|| panel.URL()?.path()).flatten().map(|p| p.to_string().into())
}

/// Shows a question and returns the index of the button. The first one is the default, for Return.
pub fn ask(mtm: MainThreadMarker, title: &str, text: &str, buttons: &[&str], critical: bool) -> usize {
    let alert = NSAlert::new(mtm);
    alert.setMessageText(&NSString::from_str(title));
    alert.setInformativeText(&NSString::from_str(text));
    alert.setAlertStyle(if critical { NSAlertStyle::Critical } else { NSAlertStyle::Warning });
    for b in buttons {
        alert.addButtonWithTitle(&NSString::from_str(b));
    }
    bring_forward(mtm);
    (alert.runModal() - NSAlertFirstButtonReturn).max(0) as usize
}

/// Asks before something that cannot be undone. Escape cancels, and Return never triggers the action.
pub fn confirm_destructive(mtm: MainThreadMarker, title: &str, text: &str, action: &str, cancel: &str) -> bool {
    let alert = NSAlert::new(mtm);
    alert.setMessageText(&NSString::from_str(title));
    alert.setInformativeText(&NSString::from_str(text));
    alert.setAlertStyle(NSAlertStyle::Critical);
    alert.addButtonWithTitle(&NSString::from_str(cancel));
    alert.addButtonWithTitle(&NSString::from_str(action)).setHasDestructiveAction(true);
    bring_forward(mtm);
    alert.runModal() == NSAlertSecondButtonReturn
}

pub fn copy_text(text: &str) -> bool {
    let board = NSPasteboard::generalPasteboard();
    board.clearContents();
    // SAFETY: a constant exported by AppKit.
    board.setString_forType(&NSString::from_str(text), unsafe { NSPasteboardTypeString })
}

pub fn reveal(path: &Path) {
    NSWorkspace::sharedWorkspace().activateFileViewerSelectingURLs(&NSArray::from_retained_slice(&[url(path)]));
}

pub fn open_folder(path: &Path) {
    NSWorkspace::sharedWorkspace().openURL(&url(path));
}

pub fn open_url(text: &str) {
    if let Some(url) = NSURL::URLWithString(&NSString::from_str(text)).filter(|_| text.starts_with("https://")) {
        NSWorkspace::sharedWorkspace().openURL(&url);
    }
}
