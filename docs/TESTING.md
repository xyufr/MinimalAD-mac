# Test report, 2026-12-26

| Check | Result |
|---|---|
| `cargo test --workspace` | 97 passed, 0 failed |
| `native_shell` (the real app with its own settings and invisible windows, all pages; cancels and confirms a permanent deletion of its own files) | passed |
| `cargo clippy --workspace --all-targets -- -D warnings`, `cargo fmt --check` | clean |
| `swift test` of the original | 47 passed |
| Build for arm64, signature check of the app | passed |
| Disk image | mounted, opened in Finder, layout checked by eye |
| Pages in 3 themes, 3 languages, 2 widths | drawn by the tests into `target/ui`, a sample checked by eye |

## Not tested by hand in the running app

Automatic tests cover the logic of most of these, but nobody has clicked through them yet:

- hotkeys, menus, color panel, dialogs, login item, notifications
- a complete screenshot from hotkey to saved file, pinning, the text recognition window
- scrolling capture on a real page, the recording controls (the recorder itself is measured in the benchmark)
- moving real files to the Trash from the disk and cleanup pages, switching startup items (also with an administrator password)
- an update from GitHub: it needs a release newer than 1.1; installation and rollback are tested with local files
- several displays, Retina displays, macOS 14 and 15, VoiceOver
- publishing from the GitHub workflow (its checks have passed on a runner)
- signing with a Developer ID and notarization: no certificate was available
