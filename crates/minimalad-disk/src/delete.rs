//! Which paths may be removed at all. The removal itself is done by a function that the caller supplies, so these
//! rules can be tested without anything that could delete a file.
use crate::normalize;
use std::{fs, io, path::Path};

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
            out.failed.push((clean, "Protected system path".into()));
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
