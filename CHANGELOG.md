# Changelog

## 1.1.4 – 2026-12-26

### Better
- The sidebar shows no messages any more. Only when something did not work, a dialog says why.

## 1.1.3 – 2026-12-26

### Fixed
- The cleanup page showed 0 B for the Trash when macOS did not let it look inside. It now says so and opens the
  permission in System Settings.

### Better
- The cleanup page leaves out categories in which there is nothing to free.
- The sidebar no longer repeats the result of a disk scan, and shows no text when there is nothing to report.

## 1.1.2 – 2026-12-26

### New
- Startup items of all users can be disabled and enabled in the app. macOS asks for an administrator password each time,
  and MinimalAD never sees it. The files stay as they are and running programs keep running.

### Fixed
- "Request Permission" always answers: when macOS does not ask, because it still knows an older version, a dialog says
  what to do.
- System daemons showed the state from their file, not the one that launchd uses.
- The program no longer contains folder names of the Mac it was built on.

## 1.1.1 – 2026-12-26

### New
- "Delete Permanently" in the disk page, for one item or everything that is marked. It lists what goes and says that this
  cannot be undone; Return does not trigger it. Moving to the Trash stays the main choice.
- It refuses protected system folders, items that were replaced after they were shown, and folders in which a disk or
  network share is mounted. Symbolic links are removed, never followed.

### Better
- Icons without a text show what they do when the pointer rests on them.
- The scroll bar of the main window is slim and rounded and has the colors of the theme.

## 1.1.0 – 2026-12-26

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
