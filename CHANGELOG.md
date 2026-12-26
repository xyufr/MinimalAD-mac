# Changelog

## 2.0.0 – not released yet

MinimalAD is now written in Rust, with the features of 1.0.11 except permanent deletion (see MIGRATION.md).

### New
- Treemap in the disk page, keyboard control of the tree, search.
- Developer performance panel with curves and CSV/JSON export (⌃⌥⌘P).
- Updates can be installed from the app: it asks, verifies checksum and signature, and keeps the old version until the
  new one runs.
- "Follow system" theme, new icon, disk image.

### Better
- Half the CPU while recording, an eighth of the memory for a screenshot, disk scans almost twice as fast, long
  screenshots 2.5 times as fast. Measurements: PERFORMANCE.md.
- Cleaning up scans again right before it moves anything, and only takes files that were shown and did not change.
- Recordings leave no temporary file beside the video.

### Changed
- Made for Macs with Apple silicon. There is no Intel download.
- Everything that is removed goes to the Trash.
