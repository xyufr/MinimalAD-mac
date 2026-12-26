# From Swift (1.0.11) to Rust (1.1.0)

The Swift sources stay in `Sources/` as the baseline for benchmarks. Nothing in them was changed.
Settings of version 1.0 are read as they are; both versions use the same `config.json` and bundle identifier.

| Feature | Swift | Rust | Notes |
|---|---|---|---|
| CPU, RAM, network, processes | `SystemMetricsCollector` | `platform-macos/telemetry.rs`, `process.rs` | same system calls |
| GPU | IOKit, whole property tree | IOKit, one property | 37 times faster |
| SSD | IOKit | IOKit | |
| History, CSV, alerts | `PerformanceMonitorService`, `CpuSpikeTracker` | `monitor` | fixed ring buffers |
| Menu bar strip, HUD, icon only | SwiftUI and AppKit | `app/views/strip.rs`, `shell.rs` | |
| Flyout, settings | SwiftUI | `app/views` | own controls on one canvas |
| Hotkeys | Carbon, event tap | same, `hotkey.rs` | |
| Screenshot, multiple displays | ScreenCaptureKit | ScreenCaptureKit, `capture.rs` | without a pixel copy |
| Annotation and all 7 redaction modes | AppKit view | `image-editor` + `app/shot` | |
| Pinning, clipboard, save dialog | AppKit | `app/shot/result.rs`, `output.rs` | |
| Long screenshot | `ScrollStitcher` | `capture/stitch.rs`, `matching.rs` | |
| PNG, JPEG, BMP, PDF | ImageIO, own PDF writer | own PNG, BMP and PDF encoders, ImageIO for JPEG | row by row |
| OCR | Vision | Vision, `ocr.rs` | on this Mac only |
| Recording | ScreenCaptureKit, AVAssetWriter | same, `record.rs`, `mp4.rs` | |
| Disk usage | `DiskUsageScanner` | `disk` | plus a treemap |
| Cleanup | `CleanupCatalog` | `cleaner` | |
| Startup items | `StartupInventory` | `startup`, `signature.rs` | |
| Update | check only | check, download, verify, install, roll back | asks first |
| Developer panel | – | `monitor/diagnostics.rs` | new |

## Differences you may notice

- **Removal always goes to the Trash.** Version 1.0 also had "Permanent Delete" in the disk page and emptied categories
  directly. **Permanent deletion is not in version 1.1**; empty the Trash in Finder instead.
- **Startup items of all users** cannot be removed inside the app. It shows the file in Finder, which asks for an
  administrator itself, so MinimalAD never handles a password.
- The list "other files in this folder" in the file details is replaced by "Show in tree".
- While only the menu bar strip is visible, GPU, disk and network refresh at half the chosen rate.
- Recordings no longer leave a `*.mp4.sb-…` file beside the video.

## Libraries

`objc2` and its framework crates, `block2`, `dispatch2`, `libc`, `rayon`, `serde`, `serde_json`, `plist`, `flate2` (with
`zlib-rs`), `sha2`. The app links only frameworks and libraries that are part of macOS.
Metal, vImage and hand-written NEON were not needed: drawing and matching already meet their time budgets, and the
compiler vectorizes the pixel loops.
