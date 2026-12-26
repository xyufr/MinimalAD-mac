//! Cleaning up: scanning categories of junk, and moving what the user confirmed to the Trash.
use crate::{
    disk,
    shell::{app, App},
};
use minimalad_cleaner::{confirmed, Category, Findings, Scan};
use minimalad_core::{fmt, time, Lang, K};
use minimalad_disk::delete;
use minimalad_platform_macos::{dialog, files, on_main, process};
use std::{
    collections::{HashMap, HashSet},
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, Ordering::Relaxed},
        Arc,
    },
    time::{Duration, Instant},
};

#[derive(Clone, PartialEq, Debug)]
pub enum Act {
    Scan,
    Stop,
    Select(Category),
    /// Shows or hides the files of a category.
    Files(Category),
    Reveal(PathBuf),
    Clean,
    OpenTrash,
}

/// What happened to one category.
#[derive(Clone, PartialEq, Debug, Default)]
pub struct Moved {
    pub files: u64,
    pub bytes: u64,
    pub kept: u64,
}

pub struct State {
    pub found: HashMap<Category, Findings>,
    pub selected: HashSet<Category>,
    pub open: Option<Category>,
    pub done: Vec<(Category, Moved)>,
    pub stopped: bool,
    pub cancel: Option<Arc<AtomicBool>>,
    /// What is going on now.
    pub progress: String,
}

impl Default for State {
    fn default() -> Self {
        Self {
            found: HashMap::new(),
            selected: Category::ALL.into_iter().filter(|c| c.selected_by_default()).collect(),
            open: None,
            done: Vec::new(),
            stopped: false,
            cancel: None,
            progress: String::new(),
        }
    }
}

impl State {
    /// Frees the findings when nothing runs. The choice of categories stays.
    pub fn clear(&mut self) {
        if self.cancel.is_none() {
            *self = Self { selected: std::mem::take(&mut self.selected), ..Self::default() };
        }
    }

    /// The Trash itself is emptied in Finder, which asks first.
    pub fn is_cleanable(&self, c: Category) -> bool {
        c != Category::Trash && self.found.get(&c).is_some_and(|f| !f.cancelled && f.bytes > 0)
    }

    /// Categories without anything to free are left out, and `is_cleanable` never takes what is not shown.
    /// Those of unknown size stay: not scanned yet, stopped, or not readable.
    pub fn is_shown(&self, c: Category) -> bool {
        self.found.get(&c).is_none_or(|f| f.bytes > 0 || f.cancelled || f.is_unreadable())
    }

    pub fn chosen(&self) -> Vec<Category> {
        Category::ALL.into_iter().filter(|&c| self.selected.contains(&c) && self.is_cleanable(c)).collect()
    }

    pub fn bytes(&self, list: &[Category]) -> u64 {
        list.iter().filter_map(|c| self.found.get(c)).map(|f| f.bytes).sum()
    }

    pub fn total(&self) -> Moved {
        self.done.iter().fold(Moved::default(), |a, (_, b)| Moved {
            files: a.files + b.files,
            bytes: a.bytes + b.bytes,
            kept: a.kept + b.kept,
        })
    }
}

/// Name, description and warning of a category.
pub fn texts(c: Category) -> (K, K, Option<K>) {
    match c {
        Category::Temp => (K::CleanupName_userTemp, K::CleanupDesc_userTemp, None),
        Category::Caches => (K::CleanupName_userCaches, K::CleanupDesc_userCaches, None),
        Category::Logs => (K::CleanupName_userLogs, K::CleanupDesc_userLogs, None),
        Category::CrashReports => {
            (K::CleanupName_userCrashReports, K::CleanupDesc_userCrashReports, Some(K::CleanupWarning_userCrashReports))
        }
        Category::DerivedData => {
            (K::CleanupName_xcodeDerivedData, K::CleanupDesc_xcodeDerivedData, Some(K::CleanupWarning_xcodeDerivedData))
        }
        Category::Trash => (K::CleanupName_trash, K::CleanupDesc_trash, None),
    }
}

fn size(bytes: u64) -> String {
    fmt::file_size(bytes as i64)
}

fn count(n: u64) -> String {
    fmt::grouped(n as i64)
}

pub fn total_text(s: &State, lang: Lang) -> String {
    let t = s.total();
    let key = if s.stopped { K::CleanupStoppedFmt } else { K::CleanupDoneFmt };
    lang.tf(key, &[size(t.bytes).into(), count(t.files).into(), count(t.kept).into()])
}

fn look(c: Category, cancel: &AtomicBool, open_files: &HashSet<(u64, u64)>) -> Findings {
    let scan = Scan {
        now: time::now() as i64,
        // SAFETY: takes no arguments and cannot fail.
        uid: unsafe { libc::getuid() },
        open_files,
        cancel,
    };
    scan.run(&c.roots(&minimalad_config::home(), &std::env::temp_dir()))
}

impl App {
    pub(crate) fn clean(&self, act: Act) {
        match act {
            Act::Scan => self.scan_junk(Category::ALL.to_vec()),
            Act::Stop => {
                if let Some(cancel) = &self.model.borrow().clean.cancel {
                    cancel.store(true, Relaxed);
                }
            }
            Act::Select(c) => {
                let selected = &mut self.model.borrow_mut().clean.selected;
                if !selected.remove(&c) {
                    selected.insert(c);
                }
            }
            Act::Files(c) => {
                let open = &mut self.model.borrow_mut().clean.open;
                *open = if *open == Some(c) { None } else { Some(c) };
            }
            Act::Reveal(path) => dialog::reveal(&path),
            Act::OpenTrash => dialog::open_folder(&minimalad_config::home().join(".Trash")),
            Act::Clean => self.clean_selected(),
        }
        self.redraw_all();
    }

    pub(crate) fn cleanup_opened(&self) {
        let new = self.model.borrow().clean.found.is_empty();
        if new {
            self.scan_junk(Category::ALL.to_vec());
        }
    }

    /// Marks the page as busy. Returns `None` when it already is.
    fn begin_cleaning(&self, text: K) -> Option<(Arc<AtomicBool>, Lang)> {
        let mut m = self.model.borrow_mut();
        if m.clean.cancel.is_some() {
            return None;
        }
        let cancel = Arc::new(AtomicBool::new(false));
        m.clean.cancel = Some(cancel.clone());
        m.clean.progress = m.t(text).into();
        Some((cancel, m.lang()))
    }

    /// Only reads. Each category has its own thread, because they lie in different folders.
    fn scan_junk(&self, categories: Vec<Category>) {
        let Some((cancel, lang)) = self.begin_cleaning(K::CleanupScanning) else { return };
        if categories.len() == Category::ALL.len() {
            self.model.borrow_mut().clean.done.clear();
        }
        self.redraw_page();
        std::thread::spawn(move || {
            let open_files = process::open_files();
            std::thread::scope(|s| {
                for c in categories {
                    let (cancel, open_files) = (&cancel, &open_files);
                    s.spawn(move || {
                        let found = look(c, cancel, open_files);
                        on_main(move || {
                            let Some(app) = app() else { return };
                            {
                                let clean = &mut app.model.borrow_mut().clean;
                                let args =
                                    [lang.t(texts(c).0).into(), size(found.bytes).into(), count(found.files).into()];
                                clean.progress = lang.tf(K::CleanupScanningFmt, &args);
                                if !found.cancelled || !clean.found.contains_key(&c) {
                                    clean.found.insert(c, found);
                                }
                            }
                            app.redraw_all();
                        });
                    });
                }
            });
            let stopped = cancel.load(Relaxed);
            on_main(move || {
                let Some(app) = app() else { return };
                {
                    let mut m = app.model.borrow_mut();
                    m.clean.cancel = None;
                    if m.clean.done.is_empty() {
                        m.status = lang.t(if stopped { K::CleanupScanCancelled } else { K::CleanupScanDone }).into();
                    }
                }
                app.redraw_all();
            });
        });
    }

    fn clean_selected(&self) {
        let (chosen, question, lang) = {
            let m = self.model.borrow();
            let (lang, chosen) = (m.lang(), m.clean.chosen());
            if chosen.is_empty() || m.clean.cancel.is_some() {
                return;
            }
            let line = |c: &Category| {
                let f = &m.clean.found[c];
                let args = [lang.t(texts(*c).0).into(), size(f.bytes).into(), count(f.files).into()];
                lang.tf(K::CleanupConfirmLineFmt, &args)
            };
            let lines: Vec<String> = chosen.iter().map(line).collect();
            let args = [lines.join("\n").into(), size(m.clean.bytes(&chosen)).into()];
            let mut question = lang.tf(K::CleanupConfirmFmt, &args);
            for (name, _, warning) in chosen.iter().map(|c| texts(*c)) {
                if let Some(warning) = warning {
                    question += &format!("\n\n{}: {}", lang.t(name), lang.t(warning));
                }
            }
            (chosen, question, lang)
        };
        let buttons = [lang.t(K::DiskTrashAction), lang.t(K::ShotCancel)];
        if dialog::ask(self.mtm, lang.t(K::CleanupConfirmTitle), &question, &buttons, false) != 0 {
            return;
        }
        let Some((cancel, _)) = self.begin_cleaning(K::CleanupCleaning) else { return };
        let seen: Vec<(Category, Findings)> = {
            let mut m = self.model.borrow_mut();
            m.clean.done.clear();
            chosen.iter().filter_map(|&c| Some((c, m.clean.found.remove(&c)?))).collect()
        };
        std::thread::spawn(move || {
            for (c, seen) in &seen {
                let moved = move_category(*c, seen, &cancel, lang);
                let c = *c;
                on_main(move || {
                    if let Some(app) = app() {
                        app.model.borrow_mut().clean.done.push((c, moved));
                        app.redraw_all();
                    }
                });
            }
            let stopped = cancel.load(Relaxed);
            on_main(move || {
                let Some(app) = app() else { return };
                {
                    let mut m = app.model.borrow_mut();
                    (m.clean.cancel, m.clean.stopped) = (None, stopped);
                    m.status = total_text(&m.clean, lang);
                }
                // Shows what is really left, not what should be.
                let mut again = chosen;
                again.push(Category::Trash);
                app.scan_junk(again);
            });
        });
    }
}

/// Looks again right before moving anything, and only takes what the user has seen and what still qualifies.
fn move_category(c: Category, seen: &Findings, cancel: &AtomicBool, lang: Lang) -> Moved {
    let mut moved = Moved::default();
    let fresh = look(c, cancel, &process::open_files());
    if fresh.cancelled {
        return moved;
    }
    let home = disk::home();
    let mut told = Instant::now();
    for item in confirmed(seen, fresh) {
        if cancel.load(Relaxed) {
            break;
        }
        let path = item.path.to_string_lossy().into_owned();
        if delete::remove_allowed(&[path], &home, files::move_to_trash).failed.is_empty() {
            moved.files += item.files;
            moved.bytes += item.bytes;
        }
        if told.elapsed() > Duration::from_millis(150) {
            told = Instant::now();
            let args = [lang.t(texts(c).0).into(), size(moved.bytes).into(), count(moved.files).into()];
            let text = lang.tf(K::CleanupCleaningFmt, &args);
            on_main(move || {
                if let Some(app) = app() {
                    app.model.borrow_mut().clean.progress = text;
                    app.redraw_page();
                }
            });
        }
    }
    moved.kept = seen.files.saturating_sub(moved.files);
    moved
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_categories_are_neither_shown_nor_cleaned() {
        let mut s = State::default();
        assert!(Category::ALL.into_iter().all(|c| s.is_shown(c)), "nothing is known before the scan");
        let add = |s: &mut State, c, f| s.found.insert(c, f);
        add(&mut s, Category::Temp, Findings { recent: 5, denied: 2, ..Default::default() });
        add(&mut s, Category::Caches, Findings { files: 3, bytes: 10, ..Default::default() });
        // A file without content: selected by default, but it must not be removed unseen.
        add(&mut s, Category::Logs, Findings { files: 1, ..Default::default() });
        add(&mut s, Category::DerivedData, Findings { cancelled: true, ..Default::default() });
        add(&mut s, Category::Trash, Findings { denied: 1, locked: true, ..Default::default() });
        let shown: Vec<_> = Category::ALL.into_iter().filter(|&c| s.is_shown(c)).collect();
        assert_eq!(shown, [Category::Caches, Category::CrashReports, Category::DerivedData, Category::Trash]);
        assert_eq!(s.chosen(), [Category::Caches]);
    }
}
