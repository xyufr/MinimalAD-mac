use minimalad_disk::*;
use std::{
    cell::RefCell,
    collections::HashSet,
    fs,
    os::unix::fs::{symlink, MetadataExt},
    path::{Path, PathBuf},
    sync::atomic::{AtomicBool, AtomicU32, Ordering::Relaxed},
};

/// A new, uniquely named folder below the temporary folder. It is left for macOS to clean up.
fn temp(name: &str) -> PathBuf {
    static COUNTER: AtomicU32 = AtomicU32::new(0);
    let unique = format!("minimalad-test-{name}-{}-{}", std::process::id(), COUNTER.fetch_add(1, Relaxed));
    let dir = std::env::temp_dir().canonicalize().unwrap().join(unique);
    fs::create_dir(&dir).unwrap();
    dir
}

fn scan_dir(path: &Path, threads: usize) -> Tree {
    let cancel = AtomicBool::new(false);
    let options = ScanOptions { excludes: HashSet::new(), threads, cancel: &cancel, progress: None };
    scan(path.to_str().unwrap(), options).unwrap()
}

fn child(tree: &Tree, of: u32, name: &str) -> u32 {
    tree.children(of).find(|&c| tree.name(c) == name).unwrap()
}

#[test]
fn extensions() {
    for (name, ext) in [
        ("movie.MP4", ".mp4"),
        ("archive.tar.gz", ".gz"),
        (".VolumeIcon.icns", ".icns"),
        (".gitignore", ""),
        ("Makefile", ""),
        ("trailing.", ""),
        ("Version 1. final copy", ""),
    ] {
        assert_eq!(extension_of(name), ext, "{name}");
    }
}

#[test]
fn hierarchy_links_types_and_changes() {
    let root = temp("disk");
    let outside = temp("outside");
    fs::create_dir(root.join("Videos")).unwrap();
    fs::create_dir(root.join("Archives")).unwrap();
    fs::write(root.join("Videos/clip.mp4"), vec![0xAA; 65_536]).unwrap();
    fs::write(root.join("Videos/readme"), vec![0x41; 4096]).unwrap();
    fs::write(root.join("Archives/backup.zip"), vec![0x55; 16_384]).unwrap();
    fs::hard_link(root.join("Videos/clip.mp4"), root.join("Archives/clip_link.mp4")).unwrap();
    fs::write(outside.join("huge.iso"), vec![0x77; 131_072]).unwrap();
    symlink(&outside, root.join("link")).unwrap();

    let mut tree = scan_dir(&root, 4);
    let n = tree.root();
    assert_eq!(n.size, 65_536 + 4096 + 16_384, "hard link counted once, symbolic link not followed");
    assert_eq!((n.folders, n.files), (3, 5));
    let meta = fs::metadata(root.join("Videos/readme")).unwrap();
    let readme = child(&tree, child(&tree, Tree::ROOT, "Videos"), "readme");
    assert_eq!(tree.node(readme).unwrap().allocated, meta.blocks() as i64 * 512);
    assert_eq!(i64::from(tree.node(readme).unwrap().modified), meta.mtime());
    assert_eq!(tree.path(readme), root.join("Videos/readme").to_str().unwrap());

    let types = tree.file_types(Tree::ROOT, 20);
    let stat = |e: &str| types.iter().find(|t| t.ext == e).unwrap();
    assert_eq!((stat(".mp4").size, stat(".mp4").files), (65_536, 2));
    assert_eq!(stat(".zip").size, 16_384);
    assert_eq!(stat("").size, 4096);

    let largest = tree.largest_files(Tree::ROOT, None, "", 10);
    assert_eq!(tree.node(largest[0]).unwrap().size, 65_536);
    assert_eq!(tree.name(largest[1]), "backup.zip");
    assert_eq!(tree.largest_files(Tree::ROOT, None, "", 1).len(), 1);
    assert!(tree.largest_files(Tree::ROOT, Some(".nope"), "", 10).is_empty());
    let zips = tree.largest_files(Tree::ROOT, Some(".zip"), "BACK", 10);
    assert_eq!(zips.len(), 1);

    tree.mark_deleted(zips[0]);
    assert!(tree.node(zips[0]).is_none());
    assert_eq!((tree.root().size, tree.root().files), (65_536 + 4096, 4));
    assert_eq!(tree.children(child(&tree, Tree::ROOT, "Archives")).count(), 1);

    fs::write(root.join("Archives/extra.bin"), vec![1; 8192]).unwrap();
    let archives = child(&tree, Tree::ROOT, "Archives");
    tree.replace_subtree(archives, &scan_dir(&root.join("Archives"), 1));
    assert_eq!(tree.node(archives).unwrap().size, 8192 + 65_536 + 16_384);
    assert_eq!(tree.extension(child(&tree, archives, "extra.bin")), ".bin");
}

#[test]
fn compact_nodes_and_slot_reuse() {
    assert_eq!(size_of::<Node>(), 48);
    let root = temp("slots");
    let sub = root.join("Sub");
    fs::create_dir(&sub).unwrap();
    for i in 0..20 {
        fs::write(sub.join(format!("Document_{i}_测试.txt")), vec![i; 1024]).unwrap();
    }
    let mut tree = scan_dir(&root, 2);
    assert_eq!(tree.len(), 22);
    let folder = child(&tree, Tree::ROOT, "Sub");
    let first = tree.children(folder).next().unwrap();
    assert!(tree.is_inside(first, folder) && tree.is_inside(first, Tree::ROOT) && !tree.is_inside(folder, folder));
    assert!(tree.name_contains(first, "document_") && tree.name_contains(first, "测试"));
    assert!(!tree.name_contains(first, "missing"));
    for _ in 0..5 {
        tree.replace_subtree(folder, &scan_dir(&sub, 1));
    }
    assert_eq!(tree.len(), 22, "rescans reuse node slots");
    assert_eq!((tree.node(folder).unwrap().files, tree.root().size), (20, 20 * 1024));
    let names: Vec<_> =
        tree.sorted_children(folder, SortColumn::Name, true).into_iter().map(|c| tree.name(c)).collect();
    assert!(names.is_sorted());
}

/// The bulk reader must agree with plain `stat` on a real, varied tree. Read-only.
#[test]
fn agrees_with_stat_for_any_thread_count() {
    fn walk(dir: &Path, seen: &mut HashSet<(u64, u64)>, total: &mut (i64, i64, u32, u32)) {
        total.3 += 1;
        for e in fs::read_dir(dir).unwrap().flatten() {
            let m = e.metadata().unwrap();
            if m.is_dir() {
                walk(&e.path(), seen, total);
            } else {
                total.2 += 1;
                if m.is_file() && (m.nlink() == 1 || seen.insert((m.dev(), m.ino()))) {
                    total.0 += m.size() as i64;
                    total.1 += m.blocks() as i64 * 512;
                }
            }
        }
    }
    let root = Path::new("/System/Library/CoreServices");
    let mut expected = (0, 0, 0, 0);
    walk(root, &mut HashSet::new(), &mut expected);
    for threads in [1, 8] {
        let tree = scan_dir(root, threads);
        let n = tree.root();
        assert_eq!((n.size, n.allocated, n.files, n.folders), expected, "{threads} threads, {:?}", tree.issues);
    }
}

/// Uses a stub that only records what it was asked to remove. Nothing is deleted here.
#[test]
fn removal_rules() {
    let home = "/Users/tester";
    for p in ["/", "/System", "/System/Library", "/Applications", "/Users", home, "/Users/tester/Library", "/usr/bin/x"]
    {
        assert!(delete::is_protected(p, home), "{p}");
    }
    assert!(delete::is_protected("/Users/tester/x/../../../System/a", home));
    for p in ["/Users/tester/Downloads/huge.iso", "/Applications/Old.app", "/SystemX"] {
        assert!(!delete::is_protected(p, home), "{p}");
    }

    let dir = temp("rules");
    let at = |name: &str| dir.join(name).to_str().unwrap().to_string();
    fs::write(at("file.bin"), "x").unwrap();
    symlink("/System", at("sys")).unwrap();
    let asked = RefCell::new(Vec::new());
    let record = |p: &Path| {
        asked.borrow_mut().push(p.to_str().unwrap().to_string());
        Ok(())
    };
    let out = delete::remove_allowed(
        &["/".into(), at("file.bin"), at("sys/Library"), at("sys"), at("missing")],
        home,
        record,
    );
    assert_eq!(*asked.borrow(), [at("file.bin"), at("sys")], "a link may go, what it points to may not");
    assert_eq!(out.gone, [at("file.bin"), at("sys"), at("missing")]);
    assert_eq!(out.failed.iter().map(|f| f.0.clone()).collect::<Vec<_>>(), ["/".to_string(), at("sys/Library")]);
}

/// Everything here happens in new folders below the temporary folder.
#[test]
fn deletes_for_good_only_what_was_shown() {
    let root = temp("erase");
    let kept = temp("kept");
    fs::write(kept.join("precious"), "1").unwrap();
    fs::create_dir_all(root.join("folder/deep")).unwrap();
    fs::write(root.join("folder/deep/file"), "2").unwrap();
    fs::write(root.join("file"), "3").unwrap();
    fs::write(root.join("neighbor"), "4").unwrap();
    symlink(&kept, root.join("folder/link")).unwrap();
    symlink(&kept, root.join("link")).unwrap();
    let erase = |name: &str| {
        let path = root.join(name);
        delete::permanently(&path, delete::identity(&path))
    };
    for name in ["file", "folder", "link"] {
        erase(name).unwrap();
        assert!(fs::symlink_metadata(root.join(name)).is_err(), "{name}");
    }
    assert!(kept.join("precious").exists(), "links are not followed");
    assert!(root.join("neighbor").exists());
    assert_eq!(erase("missing").unwrap_err().kind(), std::io::ErrorKind::NotFound);

    // Something else takes the place while the question is open.
    let (path, shown) = (root.join("neighbor"), delete::identity(&root.join("neighbor")));
    fs::write(root.join("new"), "5").unwrap();
    fs::rename(root.join("new"), &path).unwrap();
    assert_eq!(delete::permanently(&path, shown).unwrap_err().to_string(), delete::CHANGED);
    assert_eq!(delete::permanently(&path, None).unwrap_err().to_string(), delete::CHANGED);
    assert_eq!(fs::read_to_string(&path).unwrap(), "5");
}

#[test]
fn keeps_folders_with_a_mounted_volume() {
    let mounts = ["/", "/Volumes/Backup", "/Users/me/share"].map(PathBuf::from);
    for (folder, holds) in [("/Users/me", true), ("/Users/me/share", true), ("/Users/me/sha", false), ("/tmp/x", false)]
    {
        assert_eq!(delete::holds_volume(Path::new(folder), &mounts), holds, "{folder}");
    }
    // The real list: this one only holds system volumes, and is refused before anything is touched.
    let system = Path::new("/System/Volumes");
    let out = delete::remove_allowed(&["/System/Volumes".into()], "/Users/me", |_| panic!("must not get here"));
    assert_eq!(out.failed[0].1, delete::PROTECTED_PATH);
    assert!(system.exists());
}
