//! Prints how much each category would find on this Mac. Reads only, and prints no names.
use minimalad_cleaner::{Category, Scan};
use std::{collections::HashSet, os::unix::fs::MetadataExt, path::PathBuf, sync::atomic::AtomicBool, time::*};

fn main() {
    let home = PathBuf::from(std::env::var_os("HOME").unwrap());
    let uid = std::fs::metadata(&home).unwrap().uid();
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as i64;
    let (open_files, cancel) = (HashSet::new(), AtomicBool::new(false));
    for category in Category::ALL {
        let start = Instant::now();
        let f = Scan { now, uid, open_files: &open_files, cancel: &cancel }
            .run(&category.roots(&home, &std::env::temp_dir()));
        let paths: usize = f.candidates.iter().map(|c| c.path.as_os_str().len()).sum();
        println!(
            "{category:?}: {} files in {} candidates, {} recent, {} denied, paths {} KB, {:.0} ms",
            f.files,
            f.candidates.len(),
            f.recent,
            f.denied,
            paths / 1024,
            start.elapsed().as_secs_f64() * 1000.0
        );
    }
}
