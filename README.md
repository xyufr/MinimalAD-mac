# MinimalAD for macOS — Lightweight Native Performance Monitor, Screenshot & Screen Recording Tool (v1.1)

**English** | [简体中文](README.zh-CN.md)

**MinimalAD for macOS** is the native macOS companion aligned with [MinimalAD](https://github.com/xyufr/MinimalAD) **v1.0.11**, built with **Rust + AppKit + Core Graphics + Mach/IOKit/ScreenCaptureKit/AVFoundation/Vision/Security**, focusing on **Real-Time Performance Monitoring**, **Screenshot & Scrolling Capture**, **Screen Recording**, **Startup Programs**, **Safe System Cleanup**, and **Disk Usage Analysis**.

![MinimalAD for macOS Overview](docs/images/performance.png)

- **Zero Bloat, Pure Native**: No Electron, no WebView, no runtime to install, zero ads; everything stays local.
- **Menu Bar & Floating HUD Performance Monitor**:
  - Reads telemetry natively from Mach `host_processor_info` / `host_statistics64`, IOKit (`IOAccelerator` / `IOBlockStorageDriver`), `sysctl NET_RT_IFLIST2` (64-bit network counters), and `libproc` (`proc_pid_rusage`) with zero subprocesses.
  - **6 Live Metrics**: `CPU` (overall + per-core), `RAM`, `GPU`, `SSD`, `NET`, and `APP`.
  - **3 Display Modes** (`Compact` / `Standard` / `Graph`) and **3 Placement Modes** (`Menu Bar Strip` / `Floating HUD` / `Icon Only`), plus click-to-expand detail panel with rotating Pin icon, Close button, `60s` / `5m` / `30m` / `24h` charts, per-core bars, Top 10 processes with `[DEV]` tags, and CSV export.
- **Screenshot, Redaction, OCR & Scrolling Capture**:
  - Customizable global hotkey (default `⌥⌘A`, supports `F1`–`F20` and `⌘/⌥/⌃` combinations), **toggleable active window pre-selection**, customizable **save folders** (default **Desktop**), and **remembered per-tool annotation options** + multi-display Retina capture via **ScreenCaptureKit**.
  - **Annotation & Redaction**: Rectangle/Ellipse, Arrow/Line/Polyline, Pencil, Highlighter, **7 Mosaic/Blur/Mask modes** (brush mosaic, rectangle/ellipse mosaic, solid blackout, soft blur, solid color rectangle/ellipse, 3 fine/medium/coarse strengths), inline Text, Eraser, and 15×15 Color Picker magnifier.
  - **OCR Text Recognition (`⌘T`)**: Local Apple **Vision** text recognition with multi-language selector, CJK whitespace cleanup, editable text preview, and one-click copy.
  - **Scrolling Screenshot**: Automatic/manual vertical scroll stitching with fixed header/footer & **floating banner / content-change** handling, draggable bottom-edge resize handle, lazy slice preview, and **PNG / JPEG / BMP / lossless multi-page A4 PDF** export.
  - **Pin to Screen**: Always-on-top floating image with cursor-anchored scroll zoom (`0.2x`–`5x`).
- **Screen Recording (MP4)**:
  - Press `⌥⌘R` (customizable under **Capture**, with `⌃F1` preset), click **Record** next to **Screenshot**, or use the menu bar menu to drag an area or click for the whole display.
  - Before starting, drag the edges or corners of the blue frame to resize, or the round center handle to move the area, while interacting freely with windows underneath. Press **Start** (or `⌥⌘R` again) to record, and **Stop** (or `⌥⌘R`) to finish.
  - Records **H.264 + AAC** MP4 up to **30 fps** with **system audio** (no microphone, toggleable mute button) and the mouse pointer via native **ScreenCaptureKit + AVFoundation**, excluding the control bar and red recording border from the video. Saves directly to your chosen folder (default **Desktop**) and reveals the file in Finder. **Cancel** or `Esc` moves the recording to the **Trash**.
  - Switchable mouse demonstration effects (saved across sessions): **colored halo & click rings** (left red, right blue), **smooth click magnifying lens** (enlarges the clicked spot without colors), or **off**. Areas larger than 4096 × 2304 pixels are scaled down proportionally.
- **Startup Programs & Safe Cleanup**:
  - **Startup Tab**: Inspects `LaunchAgents` and `LaunchDaemons`, verifies code signatures via native `Security.framework`, highlights factual notes, reveals files in Finder, and toggles user LaunchAgents without deleting plists. Items of all users ask for an administrator password through macOS each time.
  - **Cleanup Tab**: Safely scans and cleans macOS temporary files, app caches, old logs, crash reports, Xcode DerivedData, and Trash with 24-hour recency guards, keep-together folders, and symlink protection.
  - **Disk Usage Tab**: DuckDisk-inspired dual-pane local storage analyzer with native multi-threaded POSIX scanning (APFS-safe, hardlink-deduplicated), volume capacity bars, sortable expandable Tree View, Large Files list with File Detail view & Back to List navigation, File Types extension breakdown, a treemap, and safe Move to Trash / Permanent Delete (single & batch queue).
- **3 Themes, 3 Languages & Update Check**: `Light` / `Sunny` / `Dark` themes, `English` / `简体中文` / `Français` UI, and GitHub Releases update checking.

## Install & First Launch

For Macs with **Apple silicon** and macOS 14 or later: download `MinimalAD-mac-arm64.dmg` from [GitHub Releases](https://github.com/xyufr/MinimalAD-mac/releases), open it, and drag **MinimalAD.app** into **Applications**.

### Opening a Downloaded App for the First Time

On first launch, macOS will show *"Apple could not verify "MinimalAD" is free of malware"*. This happens because the app is ad-hoc signed and not notarized with an Apple Developer ID, not because the app is unsafe. Click **Done** (do **not** click *Move to Bin*), then:

1. Open **System Settings › Privacy & Security** and scroll down to **Security**.
2. On the line *"MinimalAD" was blocked to protect your Mac*, click **Open Anyway**.
3. Authenticate with your password or Touch ID, then click **Open** in the confirmation dialog. After that, MinimalAD opens normally.

> Alternatively, remove the download quarantine attribute in Terminal: `xattr -dr com.apple.quarantine /Applications/MinimalAD.app`

### Screen Recording Permission

- Grant **Screen & System Audio Recording** permission for **MinimalAD** in **System Settings › Privacy & Security**, then relaunch MinimalAD (optional: grant **Accessibility** for automatic scrolling screenshots).
- Because release builds are ad-hoc signed, after upgrading to a newer version macOS may require refreshing the permission: remove the old **MinimalAD** entry with `−` and re-enable it (or run `tccutil reset ScreenCapture com.xyufr.MinimalAD`), and make sure only `/Applications/MinimalAD.app` is launched.

## Build & Run

Version 1.1 is written in Rust. It needs a Mac with **Apple silicon**, **macOS 14** or later, a current stable Rust and the Xcode command line tools.

```bash
cargo test --workspace                 # all tests; pictures of every page appear in target/ui
./scripts/build.sh                     # target/package/<arch>/MinimalAD.app for this Mac
./scripts/package.sh                   # DMG and ZIP for Apple silicon, with SHA-256
./scripts/benchmark.sh                 # measurements, beside the Swift version if it is there
```

`SIGN_IDENTITY="Developer ID Application: …"` signs the app, and `NOTARY_PROFILE=…` also has Apple notarize it. Without
them the app is ad-hoc signed, and the first start works as described above.

A test build beside an installed copy: `BUNDLE_ID=com.example.test ./scripts/build.sh`, then start it with
`MINIMALAD_CONFIG_DIR` set to another folder and choose other shortcuts.

More: [ARCHITECTURE](ARCHITECTURE.md) · [PERFORMANCE](PERFORMANCE.md) · [MIGRATION](MIGRATION.md) ·
[CHANGELOG](CHANGELOG.md) · [Security](docs/SECURITY.md) · [Tests](docs/TESTING.md)

The Swift version (1.0.11) is still in `Sources/` and is built with `./scripts/build-app.sh`.
