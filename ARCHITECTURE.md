# Architecture

MinimalAD 1.1 is a Cargo workspace. Crates without "macOS" in the last column contain no macOS API and could be used by a
Windows version.

| Crate | What it does | macOS |
|---|---|---|
| `minimalad-core` | versions, number formats, geometry, hotkeys, texts in three languages | |
| `minimalad-config` | settings, compatible with the `config.json` of version 1.0, crash-safe writing | |
| `minimalad-monitor` | samples, history ring buffers, CPU alerts, CSV, developer diagnostics | |
| `minimalad-capture` | joining scrolled frames into one picture, control of automatic scrolling | |
| `minimalad-image-editor` | annotation editor with undo, redaction, PNG/BMP/PDF encoders | |
| `minimalad-recorder` | video format, timing, audio timeline, pointer effects | |
| `minimalad-ocr` | cleaning up recognized text | |
| `minimalad-disk` | parallel scanner, compact tree, treemap, removal rules, permanent deletion | POSIX, `getattrlistbulk` |
| `minimalad-cleaner` | what may be cleaned up, and the 24-hour rules | |
| `minimalad-startup` | reading LaunchAgents and LaunchDaemons, orphan checks | |
| `minimalad-updater` | release check, SHA-256, installation with rollback | |
| `minimalad-renderer` | drawing with Core Graphics, Core Text and SF Symbols | yes |
| `minimalad-ui` | canvas view, controls, charts, themes, accessibility | yes |
| `minimalad-platform-macos` | Mach, IOKit, libproc, ScreenCaptureKit, AVFoundation, Vision, Security, Carbon hotkeys | yes |
| `app` | windows, pages and the wiring between them | yes |

There is no Swift and no Objective-C source: all system frameworks are reached through `objc2` or plain C declarations,
so no extra runtime or bridge is needed.

## Interface

A window has one native view, `Canvas`, which draws a `Scene`. A page is a function from the `Model` to drawing calls
and clickable areas; a click becomes an `Action`, which changes the model and asks for a redraw. This has three effects:

- nothing exists for a page that is not open, so closed pages keep no views or data (macOS itself keeps some caches);
- the same functions draw into a bitmap, so `cargo test -p minimalad --test render` checks every page in all themes,
  languages and two widths and leaves pictures in `target/ui`;
- VoiceOver elements are made from the same clickable areas, so they cannot get out of step with the picture.

Text fields, menus, dialogs, the color panel and scroll views are the standard AppKit ones. The search field in the disk
page is one, because input methods for Chinese need it.

Colors, fonts and spacing are tokens in `minimalad-ui/src/theme.rs` (light, dark, sunny).

## Threads

| Work | Thread |
|---|---|
| Interface, sampling of the monitor (0.1–0.8 ms) | main |
| Disk scan | a Rayon pool that ends with the scan |
| Cleanup and startup scans, OCR, saving, installation | one background thread each, while needed |
| Recording | ScreenCaptureKit only stores the newest frame and puts sound into a bounded queue; one thread owns the file |

Work comes back with `on_main`, which brings its own autorelease pool. AppKit alone frees temporary objects only when an
event arrives, and for a menu bar app that may take hours.

## Main data paths

- **Monitor:** one timer with 15 % tolerance, slower in Low Power Mode, stopped during sleep. Only values that are
  visible somewhere are read. With only the menu bar strip visible, GPU, disk and network are read every other time, and
  the strip is redrawn only when its text changes.
- **Screenshot:** the picture of ScreenCaptureKit is used in place, without a copy. Marks are drawn on top and only become
  pixels when the result is saved or copied.
- **Long screenshot:** frames are matched by sampled pixels, and parts further back are compressed at once. Saving reads
  the picture row by row, so it never exists in one piece in memory.
- **Recording:** a frame goes to the hardware encoder without a copy unless pointer effects have to be drawn on it. A
  frame that did not change is not encoded again, except once per second.
- **Disk:** 48 bytes per entry plus its name. Entries refer to each other by index.
