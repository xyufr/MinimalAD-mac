//! Finds recreatable files in a few well-known folders of the user and explains what was kept and why.
//! This crate only reads. It produces the list that the user confirms; nothing here removes anything.
use std::{
    collections::HashSet,
    ffi::OsStr,
    fs, io,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    sync::atomic::{AtomicBool, Ordering::Relaxed},
};

/// Files changed or created within this time are always kept.
pub const ONE_DAY: i64 = 24 * 60 * 60;

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum Category {
    Temp,
    Caches,
    Logs,
    CrashReports,
    DerivedData,
    Trash,
}

impl Category {
    pub const ALL: [Self; 6] =
        [Self::Temp, Self::Caches, Self::Logs, Self::CrashReports, Self::DerivedData, Self::Trash];

    /// Only recreatable files and old logs are selected without the user asking for it.
    pub fn selected_by_default(self) -> bool {
        matches!(self, Self::Temp | Self::Caches | Self::Logs)
    }

    pub fn roots(self, home: &Path, temp: &Path) -> Vec<Root> {
        let root = |path: PathBuf| Root { path, min_age: ONE_DAY, together: true, exclude: &[], own_only: false };
        match self {
            Self::Temp => [temp.to_path_buf(), "/private/tmp".into()]
                .into_iter()
                .map(|p| Root { own_only: true, ..root(p) })
                .collect(),
            Self::Caches => vec![Root {
                exclude: &[
                    "com.apple.Safari",
                    "com.apple.nsurlsessiond",
                    "com.apple.bird",
                    "CloudKit",
                    "FamilyCircle",
                    "GeoServices",
                    "PassKit",
                    "com.minimalad.mac",
                    "com.xyufr.MinimalAD",
                ],
                ..root(home.join("Library/Caches"))
            }],
            Self::Logs => vec![Root {
                together: false,
                exclude: &["DiagnosticReports", "CoreSimulator"],
                ..root(home.join("Library/Logs"))
            }],
            Self::CrashReports => {
                vec![Root { together: false, ..root(home.join("Library/Logs/DiagnosticReports")) }]
            }
            Self::DerivedData => vec![root(home.join("Library/Developer/Xcode/DerivedData"))],
            Self::Trash => vec![Root { min_age: 0, together: false, ..root(home.join(".Trash")) }],
        }
    }
}

#[derive(Clone, PartialEq, Debug)]
pub struct Root {
    pub path: PathBuf,
    pub min_age: i64,
    /// A folder directly under the root is kept as a whole if anything in it is recent, in use or unreadable.
    pub together: bool,
    pub exclude: &'static [&'static str],
    pub own_only: bool,
}

/// A file, or a whole folder of a root that is kept together.
#[derive(Clone, PartialEq, Debug)]
pub struct Candidate {
    pub path: Box<Path>,
    pub files: u64,
    /// What removing it frees. Files with other hard links free nothing.
    pub bytes: u64,
    /// Identity at the time of the scan, to notice a replaced file later.
    pub id: (u64, u64),
}

#[derive(Clone, PartialEq, Debug, Default)]
pub struct Findings {
    pub candidates: Vec<Candidate>,
    pub files: u64,
    pub bytes: u64,
    pub recent: u64,
    pub in_use: u64,
    pub denied: u64,
    pub links: u64,
    pub cancelled: bool,
    /// A whole folder of the category could not be opened, so its size is not known.
    pub locked: bool,
}

impl Findings {
    /// Nothing is known, which is not the same as nothing being there.
    pub fn is_unreadable(&self) -> bool {
        self.locked && self.files == 0
    }
}

/// What may be removed: the candidates of a fresh scan that the user has already seen, and that are still the same
/// files. Anything new, replaced, used or changed since then stays.
pub fn confirmed(seen: &Findings, fresh: Findings) -> Vec<Candidate> {
    let known: HashSet<_> = seen.candidates.iter().map(|c| (&c.path, c.id)).collect();
    fresh.candidates.into_iter().filter(|c| known.contains(&(&c.path, c.id))).collect()
}

pub struct Scan<'a> {
    /// Seconds since 1970.
    pub now: i64,
    pub uid: u32,
    /// Device and inode of every file that a program has open.
    pub open_files: &'a HashSet<(u64, u64)>,
    pub cancel: &'a AtomicBool,
}

impl Scan<'_> {
    pub fn run(&self, roots: &[Root]) -> Findings {
        let mut found = Findings::default();
        for root in roots {
            self.visit(root, &mut found);
        }
        found.candidates.sort_by_key(|c| std::cmp::Reverse(c.bytes));
        found.candidates.shrink_to_fit();
        found.files = found.candidates.iter().map(|c| c.files).sum();
        found.bytes = found.candidates.iter().map(|c| c.bytes).sum();
        found.cancelled = self.cancel.load(Relaxed);
        found
    }

    fn visit(&self, root: &Root, found: &mut Findings) {
        match fs::symlink_metadata(&root.path) {
            Ok(m) if m.is_symlink() => found.links += 1,
            Ok(m) if m.is_dir() => {}
            Err(e) if e.kind() == io::ErrorKind::PermissionDenied => found.denied += 1,
            _ => return,
        }
        let cutoff = self.now - root.min_age;
        let excluded = |name: &OsStr| root.exclude.iter().any(|e| name == *e);
        let denied = found.denied;
        let entries = open(&root.path, found);
        found.locked |= found.denied > denied;
        for entry in entries.into_iter().flatten() {
            let Some((entry, meta)) = read(entry, found) else { continue };
            if self.cancel.load(Relaxed) {
                return;
            }
            if excluded(&entry.file_name()) || root.own_only && meta.uid() != self.uid {
                continue;
            }
            if meta.is_symlink() {
                found.links += 1;
            } else if !meta.is_dir() {
                self.take(&entry, &meta, cutoff, found);
            } else if root.together {
                self.visit_together(entry.path(), &meta, cutoff, found);
            } else {
                self.walk(entry.path(), found, |_| {}, |entry, meta, found| self.take(entry, meta, cutoff, found));
            }
        }
    }

    fn visit_together(&self, top: PathBuf, meta: &fs::Metadata, cutoff: i64, found: &mut Findings) {
        let denied = found.denied;
        let (mut files, mut bytes, mut used) = (0, 0, false);
        let newest = std::cell::Cell::new(changed(meta));
        let see = |m: &fs::Metadata| newest.set(newest.get().max(changed(m)));
        self.walk(top.clone(), found, see, |_, m, _| {
            files += 1;
            bytes += freed(m);
            used |= self.open_files.contains(&id(m));
            see(m);
        });
        // An empty folder frees nothing, and a running app may still expect it.
        if files == 0 || self.cancel.load(Relaxed) {
        } else if newest.get() > cutoff {
            found.recent += files;
        } else if found.denied > denied {
            found.denied += files; // what cannot be read could be recent
        } else if used {
            found.in_use += files;
        } else {
            found.candidates.push(Candidate { path: top.into(), files, bytes, id: id(meta) });
        }
    }

    fn take(&self, entry: &fs::DirEntry, meta: &fs::Metadata, cutoff: i64, found: &mut Findings) {
        if changed(meta) > cutoff {
            found.recent += 1;
        } else if self.open_files.contains(&id(meta)) {
            found.in_use += 1;
        } else {
            found.candidates.push(Candidate { path: entry.path().into(), files: 1, bytes: freed(meta), id: id(meta) });
        }
    }

    /// Visits everything below `top` without following links. Holds no more than the folders still to visit, because
    /// caches can have a million files.
    fn walk(
        &self,
        top: PathBuf,
        found: &mut Findings,
        on_folder: impl Fn(&fs::Metadata),
        mut on_file: impl FnMut(&fs::DirEntry, &fs::Metadata, &mut Findings),
    ) {
        let mut stack = vec![top];
        while let Some(folder) = stack.pop() {
            for entry in open(&folder, found).into_iter().flatten() {
                let Some((entry, meta)) = read(entry, found) else { continue };
                if self.cancel.load(Relaxed) {
                    return;
                }
                if meta.is_symlink() {
                    found.links += 1;
                } else if meta.is_dir() {
                    on_folder(&meta);
                    stack.push(entry.path());
                } else {
                    on_file(&entry, &meta, found);
                }
            }
        }
    }
}

fn id(meta: &fs::Metadata) -> (u64, u64) {
    (meta.dev(), meta.ino())
}

/// What removing a file frees: nothing while it has other hard links.
fn freed(meta: &fs::Metadata) -> u64 {
    if meta.nlink() > 1 {
        0
    } else {
        meta.len()
    }
}

/// The later of modification and creation: unpacked files can carry an old modification date.
fn changed(meta: &fs::Metadata) -> i64 {
    let created = meta.created().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok());
    meta.mtime().max(created.map_or(0, |d| d.as_secs() as i64))
}

/// Opens a folder, and counts it when that is not allowed.
fn open(folder: &Path, found: &mut Findings) -> Option<fs::ReadDir> {
    fs::read_dir(folder).inspect_err(|e| found.denied += u64::from(e.kind() != io::ErrorKind::NotFound)).ok()
}

/// Reads what an entry is, and counts it when that is not allowed.
fn read(entry: io::Result<fs::DirEntry>, found: &mut Findings) -> Option<(fs::DirEntry, fs::Metadata)> {
    let entry = entry.ok()?;
    match entry.metadata() {
        Ok(meta) => Some((entry, meta)),
        Err(e) => {
            found.denied += u64::from(e.kind() != io::ErrorKind::NotFound);
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        os::unix::fs::symlink,
        time::{Duration, SystemTime},
    };

    #[test]
    fn respects_age_folders_links_and_open_files() {
        let base = std::env::temp_dir().join(format!("minimalad-test-clean-{}", std::process::id()));
        let (dir, outside) = (base.join("root"), base.join("outside"));
        for d in ["mixed", "old", "busy", "empty"] {
            fs::create_dir_all(dir.join(d)).unwrap();
        }
        fs::create_dir_all(&outside).unwrap();
        let old = SystemTime::now() - Duration::from_secs(48 * 3600);
        let write = |path: PathBuf, size: usize, is_old: bool| {
            fs::write(&path, vec![1; size]).unwrap();
            if is_old {
                // Moving the modification date before the creation date also moves the creation date.
                fs::File::options().write(true).open(&path).unwrap().set_modified(old).unwrap();
            }
        };
        write(dir.join("old.tmp"), 1024, true);
        write(dir.join("recent.tmp"), 512, false);
        write(dir.join("mixed/a"), 256, true);
        write(dir.join("mixed/b"), 256, false);
        write(dir.join("old/a"), 100, true);
        write(dir.join("old/b"), 200, true);
        write(dir.join("busy/a"), 300, true);
        write(dir.join("skipped"), 300, true);
        write(outside.join("keep"), 9, true);
        symlink(outside.join("keep"), dir.join("link")).unwrap();
        symlink(&outside, dir.join("old/link")).unwrap();
        for d in ["mixed", "old", "busy"] {
            fs::File::open(dir.join(d)).unwrap().set_modified(old).unwrap();
        }

        let busy = fs::metadata(dir.join("busy/a")).unwrap();
        let open_files = HashSet::from([(busy.dev(), busy.ino())]);
        let now = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).unwrap().as_secs() as i64;
        let cancel = AtomicBool::new(false);
        let scan = Scan { now, uid: fs::metadata(&dir).unwrap().uid(), open_files: &open_files, cancel: &cancel };
        let mut root =
            Root { path: dir.clone(), min_age: ONE_DAY, together: true, exclude: &["skipped"], own_only: true };
        let f = scan.run(std::slice::from_ref(&root));
        let paths: Vec<_> = f.candidates.iter().map(|c| c.path.to_path_buf()).collect();
        assert_eq!(paths, [dir.join("old.tmp"), dir.join("old")]);
        assert_eq!((f.files, f.bytes, f.recent, f.in_use, f.links, f.denied), (3, 1324, 3, 1, 2, 0));

        root.together = false;
        let f = scan.run(std::slice::from_ref(&root));
        assert_eq!((f.files, f.bytes, f.recent, f.in_use), (4, 1580, 2, 1));

        let not_mine = Scan { uid: scan.uid + 1, ..scan };
        assert_eq!(not_mine.run(std::slice::from_ref(&root)).candidates, []);
        root.path = dir.join("link");
        assert_eq!(not_mine.run(&[root]).candidates, []);
    }

    #[test]
    fn a_locked_folder_is_not_an_empty_one() {
        use std::os::unix::fs::PermissionsExt;
        let base = std::env::temp_dir().join(format!("minimalad-test-locked-{}", std::process::id()));
        for d in ["locked", "empty", "used"] {
            fs::create_dir_all(base.join(d)).unwrap();
        }
        for d in ["locked", "used"] {
            fs::write(base.join(d).join("file"), "x").unwrap();
        }
        let mode = |m| fs::set_permissions(base.join("locked"), fs::Permissions::from_mode(m)).unwrap();
        let uid = fs::metadata(&base).unwrap().uid();
        let scan = Scan { now: i64::MAX / 2, uid, open_files: &HashSet::new(), cancel: &AtomicBool::new(false) };
        let root = |d: &str| Root { path: base.join(d), min_age: 0, together: false, exclude: &[], own_only: true };
        mode(0);
        let locked = scan.run(&[root("locked")]);
        let both = scan.run(&[root("locked"), root("used")]);
        mode(0o700);
        assert!(locked.is_unreadable() && locked.denied == 1);
        assert!(both.locked && both.files == 1 && !both.is_unreadable(), "what is known is shown");
        for d in ["empty", "missing", "locked"] {
            assert!(!scan.run(&[root(d)]).is_unreadable(), "{d}");
        }
        fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn only_removes_what_was_shown_and_did_not_change() {
        let item = |name: &str, inode| Candidate { path: Path::new(name).into(), files: 1, bytes: 1, id: (1, inode) };
        let seen = Findings { candidates: vec![item("/a", 1), item("/b", 2), item("/c", 3)], ..Default::default() };
        // "/a" was replaced, "/c" is in use or gone by now, and "/d" is new.
        let fresh = Findings { candidates: vec![item("/a", 9), item("/b", 2), item("/d", 4)], ..Default::default() };
        assert_eq!(confirmed(&seen, fresh), [item("/b", 2)]);
    }

    #[test]
    fn roots_stay_in_known_places() {
        let home = Path::new("/Users/tester");
        for category in Category::ALL {
            for root in category.roots(home, Path::new("/private/var/folders/x/T")) {
                let known = root.path.starts_with(home) || root.path.starts_with("/private");
                assert!(known && root.path != home, "{root:?}");
                assert_eq!(root.min_age, if category == Category::Trash { 0 } else { ONE_DAY });
            }
        }
    }
}
