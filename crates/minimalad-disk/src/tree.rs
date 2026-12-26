use std::{cmp::Ordering, collections::HashMap};

pub const NO_NODE: u32 = u32::MAX;
const DIRECTORY: u16 = 0x4000;
const DELETED: u16 = 0x8000;
pub(crate) const LENGTH: u16 = 0x3FFF;
/// Extension id of files without one. 0 is reserved for folders.
pub(crate) const NO_EXTENSION: u16 = 1;

/// 48 bytes per file or folder. Names share one byte pool; children form a linked list. No path is ever stored.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Node {
    pub size: i64,
    pub allocated: i64,
    pub parent: u32,
    pub first_child: u32,
    pub next_sibling: u32,
    pub(crate) name: u32,
    pub files: u32,
    pub folders: u32,
    pub modified: u32,
    pub(crate) flags: u16,
    pub(crate) ext: u16,
}

impl Node {
    pub(crate) fn new(parent: u32, name: (u32, u16), is_dir: bool, ext: u16, modified: i64) -> Self {
        Self {
            size: 0,
            allocated: 0,
            parent,
            first_child: NO_NODE,
            next_sibling: NO_NODE,
            name: name.0,
            files: u32::from(!is_dir),
            folders: u32::from(is_dir),
            modified: modified.clamp(0, i64::from(u32::MAX)) as u32,
            flags: name.1 | if is_dir { DIRECTORY } else { 0 },
            ext,
        }
    }
    pub fn is_dir(&self) -> bool {
        self.flags & DIRECTORY != 0
    }
    pub fn is_deleted(&self) -> bool {
        self.flags & DELETED != 0
    }
    pub fn items(&self) -> u64 {
        u64::from(self.files) + u64::from(self.folders)
    }
}

pub(crate) fn push_name(pool: &mut Vec<u8>, name: &[u8]) -> (u32, u16) {
    let name = &name[..name.len().min(LENGTH as usize)];
    match u32::try_from(pool.len()) {
        Ok(offset) if pool.len() + name.len() <= u32::MAX as usize => {
            pool.extend_from_slice(name);
            (offset, name.len() as u16)
        }
        _ => (0, 0),
    }
}

#[derive(Clone, PartialEq, Debug)]
pub struct Issue {
    pub path: String,
    pub reason: String,
    pub denied: bool,
}

#[derive(Clone, PartialEq, Debug)]
pub struct FileTypeStat {
    /// `.mp4`, or empty for files without an extension.
    pub ext: String,
    pub size: i64,
    pub allocated: i64,
    pub files: u64,
    pub percent: f64,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub enum SortColumn {
    Name,
    ParentPercent,
    Size,
    #[default]
    Allocated,
    Items,
    Files,
    Folders,
}

pub struct Tree {
    pub root_path: String,
    pub(crate) nodes: Vec<Node>,
    pub(crate) names: Vec<u8>,
    pub(crate) extensions: Vec<String>,
    pub issues: Vec<Issue>,
    pub issue_count: usize,
    pub cancelled: bool,
    pub seconds: f64,
}

impl Tree {
    pub const ROOT: u32 = 0;

    pub fn len(&self) -> usize {
        self.nodes.len()
    }

    pub fn is_empty(&self) -> bool {
        self.nodes.is_empty()
    }

    pub fn memory(&self) -> usize {
        self.nodes.capacity() * size_of::<Node>() + self.names.capacity()
    }

    /// `None` for indices that do not exist or were deleted.
    pub fn node(&self, i: u32) -> Option<&Node> {
        self.nodes.get(i as usize).filter(|n| !n.is_deleted())
    }

    pub fn root(&self) -> &Node {
        &self.nodes[0]
    }

    fn name_bytes(&self, n: &Node) -> &[u8] {
        let start = n.name as usize;
        self.names.get(start..start + (n.flags & LENGTH) as usize).unwrap_or(&[])
    }

    pub fn name(&self, i: u32) -> String {
        self.nodes.get(i as usize).map_or_else(String::new, |n| String::from_utf8_lossy(self.name_bytes(n)).into())
    }

    pub fn extension(&self, i: u32) -> &str {
        self.nodes.get(i as usize).and_then(|n| self.extensions.get(n.ext as usize)).map_or("", String::as_str)
    }

    pub fn children(&self, i: u32) -> impl Iterator<Item = u32> + '_ {
        let some = |c: u32| (c != NO_NODE).then_some(c);
        let first = self.node(i).and_then(|n| some(n.first_child));
        std::iter::successors(first, move |&c| some(self.nodes[c as usize].next_sibling))
    }

    fn ancestors(&self, i: u32) -> impl Iterator<Item = u32> + '_ {
        let parent = |i: u32| self.nodes.get(i as usize).map(|n| n.parent).filter(|&p| p != NO_NODE);
        std::iter::successors(parent(i), move |&p| parent(p))
    }

    pub fn is_inside(&self, i: u32, folder: u32) -> bool {
        self.ancestors(i).any(|a| a == folder)
    }

    /// Path below `from`; the node's own name when they are the same.
    pub fn relative_path(&self, i: u32, from: u32) -> String {
        let mut parts = vec![self.name(i)];
        if i != from {
            parts.extend(self.ancestors(i).take_while(|&a| a != from && a != Self::ROOT).map(|a| self.name(a)));
        }
        parts.reverse();
        parts.join("/")
    }

    pub fn path(&self, i: u32) -> String {
        if i == Self::ROOT {
            return self.root_path.clone();
        }
        format!("{}/{}", self.root_path.trim_end_matches('/'), self.relative_path(i, Self::ROOT))
    }

    /// The folder itself, or the folder of a file.
    pub fn scope(&self, i: u32) -> u32 {
        match self.node(i) {
            Some(n) if n.is_dir() => i,
            Some(n) if n.parent != NO_NODE => n.parent,
            _ => Self::ROOT,
        }
    }

    pub fn parent_percent(&self, i: u32) -> f64 {
        let Some(n) = self.node(i) else { return 0.0 };
        let Some(p) = self.node(n.parent) else { return 100.0 };
        let (part, whole) = if p.allocated > 0 { (n.allocated, p.allocated) } else { (n.size, p.size) };
        percent(part, whole)
    }

    pub fn sorted_children(&self, i: u32, column: SortColumn, ascending: bool) -> Vec<u32> {
        let mut list: Vec<u32> = self.children(i).collect();
        if column == SortColumn::Name {
            list.sort_by_cached_key(|&c| self.name(c).to_lowercase());
            if !ascending {
                list.reverse();
            }
            return list;
        }
        let by_allocated = self.node(i).is_some_and(|p| p.allocated > 0);
        let key = |c: u32| {
            let n = &self.nodes[c as usize];
            match column {
                SortColumn::Size => n.size,
                SortColumn::ParentPercent if !by_allocated => n.size,
                SortColumn::Items => n.items() as i64,
                SortColumn::Files => i64::from(n.files),
                SortColumn::Folders => i64::from(n.folders),
                _ => n.allocated,
            }
        };
        list.sort_by(|&a, &b| {
            let order = key(a).cmp(&key(b));
            let order = if ascending { order } else { order.reverse() };
            order.then_with(|| self.name_order(a, b))
        });
        list
    }

    fn name_order(&self, a: u32, b: u32) -> Ordering {
        let lower = |i: u32| self.name_bytes(&self.nodes[i as usize]).iter().map(u8::to_ascii_lowercase);
        lower(a).cmp(lower(b))
    }

    /// Visits every live file under `top`, skipping folders that `enter` rejects.
    fn walk(&self, top: u32, enter: impl Fn(&Node) -> bool, mut file: impl FnMut(u32, &Node)) {
        let mut stack = vec![top];
        while let Some(i) = stack.pop() {
            let Some(n) = self.node(i) else { continue };
            if !n.is_dir() {
                file(i, n);
            } else if enter(n) {
                stack.extend(self.children(i));
            }
        }
    }

    pub fn file_types(&self, scope: u32, limit: usize) -> Vec<FileTypeStat> {
        let scope = self.scope(scope);
        let mut totals = vec![(0i64, 0i64, 0u64); self.extensions.len()];
        let add = |_: u32, n: &Node| {
            let t = &mut totals[n.ext as usize];
            *t = (t.0 + n.size, t.1 + n.allocated, t.2 + 1);
        };
        self.walk(scope, |_| true, add);
        let whole = self.nodes[scope as usize].allocated;
        let mut stats: Vec<_> = totals
            .iter()
            .enumerate()
            .filter(|(_, t)| t.2 > 0)
            .map(|(i, t)| FileTypeStat {
                ext: self.extensions[i].clone(),
                size: t.0,
                allocated: t.1,
                files: t.2,
                percent: percent(t.1, whole),
            })
            .collect();
        stats.sort_by(|a, b| (b.allocated, b.files).cmp(&(a.allocated, a.files)).then_with(|| a.ext.cmp(&b.ext)));
        stats.truncate(limit);
        stats
    }

    /// The largest files under `scope` by allocated size, optionally of one extension or matching a name.
    pub fn largest_files(&self, scope: u32, ext: Option<&str>, query: &str, limit: usize) -> Vec<u32> {
        let wanted = match ext {
            None => None,
            Some("") => Some(NO_EXTENSION),
            Some(e) => match self.extensions.iter().skip(2).position(|x| x == e) {
                Some(i) => Some(i as u16 + 2),
                None => return Vec::new(),
            },
        };
        let query = query.trim().to_lowercase();
        let weight = |n: &Node| if n.allocated > 0 { n.allocated } else { n.size };
        // A min-heap of the best `limit` files. Folders smaller than its minimum cannot contain a better one.
        let mut heap = std::collections::BinaryHeap::with_capacity(limit + 1);
        let floor = std::cell::Cell::new(-1);
        let consider = |i: u32, n: &Node| {
            let w = weight(n);
            if w < floor.get() || wanted.is_some_and(|e| e != n.ext) || !self.matches(n, &query) {
                return;
            }
            heap.push(std::cmp::Reverse((w, n.size, i)));
            if heap.len() > limit {
                heap.pop();
                floor.set(heap.peek().map_or(-1, |r| r.0 .0));
            }
        };
        self.walk(self.scope(scope), |n| n.allocated.max(n.size) >= floor.get(), consider);
        heap.into_sorted_vec().into_iter().map(|r| r.0 .2).collect()
    }

    pub fn name_contains(&self, i: u32, lowercase_query: &str) -> bool {
        self.node(i).is_some_and(|n| self.matches(n, lowercase_query))
    }

    fn matches(&self, n: &Node, query: &str) -> bool {
        if query.is_empty() {
            return true;
        }
        let name = self.name_bytes(n);
        if query.is_ascii() {
            return name.windows(query.len()).any(|w| w.eq_ignore_ascii_case(query.as_bytes()));
        }
        String::from_utf8_lossy(name).to_lowercase().contains(query)
    }

    /// Unlinks everything below `i`, marks it deleted and returns the freed node slots.
    fn detach_children(&mut self, i: u32) -> Vec<u32> {
        let mut stack: Vec<u32> = self.children(i).collect();
        let mut freed = Vec::new();
        while let Some(c) = stack.pop() {
            stack.extend(self.children(c));
            let n = &mut self.nodes[c as usize];
            n.flags |= DELETED;
            n.first_child = NO_NODE;
            n.next_sibling = NO_NODE;
            freed.push(c);
        }
        self.nodes[i as usize].first_child = NO_NODE;
        freed
    }

    fn add_to_ancestors(&mut self, i: u32, size: i64, allocated: i64, files: i64, folders: i64) {
        let list: Vec<u32> = self.ancestors(i).collect();
        for a in list {
            let n = &mut self.nodes[a as usize];
            n.size = (n.size + size).max(0);
            n.allocated = (n.allocated + allocated).max(0);
            n.files = (i64::from(n.files) + files).max(0) as u32;
            n.folders = (i64::from(n.folders) + folders).max(0) as u32;
        }
    }

    /// Takes an item that is gone from disk out of the tree and out of the totals of its folders.
    pub fn mark_deleted(&mut self, i: u32) {
        let Some(&n) = self.node(i).filter(|_| i != Self::ROOT) else { return };
        self.detach_children(i);
        self.add_to_ancestors(i, -n.size, -n.allocated, -i64::from(n.files), -i64::from(n.folders));
        let previous = self.children(n.parent).take_while(|&c| c != i).last();
        match previous {
            Some(p) => self.nodes[p as usize].next_sibling = n.next_sibling,
            None => self.nodes[n.parent as usize].first_child = n.next_sibling,
        }
        let node = &mut self.nodes[i as usize];
        node.flags |= DELETED;
        node.next_sibling = NO_NODE;
    }

    /// Replaces a folder's contents with a fresh scan of it, reusing the old nodes' slots.
    pub fn replace_subtree(&mut self, i: u32, fresh: &Tree) {
        let Some(&old) = self.node(i).filter(|n| n.is_dir()) else { return };
        let free = self.detach_children(i);
        let mut known: HashMap<String, u16> =
            self.extensions.iter().enumerate().skip(1).map(|(id, e)| (e.clone(), id as u16)).collect();
        let extensions = &mut self.extensions;
        let ext_map: Vec<u16> = fresh
            .extensions
            .iter()
            .enumerate()
            .map(|(id, e)| if id == 0 { 0 } else { intern(extensions, &mut known, e) })
            .collect();
        let extra = (fresh.nodes.len() - 1).saturating_sub(free.len());
        let base = self.nodes.len() as u32;
        let map: Vec<u32> = std::iter::once(i).chain(free).chain(base..base + extra as u32).collect();
        let moved = |x: u32| if x == NO_NODE { NO_NODE } else { map[x as usize] };
        self.nodes.resize(self.nodes.len() + extra, old);
        for (k, n) in fresh.nodes.iter().enumerate().skip(1) {
            let (name, len) = push_name(&mut self.names, fresh.name_bytes(n));
            self.nodes[map[k] as usize] = Node {
                parent: moved(n.parent),
                first_child: moved(n.first_child),
                next_sibling: moved(n.next_sibling),
                name,
                flags: n.flags & !LENGTH | len,
                ext: ext_map[n.ext as usize],
                ..*n
            };
        }
        let new = fresh.nodes[0];
        self.nodes[i as usize] = Node {
            size: new.size,
            allocated: new.allocated,
            files: new.files,
            folders: new.folders,
            first_child: moved(new.first_child),
            ..old
        };
        self.add_to_ancestors(
            i,
            new.size - old.size,
            new.allocated - old.allocated,
            i64::from(new.files) - i64::from(old.files),
            i64::from(new.folders) - i64::from(old.folders),
        );
    }
}

fn percent(part: i64, whole: i64) -> f64 {
    if whole <= 0 {
        0.0
    } else {
        (part as f64 / whole as f64 * 100.0).clamp(0.0, 100.0)
    }
}

pub(crate) fn intern(list: &mut Vec<String>, known: &mut HashMap<String, u16>, ext: &str) -> u16 {
    if ext.is_empty() {
        return NO_EXTENSION;
    }
    if let Some(&id) = known.get(ext) {
        return id;
    }
    if list.len() >= u16::MAX as usize {
        return NO_EXTENSION;
    }
    let id = list.len() as u16;
    list.push(ext.into());
    known.insert(ext.into(), id);
    id
}

/// `.gz` for `a.tar.gz`; empty for dot files, long endings and endings with spaces.
pub fn extension_of(name: &str) -> String {
    let body = name.strip_prefix('.').unwrap_or(name);
    match body.rsplit_once('.') {
        Some((_, e)) if !e.is_empty() && e.chars().count() <= 16 && !e.contains(char::is_whitespace) => {
            format!(".{}", e.to_lowercase())
        }
        _ => String::new(),
    }
}

/// A stable color slot (0 to 15) for an extension.
pub fn palette_index(ext: &str) -> usize {
    if ext.is_empty() {
        return 1;
    }
    let hash =
        ext.bytes().fold(14_695_981_039_346_656_037u64, |h, b| (h ^ u64::from(b)).wrapping_mul(1_099_511_628_211));
    (hash % 16) as usize
}
