//! Disk usage: a parallel scanner, a compact tree and the rules for what may be removed.
pub mod delete;
mod scan;
mod tree;
pub mod treemap;

pub use scan::{default_excludes, normalize, scan, Progress, ScanOptions};
pub use tree::{extension_of, palette_index, FileTypeStat, Issue, Node, SortColumn, Tree, NO_NODE};
