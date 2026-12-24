# MinimalAD for macOS — Lightweight Native Performance Monitor & Screenshot Tool (v1.0.8)

**English** | [简体中文](README.zh-CN.md)

**MinimalAD for macOS** is the native macOS companion aligned with [MinimalAD](https://github.com/xyufr/MinimalAD) **v1.0.8**, built with **Swift 6 + AppKit + SwiftUI + Darwin/Mach/IOKit/ScreenCaptureKit/Vision/Security**, focusing on **Real-Time Performance Monitoring**, **Screenshot & Scrolling Capture**, **Startup Programs**, and **Safe System Cleanup**.

![MinimalAD for macOS Overview](docs/images/minimalad-mac-overview.jpg)

- **Zero Bloat, Pure Native**: No Electron, no WebView, zero third-party dependencies, zero ads; everything stays local.
- **Menu Bar & Floating HUD Performance Monitor**:
  - Reads telemetry natively from Mach `host_processor_info` / `host_statistics64`, IOKit (`IOAccelerator` / `IOBlockStorageDriver`), `sysctl NET_RT_IFLIST2` (64-bit network counters), and `libproc` (`proc_pid_rusage`) with zero subprocesses.
  - **6 Live Metrics**: `CPU` (overall + per-core), `RAM`, `GPU`, `SSD`, `NET`, and `APP`.
  - **3 Display Modes** (`Compact` / `Standard` / `Graph`) and **3 Placement Modes** (`Menu Bar Strip` / `Floating HUD` / `Icon Only`), plus click-to-expand detail panel with rotating Pin icon, Close button, `60s` / `5m` / `30m` / `24h` charts, per-core bars, Top 10 processes with `[DEV]` tags, and CSV export.
- **Screenshot, Redaction, OCR & Scrolling Capture**:
  - Customizable global hotkey (default `⌥⌘A`, supports `F1`–`F20` and `⌘/⌥/⌃` combinations), **active window pre-selection**, default save to **Desktop**, and **remembered per-tool annotation options** + multi-display Retina capture via **ScreenCaptureKit**.
  - **Annotation & Redaction**: Rectangle/Ellipse, Arrow/Line/Polyline, Pencil, Highlighter, **7 Mosaic/Blur/Mask modes** (brush mosaic, rectangle/ellipse mosaic, solid blackout, soft blur, solid color rectangle/ellipse, 3 fine/medium/coarse strengths), inline Text, Eraser, and 15×15 Color Picker magnifier.
  - **OCR Text Recognition (`⌘T`)**: Local Apple **Vision** text recognition with multi-language selector, CJK whitespace cleanup, editable text preview, and one-click copy.
  - **Scrolling Screenshot**: Automatic/manual vertical scroll stitching with fixed header/footer & **floating banner / content-change** handling, draggable bottom-edge resize handle, lazy slice preview, and **PNG / JPEG / BMP / lossless multi-page A4 PDF** export.
  - **Pin to Screen**: Always-on-top floating image with cursor-anchored scroll zoom (`0.2x`–`5x`).
- **Startup Programs & Safe Cleanup**:
  - **Startup Tab**: Inspects `LaunchAgents` and `LaunchDaemons`, verifies code signatures via native `Security.framework`, highlights factual notes, reveals files in Finder, and toggles user LaunchAgents without deleting plists.
  - **Cleanup Tab**: Safely scans and cleans macOS temporary files, app caches, old logs, crash reports, Xcode DerivedData, and Trash with 24-hour recency guards, keep-together folders, and symlink protection.
- **3 Themes, 3 Languages & Update Check**: `Light` / `Sunny` / `Dark` themes, `English` / `简体中文` / `Français` UI, and GitHub Releases update checking.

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
