//! Work-stealing scanner. Every folder is a task, so one huge folder does not leave the other threads idle.
//! `getattrlistbulk` returns names, sizes and dates of many entries per system call instead of one `stat` each.
use crate::tree::{extension_of, intern, push_name, Issue, Node, Tree, LENGTH, NO_NODE};
use std::{
    collections::{HashMap, HashSet},
    ffi::{CStr, CString},
    io,
    sync::{
        atomic::{AtomicBool, AtomicI64, AtomicU64, Ordering::Relaxed},
        Mutex,
    },
    time::{Duration, Instant},
};

const MAX_ISSUES: usize = 600;

#[derive(Clone, Debug, Default)]
pub struct Progress {
    pub files: u64,
    pub folders: u64,
    pub size: i64,
    pub allocated: i64,
    pub issues: u64,
    pub path: String,
    /// Allocated bytes found so far in each folder directly under the root, largest first.
    pub top: Vec<(String, i64)>,
}

pub struct ScanOptions<'a> {
    pub excludes: HashSet<String>,
    pub threads: usize,
    pub cancel: &'a AtomicBool,
    pub progress: Option<&'a (dyn Fn(Progress) + Sync)>,
}

/// Collapses `.`, `..`, double and trailing slashes without touching the file system.
pub fn normalize(path: &str) -> String {
    let mut parts: Vec<&str> = Vec::new();
    for part in path.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            p => parts.push(p),
        }
    }
    format!("/{}", parts.join("/"))
}

/// Other volumes, and the places where macOS shows the same files a second time.
pub fn default_excludes(root: &str) -> HashSet<String> {
    let root = normalize(root);
    let mut set: HashSet<String> = mount_points().into_iter().filter(|m| *m != root && m != "/").collect();
    if root == "/" {
        set.extend(["/dev", "/Volumes", "/net", "/home"].map(String::from));
        let duplicates = ["Data", "VM", "Preboot", "Update", "Hardware", "xarts", "iSCPreboot", "BaseSystem"];
        set.extend(duplicates.map(|v| format!("/System/Volumes/{v}")));
    }
    set
}

fn mount_points() -> Vec<String> {
    static LOCK: Mutex<()> = Mutex::new(());
    let _guard = LOCK.lock().unwrap();
    let mut list = std::ptr::null_mut();
    // SAFETY: getmntinfo points `list` at `count` entries in storage it owns and reuses on the next call. The lock
    // keeps other threads of this module from calling it before the names are copied.
    unsafe {
        let count = libc::getmntinfo(&mut list, libc::MNT_NOWAIT).max(0) as usize;
        if count == 0 || list.is_null() {
            return Vec::new();
        }
        std::slice::from_raw_parts(list, count)
            .iter()
            .map(|m| CStr::from_ptr(m.f_mntonname.as_ptr()).to_string_lossy().into_owned())
            .collect()
    }
}

/// One entry of a folder.
struct Entry<'a> {
    name: &'a [u8],
    kind: Kind,
    modified: i64,
    size: i64,
    allocated: i64,
    links: u32,
    inode: u64,
    device: i32,
    error: i32,
}

#[derive(PartialEq, Clone, Copy)]
enum Kind {
    Dir,
    Link,
    Other,
}

struct Fd(i32);
impl Drop for Fd {
    fn drop(&mut self) {
        // SAFETY: the descriptor was opened by `read_dir` and is closed only here.
        unsafe { libc::close(self.0) };
    }
}

/// From <sys/attr.h>; the libc crate does not export it.
const ATTR_CMN_ERROR: u32 = 0x2000_0000;
const COMMON: u32 = libc::ATTR_CMN_RETURNED_ATTRS
    | libc::ATTR_CMN_NAME
    | libc::ATTR_CMN_DEVID
    | libc::ATTR_CMN_OBJTYPE
    | libc::ATTR_CMN_MODTIME
    | libc::ATTR_CMN_FILEID
    | ATTR_CMN_ERROR;
const FILE: u32 = libc::ATTR_FILE_LINKCOUNT | libc::ATTR_FILE_ALLOCSIZE | libc::ATTR_FILE_DATALENGTH;

/// Calls `each` for every entry of the folder at `path`. Links are never followed, not even `path` itself.
fn read_dir(path: &str, buffer: &mut Vec<u64>, mut each: impl FnMut(Entry)) -> io::Result<()> {
    let c_path = CString::new(path)?;
    let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC | libc::O_NONBLOCK;
    // SAFETY: `c_path` is a valid C string for the duration of the call.
    let fd = unsafe { libc::open(c_path.as_ptr(), flags) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let fd = Fd(fd);
    buffer.resize(1 << 14, 0); // 128 KB, aligned to 8 bytes
                               // SAFETY: attrlist is plain old data.
    let mut attrs: libc::attrlist = unsafe { std::mem::zeroed() };
    attrs.bitmapcount = libc::ATTR_BIT_MAP_COUNT;
    attrs.commonattr = COMMON;
    attrs.fileattr = FILE;
    loop {
        // SAFETY: the kernel writes at most the given number of bytes into `buffer`, which we own.
        let count = unsafe {
            libc::getattrlistbulk(
                fd.0,
                (&raw mut attrs).cast(),
                buffer.as_mut_ptr().cast(),
                buffer.len() * 8,
                libc::FSOPT_PACK_INVAL_ATTRS as u64,
            )
        };
        if count == 0 {
            return Ok(());
        }
        if count < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: any initialized `u64` slice is valid as bytes.
        let bytes = unsafe { std::slice::from_raw_parts(buffer.as_ptr().cast::<u8>(), buffer.len() * 8) };
        let mut at = 0;
        for _ in 0..count {
            let Some(length) = field::<4>(bytes, at).map(|b| u32::from_ne_bytes(b) as usize) else { break };
            let Some(record) = bytes.get(at..at + length).filter(|r| !r.is_empty()) else { break };
            if let Some(entry) = parse(record) {
                each(entry);
            }
            at += length;
        }
    }
}

fn field<const N: usize>(bytes: &[u8], at: usize) -> Option<[u8; N]> {
    bytes.get(at..at + N)?.try_into().ok()
}

/// With FSOPT_PACK_INVAL_ATTRS every requested attribute has a fixed place, in this order:
/// length, returned set, error, name reference, device, type, modification time, file id, then the file attributes.
fn parse(r: &[u8]) -> Option<Entry<'_>> {
    const NAME: usize = 28;
    let u32_at = |at| field::<4>(r, at).map(u32::from_ne_bytes);
    let i64_at = |at| field::<8>(r, at).map(i64::from_ne_bytes);
    let returned = (u32_at(4)?, u32_at(16)?);
    let name_at = NAME.checked_add_signed(i32::from_ne_bytes(field(r, NAME)?) as isize)?;
    let name_len = u32_at(NAME + 4)? as usize;
    let name = r.get(name_at..name_at + name_len.saturating_sub(1))?;
    let error = if returned.0 & ATTR_CMN_ERROR != 0 { u32_at(24)? as i32 } else { 0 };
    // vnode types from <sys/vnode.h>: VDIR = 2, VLNK = 5.
    let kind = match u32_at(40)? {
        2 => Kind::Dir,
        5 => Kind::Link,
        _ => Kind::Other,
    };
    let has = |bit: u32| kind != Kind::Dir && returned.1 & bit != 0;
    Some(Entry {
        name,
        kind,
        device: u32_at(36)? as i32,
        modified: i64_at(44)?,
        inode: i64_at(60)? as u64,
        links: if has(libc::ATTR_FILE_LINKCOUNT) { u32_at(68)? } else { 1 },
        allocated: if has(libc::ATTR_FILE_ALLOCSIZE) { i64_at(72)? } else { 0 },
        size: if has(libc::ATTR_FILE_DATALENGTH) { i64_at(80)? } else { 0 },
        error,
    })
}

/// A list in pieces of fixed size. It grows without copying, and the merge can free it piece by piece.
struct Pieces<T> {
    list: Vec<Vec<T>>,
    len: usize,
}

const PIECE: usize = 1 << 13;

impl<T> Default for Pieces<T> {
    fn default() -> Self {
        Self { list: Vec::new(), len: 0 }
    }
}

impl<T: Copy> Pieces<T> {
    fn push(&mut self, value: T) {
        if self.len.is_multiple_of(PIECE) {
            self.list.push(Vec::with_capacity(PIECE));
        }
        self.list[self.len / PIECE].push(value);
        self.len += 1;
    }

    fn extend(&mut self, mut values: &[T]) {
        while !values.is_empty() {
            if self.len.is_multiple_of(PIECE) {
                self.list.push(Vec::with_capacity(PIECE));
            }
            let (now, later) = values.split_at(values.len().min(PIECE - self.len % PIECE));
            self.list[self.len / PIECE].extend_from_slice(now);
            self.len += now.len();
            values = later;
        }
    }

    fn get_mut(&mut self, i: usize) -> &mut T {
        &mut self.list[i / PIECE][i % PIECE]
    }
}

/// Results of one worker thread. Node references carry the worker number in their upper bits until the merge.
#[derive(Default)]
struct Arena {
    nodes: Pieces<Node>,
    names: Pieces<u8>,
    extensions: Vec<String>,
    known: HashMap<String, u16>,
    folders: Vec<Folder>,
    issues: Vec<Issue>,
    buffer: Vec<u64>,
}

struct Folder {
    id: u32,
    first_child: u32,
    size: i64,
    allocated: i64,
    files: u32,
}

const WORKER_SHIFT: u32 = 26;
const LOCAL: u32 = (1 << WORKER_SHIFT) - 1;
const MAX_THREADS: usize = 60;
const ROOT_ID: u32 = NO_NODE - 1;
/// Folders directly under the root beyond this number share the last counter of the live view.
const TOP: usize = 256;

struct Scanner<'a> {
    options: ScanOptions<'a>,
    arenas: Vec<Mutex<Arena>>,
    hard_links: Mutex<HashSet<(i32, u64)>>,
    files: AtomicU64,
    folders: AtomicU64,
    size: AtomicI64,
    allocated: AtomicI64,
    issues: AtomicU64,
    top: Mutex<Vec<String>>,
    top_sizes: Vec<AtomicI64>,
    last_report: Mutex<Instant>,
}

impl Scanner<'_> {
    fn visit<'s>(&'s self, scope: &rayon::Scope<'s>, path: String, id: u32, top: Option<usize>) {
        if self.options.cancel.load(Relaxed) {
            return;
        }
        let worker = rayon::current_thread_index().unwrap_or(0);
        // Only this thread uses this arena while the scan runs, so the lock is never contended.
        let mut guard = self.arenas[worker].lock().unwrap();
        let arena = &mut *guard;
        let mut buffer = std::mem::take(&mut arena.buffer);
        let tag = (worker as u32) << WORKER_SHIFT;
        let mut folder = Folder { id, first_child: NO_NODE, size: 0, allocated: 0, files: 0 };
        let mut subfolders: Vec<(String, u32)> = Vec::new();
        let join = |name: &str| if path == "/" { format!("/{name}") } else { format!("{path}/{name}") };
        let mut last = NO_NODE;
        let mut found_issues = 0;

        let result = read_dir(&path, &mut buffer, |e| {
            let name = String::from_utf8_lossy(e.name);
            let is_dir = e.kind == Kind::Dir;
            if is_dir && self.options.excludes.contains(&join(&name)) {
                return;
            }
            if e.error != 0 {
                found_issues += 1;
                add_issue(&mut arena.issues, join(&name), &io::Error::from_raw_os_error(e.error));
                return;
            }
            let local = arena.nodes.len as u32;
            if local >= LOCAL {
                return; // 67 million entries on one thread
            }
            let ext = if is_dir { 0 } else { intern(&mut arena.extensions, &mut arena.known, &extension_of(&name)) };
            let mut name_at = (0, 0);
            let kept = &e.name[..e.name.len().min(LENGTH as usize)];
            if arena.names.len + kept.len() <= u32::MAX as usize {
                name_at = (arena.names.len as u32, kept.len() as u16);
                arena.names.extend(kept);
            }
            let mut node = Node::new(id, name_at, is_dir, ext, e.modified);
            if is_dir {
                subfolders.push((join(&name), tag | local));
            } else {
                // Links have no size of their own here; every further name of a hard-linked file counts as zero.
                let counted = e.kind == Kind::Other
                    && (e.links <= 1 || self.hard_links.lock().unwrap().insert((e.device, e.inode)));
                if counted {
                    node.size = e.size.max(0);
                    node.allocated = e.allocated.max(0);
                }
                folder.size += node.size;
                folder.allocated += node.allocated;
                folder.files += 1;
            }
            arena.nodes.push(node);
            if last == NO_NODE {
                folder.first_child = tag | local;
            } else {
                arena.nodes.get_mut(last as usize).next_sibling = tag | local;
            }
            last = local;
        });
        if let Err(e) = result {
            if e.kind() != io::ErrorKind::NotFound {
                found_issues += 1;
                add_issue(&mut arena.issues, path.clone(), &e);
            }
        }

        self.files.fetch_add(u64::from(folder.files), Relaxed);
        self.folders.fetch_add(1, Relaxed);
        self.size.fetch_add(folder.size, Relaxed);
        self.allocated.fetch_add(folder.allocated, Relaxed);
        self.issues.fetch_add(found_issues, Relaxed);
        if let Some(t) = top {
            self.top_sizes[t].fetch_add(folder.allocated, Relaxed);
        }
        arena.folders.push(folder);
        arena.buffer = buffer;
        drop(guard);

        if top.is_none() {
            *self.top.lock().unwrap() =
                subfolders.iter().take(TOP).map(|(p, _)| p.rsplit('/').next().unwrap_or("").into()).collect();
        }
        self.report(&path);
        for (i, (path, id)) in subfolders.into_iter().enumerate() {
            let top = Some(top.unwrap_or(i.min(TOP - 1)));
            scope.spawn(move |scope| self.visit(scope, path, id, top));
        }
    }

    fn report(&self, path: &str) {
        let Some(callback) = self.options.progress else { return };
        let Ok(mut last) = self.last_report.try_lock() else { return };
        if last.elapsed() < Duration::from_millis(150) {
            return;
        }
        *last = Instant::now();
        let names = self.top.lock().unwrap().clone();
        let mut top: Vec<_> =
            names.into_iter().zip(&self.top_sizes).map(|(n, s)| (n, s.load(Relaxed))).filter(|t| t.1 > 0).collect();
        top.sort_by_key(|t| std::cmp::Reverse(t.1));
        callback(Progress {
            files: self.files.load(Relaxed),
            folders: self.folders.load(Relaxed),
            size: self.size.load(Relaxed),
            allocated: self.allocated.load(Relaxed),
            issues: self.issues.load(Relaxed),
            path: path.into(),
            top,
        });
    }
}

fn add_issue(list: &mut Vec<Issue>, path: String, e: &io::Error) {
    if list.len() < MAX_ISSUES {
        let text = e.to_string();
        let reason = text.split(" (os error").next().unwrap_or("").to_string();
        list.push(Issue { path, reason, denied: e.kind() == io::ErrorKind::PermissionDenied });
    }
}

pub fn scan(root: &str, options: ScanOptions) -> io::Result<Tree> {
    let started = Instant::now();
    let root = normalize(root);
    let threads = options.threads.clamp(1, MAX_THREADS);
    // A pool per scan: no idle threads stay behind when the scan is done.
    let pool = rayon::ThreadPoolBuilder::new()
        .num_threads(threads)
        .thread_name(|i| format!("disk-scan-{i}"))
        .build()
        .map_err(io::Error::other)?;
    let arena = || Mutex::new(Arena { extensions: vec![String::new(); 2], ..Default::default() });
    let scanner = Scanner {
        options,
        arenas: (0..threads).map(|_| arena()).collect(),
        hard_links: Mutex::default(),
        files: AtomicU64::new(0),
        folders: AtomicU64::new(0),
        size: AtomicI64::new(0),
        allocated: AtomicI64::new(0),
        issues: AtomicU64::new(0),
        top: Mutex::default(),
        top_sizes: (0..TOP).map(|_| AtomicI64::new(0)).collect(),
        last_report: Mutex::new(Instant::now()),
    };
    pool.scope(|s| scanner.visit(s, root.clone(), ROOT_ID, None));
    drop(pool);
    let cancelled = scanner.options.cancel.load(Relaxed);
    let issue_count = scanner.issues.load(Relaxed) as usize;
    let arenas: Vec<Arena> = scanner.arenas.into_iter().map(|a| a.into_inner().unwrap()).collect();
    let mut tree = merge(root, arenas);
    tree.issue_count = issue_count;
    tree.cancelled = cancelled;
    tree.seconds = started.elapsed().as_secs_f64();
    Ok(tree)
}

fn merge(root: String, arenas: Vec<Arena>) -> Tree {
    let mut bases = Vec::with_capacity(arenas.len());
    let mut total = 1u32;
    for a in &arenas {
        bases.push(total);
        total += a.nodes.len as u32;
    }
    let global = |id: u32| match id {
        NO_NODE => NO_NODE,
        ROOT_ID => Tree::ROOT,
        id => bases[(id >> WORKER_SHIFT) as usize] + (id & LOCAL),
    };
    let mut nodes = Vec::with_capacity(total as usize);
    let mut names = Vec::with_capacity(arenas.iter().map(|a| a.names.len).sum::<usize>() + root.len() + 1);
    let mut extensions = vec![String::new(); 2];
    let mut known = HashMap::new();
    let mut issues = Vec::new();
    let root_name = root.rsplit('/').next().filter(|n| !n.is_empty()).unwrap_or("/");
    nodes.push(Node::new(NO_NODE, push_name(&mut names, root_name.as_bytes()), true, 0, 0));
    let mut folders: Vec<Vec<Folder>> = Vec::with_capacity(arenas.len());
    for arena in arenas {
        // Each piece is freed right after its copy, which keeps the peak close to the final size.
        let name_base = names.len() as u32;
        arena.names.list.into_iter().for_each(|piece| names.extend_from_slice(&piece));
        let ext: Vec<u16> = arena
            .extensions
            .iter()
            .enumerate()
            .map(|(i, e)| if i == 0 { 0 } else { intern(&mut extensions, &mut known, e) })
            .collect();
        nodes.extend(arena.nodes.list.into_iter().flatten().map(|n| Node {
            parent: global(n.parent),
            next_sibling: global(n.next_sibling),
            name: name_base.wrapping_add(n.name),
            ext: ext[n.ext as usize],
            ..n
        }));
        let room = MAX_ISSUES - issues.len();
        issues.extend(arena.issues.into_iter().take(room));
        folders.push(arena.folders);
    }
    for f in folders.into_iter().flatten() {
        let n = &mut nodes[global(f.id) as usize];
        n.first_child = global(f.first_child);
        n.size = f.size;
        n.allocated = f.allocated;
        n.files = f.files;
    }
    // Totals: list folders so that parents come before children, then add from last to first.
    let mut order = vec![Tree::ROOT];
    let mut at = 0;
    while at < order.len() {
        let mut child = nodes[order[at] as usize].first_child;
        while child != NO_NODE {
            if nodes[child as usize].is_dir() {
                order.push(child);
            }
            child = nodes[child as usize].next_sibling;
        }
        at += 1;
    }
    for &i in order.iter().skip(1).rev() {
        let n = nodes[i as usize];
        let p = &mut nodes[n.parent as usize];
        p.size += n.size;
        p.allocated += n.allocated;
        p.files += n.files;
        p.folders += n.folders;
    }
    Tree { root_path: root, nodes, names, extensions, issues, issue_count: 0, cancelled: false, seconds: 0.0 }
}
