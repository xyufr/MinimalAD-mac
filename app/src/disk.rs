//! Disk usage: what was scanned, what is shown of it, and moving things to the Trash or deleting them.
use crate::{
    model::Tab,
    shell::{app, App},
};
use minimalad_core::{fmt, K};
use minimalad_disk::{delete, normalize, scan, FileTypeStat, Progress, ScanOptions, SortColumn, Tree, NO_NODE};
use minimalad_monitor::diagnostics;
use minimalad_platform_macos::{
    dialog,
    files::{self, Volume},
    on_main, on_main_after,
    permission::Permission,
};
use minimalad_ui::Rect;
use std::{
    cell::Cell,
    collections::{BTreeSet, HashMap, HashSet},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering::Relaxed},
        Arc, RwLock,
    },
    time::Duration,
};

#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub enum View {
    #[default]
    Tree,
    Files,
    Map,
}

#[derive(Clone, PartialEq, Debug)]
pub enum Act {
    /// Scans a folder, or the current one again.
    Scan(Option<String>),
    Places,
    Stop,
    RescanFolder(u32),
    View(View),
    Select(u32),
    Expand(u32),
    /// Shows all children of a folder that has very many.
    ShowAll(u32),
    Sort(SortColumn),
    Type(Option<String>),
    /// Shows files or the map of this folder.
    Scope(u32),
    Mark(u32),
    ClearMarks,
    Reveal(u32),
    CopyPath(u32),
    Locate(u32),
    /// One item, or everything that is marked.
    Trash(Option<u32>),
    /// The same, without the Trash.
    Erase(Option<u32>),
    Issues,
    FullDiskAccess,
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub struct Row {
    pub node: u32,
    pub depth: u32,
    /// This row stands for so many more children of `node`.
    pub more: usize,
}

/// A list that scrolls inside of the page. The page sets its place while drawing.
#[derive(Default)]
pub struct List {
    pub offset: Cell<f64>,
    pub place: Cell<Rect>,
    pub content: Cell<f64>,
}

impl List {
    fn scroll(&self, by: f64) {
        self.offset.set((self.offset.get() + by).clamp(0.0, (self.content.get() - self.place.get().h).max(0.0)));
    }

    /// Moves just enough to show a part.
    fn show(&self, top: f64, height: f64) {
        let low = top + height - self.place.get().h;
        self.offset.set(self.offset.get().min(top).max(low).max(0.0));
    }
}

const FIRST_CHILDREN: usize = 1500;
const MOST_FILES: usize = 250;
const MOST_TYPES: usize = 120;
/// Seconds after leaving the page until the scan is freed.
const KEEP: u64 = 30;

#[derive(Default)]
pub struct State {
    pub volumes: Vec<Volume>,
    pub target: String,
    pub tree: Option<Arc<RwLock<Tree>>>,
    pub cancel: Option<Arc<AtomicBool>>,
    pub progress: Option<Progress>,
    pub removing: bool,
    /// The next scan keeps the message that is shown, which says why something could not be deleted.
    pub keep_status: bool,
    pub view: View,
    pub selected: u32,
    pub scope: u32,
    expanded: HashSet<u32>,
    uncapped: HashSet<u32>,
    pub sort: SortColumn,
    pub ascending: bool,
    pub query: String,
    pub ext: Option<String>,
    pub marked: BTreeSet<u32>,
    pub show_issues: bool,
    pub rows: Vec<Row>,
    pub types: Vec<FileTypeStat>,
    pub files: Vec<u32>,
    /// Main list and side list.
    pub lists: [List; 2],
    /// Counts changes of the tree and of what is derived from it.
    pub version: u64,
    visit: u64,
}

impl State {
    pub fn is_busy(&self) -> bool {
        self.cancel.is_some() || self.removing
    }

    pub fn is_expanded(&self, i: u32) -> bool {
        self.expanded.contains(&i)
    }

    /// Shows a new scan.
    pub fn set_tree(&mut self, tree: Tree) {
        self.tree = Some(Arc::new(RwLock::new(tree)));
        (self.selected, self.scope) = (Tree::ROOT, Tree::ROOT);
        self.expanded.clear();
        self.uncapped.clear();
        self.marked.clear();
        self.ext = None;
        self.lists.iter().for_each(|l| l.offset.set(0.0));
        self.rebuild();
    }

    pub fn clear(&mut self) {
        let keep = std::mem::take(self);
        (self.volumes, self.target, self.view, self.version) = (keep.volumes, keep.target, keep.view, keep.version + 1);
    }

    pub fn rebuild(&mut self) {
        self.version += 1;
        self.rows.clear();
        let Some(tree) = self.tree.clone() else { return };
        let tree = tree.read().unwrap();
        let query = self.query.trim().to_lowercase();
        // Depth first with an own stack: folders can be nested very deeply.
        let mut stack = vec![(Tree::ROOT, 0, 0)];
        while let Some((node, depth, more)) = stack.pop() {
            if more > 0 {
                self.rows.push(Row { node, depth, more });
                continue;
            }
            let open = node == Tree::ROOT || self.expanded.contains(&node);
            if node != Tree::ROOT {
                self.rows.push(Row { node, depth: depth - 1, more: 0 });
            }
            if !open {
                continue;
            }
            let mut children = tree.sorted_children(node, self.sort, self.ascending);
            if !query.is_empty() {
                children.retain(|&c| tree.name_contains(c, &query));
            }
            let all = children.len();
            if !self.uncapped.contains(&node) && all > FIRST_CHILDREN {
                children.truncate(FIRST_CHILDREN);
                stack.push((node, depth, all - FIRST_CHILDREN));
            }
            stack.extend(children.into_iter().rev().map(|c| (c, depth + 1, 0)));
        }
    }

    /// The folder whose files and types are shown.
    pub fn shown_folder(&self, tree: &Tree) -> u32 {
        let i = if self.view == View::Tree { self.selected } else { self.scope };
        match tree.node(i) {
            Some(n) if n.is_dir() => i,
            Some(n) if n.parent != NO_NODE => n.parent,
            _ => Tree::ROOT,
        }
    }

    fn locate(&mut self, i: u32) {
        if let Some(tree) = self.tree.clone() {
            let tree = tree.read().unwrap();
            let mut up = tree.node(i).map_or(NO_NODE, |n| n.parent);
            while let Some(n) = tree.node(up) {
                self.expanded.insert(up);
                self.uncapped.insert(up);
                up = n.parent;
            }
        }
        (self.view, self.selected) = (View::Tree, i);
        self.query.clear();
        self.rebuild();
        self.show_selected();
    }

    fn show_selected(&self) {
        let at = match self.view {
            View::Tree => self.rows.iter().position(|r| r.node == self.selected && r.more == 0),
            View::Files => self.files.iter().position(|&f| f == self.selected),
            View::Map => None,
        };
        if let Some(at) = at {
            self.lists[0].show(at as f64 * crate::views::disk_page::ROW, crate::views::disk_page::ROW);
        }
    }

    /// Changes of what is shown. Returns `false` for actions that need the system.
    pub fn apply(&mut self, act: &Act) -> bool {
        let Some(tree) = self.tree.clone() else { return false };
        let is_dir = |i: u32| tree.read().unwrap().node(i).is_some_and(minimalad_disk::Node::is_dir);
        match act {
            Act::View(v) => {
                if *v != View::Tree && self.view == View::Tree {
                    self.scope = self.shown_folder(&tree.read().unwrap());
                }
                self.view = *v;
                self.lists[0].offset.set(0.0);
            }
            // A second click on a folder of the map goes into it.
            &Act::Select(i) if self.view == View::Map && self.selected == i && is_dir(i) => self.scope = i,
            &Act::Select(i) => self.selected = i,
            &Act::Expand(i) => {
                if !self.expanded.remove(&i) {
                    self.expanded.insert(i);
                }
                self.rebuild();
            }
            &Act::ShowAll(i) => {
                self.uncapped.insert(i);
                self.rebuild();
            }
            &Act::Sort(column) => {
                self.ascending = if self.sort == column { !self.ascending } else { column == SortColumn::Name };
                self.sort = column;
                self.rebuild();
            }
            Act::Type(ext) => {
                self.ext = if self.ext == *ext { None } else { ext.clone() };
                if self.ext.is_some() && self.view != View::Files {
                    self.scope = self.shown_folder(&tree.read().unwrap());
                    self.view = View::Files;
                }
                self.lists[0].offset.set(0.0);
            }
            &Act::Scope(i) => (self.scope, self.selected) = (i, i),
            &Act::Mark(i) => {
                if !self.marked.remove(&i) && !self.is_protected(i) {
                    self.marked.insert(i);
                }
            }
            Act::ClearMarks => self.marked.clear(),
            &Act::Locate(i) => self.locate(i),
            Act::Issues => self.show_issues = !self.show_issues,
            _ => return false,
        }
        true
    }

    /// Arrow keys: up and down move, left and right close and open folders.
    pub fn key(&mut self, code: u16) -> bool {
        const LEFT: u16 = 123;
        const RIGHT: u16 = 124;
        const DOWN: u16 = 125;
        const UP: u16 = 126;
        if self.view == View::Map || !(LEFT..=UP).contains(&code) {
            return false;
        }
        let list: Vec<u32> = match self.view {
            View::Files => self.files.clone(),
            _ => self.rows.iter().filter(|r| r.more == 0).map(|r| r.node).collect(),
        };
        let at = list.iter().position(|&n| n == self.selected);
        match code {
            UP | DOWN => {
                let next = match at {
                    None => 0,
                    Some(i) if code == UP => i.saturating_sub(1),
                    Some(i) => (i + 1).min(list.len().saturating_sub(1)),
                };
                self.selected = list.get(next).copied().unwrap_or(self.selected);
            }
            _ if self.view == View::Tree => {
                let Some(tree) = self.tree.clone() else { return false };
                let node = tree.read().unwrap().node(self.selected).copied();
                let open = self.expanded.contains(&self.selected);
                match node {
                    Some(n) if n.is_dir() && open != (code == RIGHT) => {
                        self.apply(&Act::Expand(self.selected));
                    }
                    Some(n) if code == LEFT && n.parent != NO_NODE && n.parent != Tree::ROOT => {
                        self.selected = n.parent;
                    }
                    _ => {}
                }
            }
            _ => return false,
        }
        self.show_selected();
        true
    }

    pub fn scroll(&self, by: f64, at: (f64, f64)) -> bool {
        let list = self.lists.iter().find(|l| l.place.get().contains(at) && l.content.get() > l.place.get().h);
        if let Some(l) = list {
            l.scroll(-by);
        }
        list.is_some()
    }

    pub fn path(&self, i: u32) -> String {
        self.tree.as_ref().map(|t| t.read().unwrap().path(i)).unwrap_or_default()
    }

    pub fn is_protected(&self, i: u32) -> bool {
        i == Tree::ROOT || delete::is_protected(&self.path(i), &home())
    }

    /// The items without those that lie inside of another one, with path and size.
    fn chosen(&self, items: &[u32]) -> Vec<(u32, String, i64)> {
        let Some(tree) = &self.tree else { return Vec::new() };
        let tree = tree.read().unwrap();
        let inside = |i: u32| items.iter().any(|&o| o != i && tree.is_inside(i, o));
        let ok = |i: &&u32| tree.node(**i).is_some() && !inside(**i) && !self.is_protected(**i);
        items.iter().filter(ok).map(|&i| (i, tree.path(i), weight(&tree, i))).collect()
    }

    /// Takes items that are gone out of everything that is shown.
    pub fn forget(&mut self, gone: &[u32]) {
        let Some(tree) = self.tree.clone() else { return };
        let mut t = tree.write().unwrap();
        gone.iter().for_each(|&i| t.mark_deleted(i));
        self.drop_stale(&t);
        drop(t);
        self.rebuild();
    }

    fn drop_stale(&mut self, t: &Tree) {
        self.marked.retain(|&i| t.node(i).is_some());
        self.expanded.retain(|&i| t.node(i).is_some());
        self.files.retain(|&i| t.node(i).is_some());
        for i in [&mut self.selected, &mut self.scope] {
            if t.node(*i).is_none() {
                *i = Tree::ROOT;
            }
        }
    }

    /// Puts a fresh scan of a folder in the place of the old one.
    pub fn replace(&mut self, folder: u32, fresh: &Tree) {
        let Some(tree) = self.tree.clone() else { return };
        let mut t = tree.write().unwrap();
        // Slots of old nodes are used again, so nothing may refer to them.
        let stale = |i: u32| i != folder && t.is_inside(i, folder);
        self.marked.retain(|&i| !stale(i));
        self.expanded.retain(|&i| !stale(i));
        self.uncapped.retain(|&i| !stale(i));
        self.files.clear();
        for i in [&mut self.selected, &mut self.scope] {
            if stale(*i) {
                *i = folder;
            }
        }
        t.replace_subtree(folder, fresh);
        self.drop_stale(&t);
        drop(t);
        self.rebuild();
    }

    pub fn marked_size(&self) -> i64 {
        let Some(tree) = &self.tree else { return 0 };
        let tree = tree.read().unwrap();
        self.marked.iter().map(|&i| weight(&tree, i)).sum()
    }

    /// What the lists beside the tree need.
    #[allow(clippy::type_complexity)]
    fn derived_input(&self) -> Option<(Arc<RwLock<Tree>>, u32, Option<String>, String)> {
        let tree = self.tree.clone()?;
        let folder = self.shown_folder(&tree.read().unwrap());
        Some((tree, folder, self.ext.clone(), self.query.clone()))
    }

    /// Calculates types and largest files here instead of in the background.
    pub fn derive_now(&mut self) {
        if let Some((tree, folder, ext, query)) = self.derived_input() {
            let tree = tree.read().unwrap();
            self.types = tree.file_types(folder, MOST_TYPES);
            self.files = tree.largest_files(folder, ext.as_deref(), &query, MOST_FILES);
        }
    }
}

pub fn weight(tree: &Tree, i: u32) -> i64 {
    tree.node(i).map_or(0, |n| if n.allocated > 0 { n.allocated } else { n.size })
}

pub fn home() -> String {
    minimalad_config::home().to_string_lossy().into_owned()
}

impl App {
    pub(crate) fn disk_opened(&self) {
        let mut m = self.model.borrow_mut();
        m.disk.visit += 1;
        m.disk.volumes = files::volumes();
        if m.disk.target.is_empty() {
            m.disk.target = home();
        }
    }

    /// Frees the scan when the page stays closed for a while.
    pub(crate) fn disk_left(&self) {
        let visit = {
            let mut m = self.model.borrow_mut();
            m.disk.visit += 1;
            if m.disk.tree.is_none() && m.disk.cancel.is_none() {
                return;
            }
            m.disk.visit
        };
        on_main_after(Duration::from_secs(KEEP), move || {
            let Some(app) = app() else { return };
            let mut m = app.model.borrow_mut();
            // While something is being moved, its result still belongs to this tree.
            if m.disk.visit == visit && !m.disk.removing {
                if let Some(cancel) = &m.disk.cancel {
                    cancel.store(true, Relaxed);
                }
                m.disk.clear();
                drop(m);
                app.tidy_soon();
            }
        });
    }

    pub(crate) fn disk(&self, act: Act) {
        let before = self.model.borrow().disk.derived_input().map(|(_, folder, ext, query)| (folder, ext, query));
        if self.model.borrow_mut().disk.apply(&act) {
            let after = self.model.borrow().disk.derived_input().map(|(_, folder, ext, query)| (folder, ext, query));
            if before != after {
                self.derive_disk();
            }
            return self.redraw_page();
        }
        match act {
            Act::Scan(path) => {
                let path = path.unwrap_or_else(|| self.model.borrow().disk.target.clone());
                self.scan_disk(normalize(&path), None);
            }
            Act::RescanFolder(i) => {
                let path = self.model.borrow().disk.path(i);
                self.scan_disk(path, Some(i).filter(|&i| i != Tree::ROOT));
            }
            Act::Stop => {
                if let Some(cancel) = &self.model.borrow().disk.cancel {
                    cancel.store(true, Relaxed);
                }
            }
            Act::Places => self.choose_place(),
            Act::Reveal(i) => dialog::reveal(Path::new(&self.model.borrow().disk.path(i))),
            Act::CopyPath(i) => {
                dialog::copy_text(&self.model.borrow().disk.path(i));
                self.say(K::DiskPathCopied, "");
            }
            Act::Trash(item) => self.remove_disk_items(item, false),
            Act::Erase(item) => self.remove_disk_items(item, true),
            Act::FullDiskAccess => Permission::FullDiskAccess.open_settings(),
            _ => {}
        }
    }

    fn choose_place(&self) {
        let lang = self.model.borrow().lang();
        let home = PathBuf::from(home());
        let mut places: Vec<PathBuf> = vec![home.clone()];
        places.extend(["Downloads", "Desktop", "Documents", "Library"].map(|f| home.join(f)));
        places.extend(["/Applications".into(), "/".into()]);
        let titles: Vec<String> = places
            .iter()
            .map(|p| if *p == home { lang.t(K::DiskHomeFolder).into() } else { p.to_string_lossy().into_owned() })
            .collect();
        let mut entries: Vec<Option<&str>> = titles.iter().map(|t| Some(t.as_str())).collect();
        entries.extend([None, Some(lang.t(K::DiskChooseFolder))]);
        let path = match self.choose(&entries) {
            Some(i) if i < places.len() => Some(places.swap_remove(i)),
            Some(_) => dialog::choose_folder(self.mtm, lang.t(K::DiskPlaces), &home),
            None => None,
        };
        if let Some(path) = path {
            self.scan_disk(normalize(&path.to_string_lossy()), None);
        }
    }

    pub(crate) fn search_disk(&self, query: String) {
        {
            let mut m = self.model.borrow_mut();
            if m.disk.query == query {
                return;
            }
            m.disk.query = query;
            m.disk.lists[0].offset.set(0.0);
            m.disk.rebuild();
        }
        self.derive_disk();
        self.redraw_page();
    }

    /// Fills the lists of types and large files in the background.
    fn derive_disk(&self) {
        let (input, version) = {
            let mut m = self.model.borrow_mut();
            m.disk.version += 1;
            (m.disk.derived_input(), m.disk.version)
        };
        let Some((tree, folder, ext, query)) = input else { return };
        std::thread::spawn(move || {
            let (types, files) = {
                let tree = tree.read().unwrap();
                let files = tree.largest_files(folder, ext.as_deref(), &query, MOST_FILES);
                (tree.file_types(folder, MOST_TYPES), files)
            };
            on_main(move || {
                let Some(app) = app() else { return };
                {
                    let mut m = app.model.borrow_mut();
                    if m.disk.version != version {
                        return;
                    }
                    (m.disk.types, m.disk.files) = (types, files);
                }
                app.redraw_page();
            });
        });
    }

    /// Scans in the background. With `folder` only this part of the current tree is replaced.
    fn scan_disk(&self, path: String, folder: Option<u32>) {
        let cancel = Arc::new(AtomicBool::new(false));
        {
            let mut m = self.model.borrow_mut();
            if m.disk.removing {
                return;
            }
            if let Some(old) = m.disk.cancel.replace(cancel.clone()) {
                old.store(true, Relaxed);
            }
            m.disk.progress = None;
            if folder.is_none() {
                m.disk.target.clone_from(&path);
                // Freed first, so that two trees never need memory at once.
                m.disk.tree = None;
                m.disk.rebuild();
            }
        }
        self.redraw_page();
        std::thread::spawn(move || {
            let current = {
                let cancel = cancel.clone();
                move |app: &App| app.model.borrow().disk.cancel.as_ref().is_some_and(|c| Arc::ptr_eq(c, &cancel))
            };
            let report = {
                let current = current.clone();
                move |p: Progress| {
                    let current = current.clone();
                    on_main(move || {
                        if let Some(app) = app().filter(|a| current(a)) {
                            app.model.borrow_mut().disk.progress = Some(p);
                            app.redraw_page();
                        }
                    });
                }
            };
            let options = ScanOptions {
                excludes: minimalad_disk::default_excludes(&path),
                threads: std::thread::available_parallelism().map_or(4, usize::from),
                cancel: &cancel,
                progress: Some(&report),
            };
            let result = scan(&path, options);
            if let Ok(tree) = &result {
                diagnostics::scanned(tree.root().items());
            }
            on_main(move || {
                let Some(app) = app().filter(|a| current(a)) else { return };
                app.scan_done(&path, folder, result);
            });
        });
    }

    fn scan_done(&self, path: &str, folder: Option<u32>, result: std::io::Result<Tree>) {
        let mut m = self.model.borrow_mut();
        (m.disk.cancel, m.disk.progress) = (None, None);
        m.disk.volumes = files::volumes();
        let kept = std::mem::take(&mut m.disk.keep_status).then(|| m.status.clone());
        match result {
            Err(e) => {
                m.status = m.lang().tf(K::DiskDeleteFailedFmt, &[e.to_string().into()]);
            }
            Ok(tree) => {
                let count = fmt::grouped(i64::from(tree.root().files));
                let size = fmt::file_size(weight(&tree, Tree::ROOT));
                m.status = if tree.cancelled {
                    m.lang().tf(K::DiskScanCancelledFmt, &[path.into(), count.into()])
                } else {
                    let seconds = format!("{:.1}", tree.seconds);
                    m.lang().tf(K::DiskScanDoneFmt, &[path.into(), seconds.into(), count.into(), size.into()])
                };
                match folder {
                    // A part of a folder must not replace the whole.
                    Some(i) if !tree.cancelled => m.disk.replace(i, &tree),
                    Some(_) => {}
                    None => m.disk.set_tree(tree),
                }
            }
        }
        if let Some(status) = kept {
            m.status = status;
        }
        drop(m);
        self.derive_disk();
        self.redraw_all();
    }

    /// Asks, then moves items to the Trash or, with `erase`, deletes them for good.
    fn remove_disk_items(&self, item: Option<u32>, erase: bool) {
        let listed = if erase { 20 } else { 8 };
        let (items, question, lang) = {
            let m = self.model.borrow();
            if m.disk.is_busy() {
                return;
            }
            let wanted: Vec<u32> = item.map_or_else(|| m.disk.marked.iter().copied().collect(), |i| vec![i]);
            let items = m.disk.chosen(&wanted);
            if items.is_empty() {
                return;
            }
            let line = |(_, path, size): &(u32, String, i64)| format!("• {path} ({})", fmt::file_size(*size));
            let mut lines: Vec<String> = items.iter().take(listed).map(line).collect();
            if items.len() > listed {
                lines.push(format!("• … +{}", items.len() - listed));
            }
            let total = fmt::file_size(items.iter().map(|i| i.2).sum());
            let args = [items.len().into(), total.into(), lines.join("\n").into()];
            let question = m.lang().tf(if erase { K::DiskPermConfirmFmt } else { K::DiskTrashConfirmFmt }, &args);
            (items, question, m.lang())
        };
        // What the user agrees to is what is there now, not what may take its place while the question is open.
        let shown: HashMap<PathBuf, _> =
            items.iter().map(|i| normalize(&i.1).into()).map(|p: PathBuf| (p.clone(), delete::identity(&p))).collect();
        let agreed = if erase {
            let (title, action) = (lang.t(K::DiskPermConfirmTitle), lang.t(K::DiskPermAction));
            dialog::confirm_destructive(self.mtm, title, &question, action, lang.t(K::ShotCancel))
        } else {
            let buttons = [lang.t(K::DiskTrashAction), lang.t(K::ShotCancel)];
            dialog::ask(self.mtm, lang.t(K::DiskTrashConfirmTitle), &question, &buttons, false) == 0
        };
        if !agreed {
            return;
        }
        self.model.borrow_mut().disk.removing = true;
        self.redraw_page();
        std::thread::spawn(move || {
            let paths: Vec<String> = items.iter().map(|i| i.1.clone()).collect();
            let out = if erase {
                delete::remove_allowed(&paths, &home(), |p| delete::permanently(p, shown.get(p).copied().flatten()))
            } else {
                delete::remove_allowed(&paths, &home(), files::move_to_trash)
            };
            on_main(move || {
                let Some(app) = app() else { return };
                let (gone, left): (Vec<_>, Vec<_>) = items.iter().partition(|i| out.gone.contains(&normalize(&i.1)));
                let size = fmt::file_size(gone.iter().map(|i| i.2).sum());
                let (count, failed) = (gone.len().to_string(), out.failed.len().to_string());
                let gone: Vec<u32> = gone.iter().map(|i| i.0).collect();
                {
                    let mut m = app.model.borrow_mut();
                    m.disk.removing = false;
                    m.disk.forget(&gone);
                    m.disk.volumes = files::volumes();
                    m.status = match out.failed.first() {
                        None => m.lang().tf(K::DiskDeletedFmt, &[count.into(), size.into()]),
                        Some((_, why)) if gone.is_empty() => {
                            let why = refusal(why).map_or(why.as_str(), |k| m.lang().t(k));
                            m.lang().tf(K::DiskDeleteFailedFmt, &[why.into()])
                        }
                        Some(_) => m.lang().tf(K::DiskDeletePartialFmt, &[count.into(), size.into(), failed.into()]),
                    };
                }
                app.derive_disk();
                app.redraw_all();
                // A folder that could not be deleted as a whole may have lost a part.
                let folders: Vec<_> = left.iter().filter(|i| Path::new(&i.1).is_dir()).collect();
                if erase && !folders.is_empty() {
                    app.model.borrow_mut().disk.keep_status = true;
                    app.disk(if let [one] = folders[..] { Act::RescanFolder(one.0) } else { Act::Scan(None) });
                }
            });
        });
    }

    /// The menu of an item.
    pub(crate) fn disk_menu(&self, i: u32) {
        self.disk_select(i);
        let (lang, dir, protected, marked, busy) = {
            let m = self.model.borrow();
            let dir = m.disk.tree.as_ref().is_some_and(|t| t.read().unwrap().node(i).is_some_and(|n| n.is_dir()));
            (m.lang(), dir, m.disk.is_protected(i), m.disk.marked.contains(&i), m.disk.is_busy())
        };
        let mark = if marked { K::DiskQueueRemove } else { K::DiskQueueAdd };
        let mut entries = vec![(K::DiskReveal, Act::Reveal(i)), (K::DiskCopyPath, Act::CopyPath(i))];
        if self.model.borrow().disk.view != View::Tree {
            entries.push((K::DiskLocateInTree, Act::Locate(i)));
        }
        if dir && !busy {
            entries.push((K::DiskRescanFolder, Act::RescanFolder(i)));
        }
        if !protected && !busy {
            entries.extend([(mark, Act::Mark(i)), (K::DiskMoveToTrash, Act::Trash(Some(i)))]);
            entries.push((K::DiskDeletePermanently, Act::Erase(Some(i))));
        }
        let titles: Vec<_> = entries.iter().map(|e| Some(lang.t(e.0))).collect();
        if let Some((_, act)) = self.choose(&titles).and_then(|c| entries.into_iter().nth(c)) {
            self.disk(act);
        }
    }

    fn disk_select(&self, i: u32) {
        if self.model.borrow().disk.selected != i {
            self.disk(Act::Select(i));
        }
    }

    pub(crate) fn on_disk_page(&self) -> bool {
        self.model.borrow().tab == Tab::Disk
    }
}

fn refusal(reason: &str) -> Option<K> {
    match reason {
        delete::PROTECTED_PATH => Some(K::DiskProtectedHint),
        delete::CHANGED => Some(K::DiskChanged),
        delete::HOLDS_VOLUME => Some(K::DiskHoldsVolume),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    /// A small folder tree in the temporary folder.
    fn sample(name: &str) -> (PathBuf, State) {
        let root = std::env::temp_dir().join(format!("minimalad-test-{name}-{}", std::process::id()));
        for (path, size) in [("a/x.bin", 90_000), ("a/deep/y.log", 50_000), ("b/z.bin", 20_000), ("c.txt", 5_000)] {
            let path = root.join(path);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, vec![1u8; size]).unwrap();
        }
        let mut s = State::default();
        s.set_tree(read(&root));
        s.derive_now();
        (root, s)
    }

    fn read(root: &Path) -> Tree {
        let cancel = AtomicBool::new(false);
        let options = ScanOptions { excludes: HashSet::new(), threads: 2, cancel: &cancel, progress: None };
        scan(&fs::canonicalize(root).unwrap().to_string_lossy(), options).unwrap()
    }

    fn names(s: &State) -> Vec<String> {
        let t = s.tree.as_ref().unwrap().read().unwrap();
        s.rows.iter().map(|r| format!("{}{}", " ".repeat(r.depth as usize), t.name(r.node))).collect()
    }

    fn find(s: &State, name: &str) -> u32 {
        let t = s.tree.as_ref().unwrap().read().unwrap();
        (0..t.len() as u32).find(|&i| t.node(i).is_some() && t.name(i) == name).unwrap()
    }

    #[test]
    fn rows_views_and_keys() {
        let (_, mut s) = sample("rows");
        assert_eq!(names(&s), ["a", "b", "c.txt"]);
        let a = find(&s, "a");
        s.apply(&Act::Expand(a));
        assert_eq!(names(&s), ["a", " x.bin", " deep", "b", "c.txt"]);
        s.apply(&Act::Sort(SortColumn::Name));
        assert_eq!(names(&s), ["a", " deep", " x.bin", "b", "c.txt"]);

        s.apply(&Act::Select(a));
        const LEFT: u16 = 123;
        const RIGHT: u16 = 124;
        const DOWN: u16 = 125;
        assert!(s.key(LEFT) && !s.is_expanded(a));
        assert!(s.key(RIGHT) && s.is_expanded(a));
        assert!(s.key(DOWN) && s.selected == find(&s, "deep"));
        assert!(s.key(LEFT) && s.selected == a, "a closed folder goes to its parent");

        s.apply(&Act::Type(Some(".bin".into())));
        s.derive_now();
        assert_eq!((s.view, s.scope), (View::Files, a));
        assert_eq!(s.files, [find(&s, "x.bin")]);
        s.apply(&Act::Type(Some(".bin".into())));
        assert_eq!(s.ext, None, "a second click removes the filter");

        let y = find(&s, "y.log");
        s.apply(&Act::Locate(y));
        assert!(s.view == View::Tree && s.selected == y && names(&s).contains(&"  y.log".to_string()));
        s.query = "Z".into();
        s.rebuild();
        assert!(s.rows.is_empty(), "the filter also applies to folders");
    }

    #[test]
    fn marks_and_changes() {
        let (root, mut s) = sample("marks");
        let [a, x, b] = ["a", "x.bin", "b"].map(|n| find(&s, n));
        s.apply(&Act::Mark(Tree::ROOT));
        assert!(s.marked.is_empty(), "the scanned folder itself cannot be marked");
        for i in [a, x, b] {
            s.apply(&Act::Mark(i));
        }
        let chosen: Vec<u32> = s.chosen(&[a, x, b]).into_iter().map(|c| c.0).collect();
        assert_eq!(chosen, [a, b], "what lies inside of a marked folder goes with it");

        s.apply(&Act::Select(x));
        s.forget(&[a]);
        assert_eq!(names(&s), ["b", "c.txt"]);
        assert!(s.selected == Tree::ROOT && s.marked == BTreeSet::from([b]));

        fs::write(root.join("b/new.dat"), vec![1u8; 70_000]).unwrap();
        s.apply(&Act::Select(b));
        s.replace(b, &read(&root.join("b")));
        s.apply(&Act::Expand(b));
        assert_eq!(names(&s), ["b", " new.dat", " z.bin", "c.txt"]);
    }
}
