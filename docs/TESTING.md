# Test report, 2026-12-26

| Check | Result |
|---|---|
| `cargo test --workspace` | 95 passed, 0 failed |
| `native_shell` (the real app with its own settings and invisible windows, all pages) | passed |
| `cargo clippy --workspace --all-targets -- -D warnings`, `cargo fmt --check` | clean |
| `swift test` of the original | 47 passed |
| Builds for arm64, x86_64, universal; signature check of each app | passed |
| Disk image | mounted, opened in Finder, layout checked by eye |
| Intel build | starts under Rosetta |
| Pages in 3 themes, 3 languages, 2 widths | drawn by the tests into `target/ui`, a sample checked by eye |

## Not tested by hand in the running app

Automatic tests cover the logic of most of these, but nobody has clicked through them yet:

- hotkeys, menus, color panel, dialogs, login item, notifications
- a complete screenshot from hotkey to saved file, pinning, the text recognition window
- scrolling capture on a real page, the recording controls (the recorder itself is measured in the benchmark)
- moving real files to the Trash from the disk and cleanup pages, switching startup items
- an update from GitHub: there is no 2.x release yet, installation and rollback are tested with local files
- several displays, Retina displays, macOS 14 and 15, VoiceOver
- the GitHub workflow has not run yet
- signing with a Developer ID and notarization: no certificate was available
