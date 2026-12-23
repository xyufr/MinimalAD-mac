# MinimalAD for macOS — Lightweight Native Performance Monitor & Screenshot Tool

**English** | [简体中文](README.zh-CN.md)

**MinimalAD for macOS** is the native macOS companion to [MinimalAD](https://github.com/xyufr/MinimalAD), built with **Swift 6 + AppKit + SwiftUI + Darwin/Mach/IOKit/ScreenCaptureKit** focusing on **Real-Time Performance Monitoring** and **Screenshot, Annotation, Color Picker & Screen Pinning**.

- **Zero Bloat, Pure Native**: No Electron, no WebView, zero third-party dependencies, zero ads; everything stays local.
- **Menu Bar & Floating HUD Performance Monitor**:
  - Reads real telemetry directly from Mach `host_processor_info` / `host_statistics64`, IOKit (`IOAccelerator` / `IOBlockStorageDriver`), `sysctl NET_RT_IFLIST2` (64-bit network counters), and `libproc` (`proc_pid_rusage`) with zero subprocesses and no admin privileges.
  - **6 Live Metrics**: `CPU` (overall + per-core), `RAM`, `GPU`, `SSD` (read/write speed), `NET` (download/upload speed), and `APP` (MinimalAD self overhead).
  - **3 Display Modes**: `Compact`, `Standard` (bars), and `Graph` (mini sparklines), plus **3 Placement Modes**: Menu Bar Strip, Draggable Floating HUD, and Icon Only.
  - **Click-to-Expand Detail Flyout**: Per-core CPU grid, multi-tier ring-buffer history charts (`60s` / `5m` / `30m` / `24h`), Top 10 processes (CPU / RAM / Disk I/O with `[DEV]` tagging), Pin toggle, CSV export, and Activity Monitor shortcut.
- **Screenshot, Annotation, Color Picker & Screen Pinning**:
  - Customizable global hotkey (default `⌥⌘A`, supports `F1`–`F20` and `⌘/⌥/⌃` combinations).
  - Multi-display Retina capture via **ScreenCaptureKit**.
  - Full annotation suite: Rectangle/Ellipse (`Shift` for square/circle), Arrow/Line/Polyline (`Shift` 45° snap), Pencil, Highlighter, block-averaged Mosaic, inline Text, Eraser, and 15×15 pixel Color Picker magnifier.
  - Undo/Redo (`⌘Z` / `⇧⌘Z`), Copy (`Enter` / `⌘C` / double-click), Save PNG/JPEG/BMP (`⌘S`), and **Pin to Screen** (always-on-top floating image with cursor-anchored scroll zoom `0.2x`–`5x`).
- **3 Themes & Bilingual UI**: `Light`, `Sunny`, and `Dark` themes with instant `English` / `简体中文` switching.

## Build & Run

Requires **macOS 14 (Sonoma)+** and Swift 6 / Xcode 16+.

```bash
# Run unit tests
swift test

# Build and package dist/MinimalAD.app
chmod +x scripts/build-app.sh
./scripts/build-app.sh

# Launch the app
open dist/MinimalAD.app
```
