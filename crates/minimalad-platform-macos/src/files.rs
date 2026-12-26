//! Volumes and the Trash.
use objc2::rc::autoreleasepool;
use objc2_foundation::{
    NSArray, NSFileManager, NSNumber, NSString, NSURLResourceKey, NSURLVolumeAvailableCapacityForImportantUsageKey,
    NSURLVolumeAvailableCapacityKey, NSURLVolumeNameKey, NSURLVolumeTotalCapacityKey, NSVolumeEnumerationOptions,
    NSURL,
};
use std::{io, path::Path};

#[derive(Clone, PartialEq, Debug)]
pub struct Volume {
    pub name: String,
    pub path: String,
    pub total: i64,
    pub available: i64,
}

/// Mounted volumes that Finder shows.
pub fn volumes() -> Vec<Volume> {
    // SAFETY: constants exported by Foundation; each value has the type that its key documents.
    unsafe {
        let keys = [
            NSURLVolumeNameKey,
            NSURLVolumeTotalCapacityKey,
            NSURLVolumeAvailableCapacityForImportantUsageKey,
            NSURLVolumeAvailableCapacityKey,
        ];
        let urls = NSFileManager::defaultManager().mountedVolumeURLsIncludingResourceValuesForKeys_options(
            Some(&NSArray::from_slice(&keys)),
            NSVolumeEnumerationOptions::SkipHiddenVolumes,
        );
        let read = |url: &NSURL, key: &NSURLResourceKey| {
            let mut value = None;
            url.getResourceValue_forKey_error(&mut value, key).ok()?;
            value
        };
        let number =
            |url: &NSURL, key| read(url, key).and_then(|v| v.downcast::<NSNumber>().ok()).map_or(0, |n| n.as_i64());
        let volume = |url: objc2::rc::Retained<NSURL>| {
            let path = url.path()?.to_string();
            let name = read(&url, keys[0]).and_then(|v| v.downcast::<NSString>().ok()).map(|n| n.to_string());
            // Includes what macOS can free by itself, like Finder.
            let important = number(&url, keys[2]);
            Some(Volume {
                name: name.unwrap_or_else(|| path.clone()),
                total: number(&url, keys[1]),
                available: if important > 0 { important } else { number(&url, keys[3]) },
                path,
            })
        };
        urls.into_iter().flatten().filter_map(volume).filter(|v| v.total > 0).collect()
    }
}

/// Moves an item to the Trash, from where the user can put it back. Never deletes anything.
pub fn move_to_trash(path: &Path) -> io::Result<()> {
    autoreleasepool(|_| {
        let url = NSURL::fileURLWithPath(&NSString::from_str(&path.to_string_lossy()));
        NSFileManager::defaultManager()
            .trashItemAtURL_resultingItemURL_error(&url, None)
            .map_err(|e| io::Error::other(e.localizedDescription().to_string()))
    })
}

#[cfg(test)]
mod tests {
    #[test]
    fn finds_the_startup_disk() {
        let list = super::volumes();
        let root = list.iter().find(|v| v.path == "/").expect("the startup disk");
        assert!(!root.name.is_empty() && root.total > 1 << 30 && root.available < root.total, "{root:?}");
    }
}
