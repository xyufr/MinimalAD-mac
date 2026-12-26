//! Which paths may be removed at all, and permanent deletion. The caller chooses how an item is removed, so the rules
//! can be tested without anything that could delete a file.
use crate::normalize;
use std::{
    ffi::{CStr, OsStr},
    fs, io,
    os::unix::{ffi::OsStrExt, fs::MetadataExt},
    path::{Path, PathBuf},
};

/// Reasons for a refusal, as they appear in [`Outcome::failed`]. The interface translates them.
pub const PROTECTED_PATH: &str = "Protected system path";
pub const CHANGED: &str = "Changed since it was shown";
pub const HOLDS_VOLUME: &str = "Contains a mounted volume";

const PROTECTED: [&str; 21] = [
    "/",
    "/Applications",
    "/Library",
    "/Users",
    "/Users/Shared",
    "/Volumes",
    "/bin",
    "/cores",
    "/dev",
    "/etc",
    "/opt",
    "/private",
    "/private/etc",
    "/private/tmp",
    "/private/var",
    "/sbin",
    "/tmp",
    "/usr",
    "/usr/local",
    "/var",
    "/home",
];
const PROTECTED_TREES: [&str; 5] = ["/System", "/bin", "/sbin", "/usr/bin", "/usr/lib"];

pub fn is_protected(path: &str, home: &str) -> bool {
    let path = normalize(path);
    let home = normalize(home);
    PROTECTED.contains(&path.as_str())
        || PROTECTED_TREES.iter().any(|t| Path::new(&path).starts_with(t))
        || Path::new(&home).starts_with(&path)
        || path == format!("{home}/Library")
}

/// Paths that are gone, and failures with a message.
#[derive(Default, Debug, PartialEq)]
pub struct Outcome {
    pub gone: Vec<String>,
    pub failed: Vec<(String, String)>,
}

/// Hands every permitted path to `remove`.
///
/// The parent folder is resolved first, so a symbolic link cannot disguise a protected place. The item itself is
/// not resolved: removing a link removes the link.
pub fn remove_allowed(paths: &[String], home: &str, remove: impl Fn(&Path) -> io::Result<()>) -> Outcome {
    let mut out = Outcome::default();
    for path in paths {
        let clean = normalize(path);
        let target = Path::new(&clean);
        let resolved = target
            .parent()
            .and_then(|p| fs::canonicalize(p).ok())
            .zip(target.file_name())
            .map(|(p, name)| p.join(name).to_string_lossy().into_owned());
        if is_protected(&clean, home) || resolved.is_some_and(|r| is_protected(&r, home)) {
            out.failed.push((clean, PROTECTED_PATH.into()));
            continue;
        }
        match fs::symlink_metadata(target).and_then(|_| remove(target)) {
            Ok(()) => out.gone.push(clean),
            Err(e) if e.kind() == io::ErrorKind::NotFound => out.gone.push(clean),
            Err(e) => out.failed.push((clean, e.to_string())),
        }
    }
    out
}

/// Tells whether a path still leads to the same item as before.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Identity {
    device: u64,
    inode: u64,
}

/// `None` when nothing is there. A symbolic link is an item of its own.
pub fn identity(path: &Path) -> Option<Identity> {
    fs::symlink_metadata(path).ok().map(|m| Identity { device: m.dev(), inode: m.ino() })
}

/// Deletes an item for good, not by way of the Trash. Only for use with [`remove_allowed`], after the user agreed.
///
/// `shown` is the identity from before the question: whatever took the place of the item since then stays. Links are
/// removed and never followed, also inside of folders.
pub fn permanently(path: &Path, shown: Option<Identity>) -> io::Result<()> {
    let is_folder = fs::symlink_metadata(path)?.is_dir();
    if shown.is_none() || identity(path) != shown {
        return Err(io::Error::other(CHANGED));
    }
    if !is_folder {
        return fs::remove_file(path);
    }
    // Deleting a folder would go on into a disk or network share that is mounted in it.
    if holds_volume(&fs::canonicalize(path)?, &mount_points()?) {
        return Err(io::Error::other(HOLDS_VOLUME));
    }
    fs::remove_dir_all(path)
}

pub fn holds_volume(folder: &Path, mounts: &[PathBuf]) -> bool {
    mounts.iter().any(|m| m.starts_with(folder))
}

fn mount_points() -> io::Result<Vec<PathBuf>> {
    // SAFETY: without a buffer the call only returns the number of file systems.
    let count = unsafe { libc::getfsstat(std::ptr::null_mut(), 0, libc::MNT_NOWAIT) };
    let room = usize::try_from(count).map_err(|_| io::Error::last_os_error())? + 8;
    let mut list: Vec<libc::statfs> = Vec::with_capacity(room);
    let bytes = (room * size_of::<libc::statfs>()) as libc::c_int;
    // SAFETY: the buffer has `bytes` bytes, and the call returns how many entries it has written.
    let count = unsafe { libc::getfsstat(list.as_mut_ptr(), bytes, libc::MNT_NOWAIT) };
    let count = usize::try_from(count).map_err(|_| io::Error::last_os_error())?;
    // SAFETY: as above, and never more than there is room for.
    unsafe { list.set_len(count.min(room)) };
    // SAFETY: the system ends the name with a zero.
    let name = |f: &libc::statfs| unsafe { CStr::from_ptr(f.f_mntonname.as_ptr()) }.to_bytes().to_vec();
    Ok(list.iter().map(|f| PathBuf::from(OsStr::from_bytes(&name(f)))).collect())
}
