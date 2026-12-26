# Performance

Measured on 2026-12-26 on a Mac mini (M2 Pro, 16 GB, macOS 26.6.2, one 3440 × 1440 display at 1x) with
`scripts/benchmark.sh`. Swift is version 1.0.11 (the installed release for launch and idle, its sources built in release
mode for the rest). Both apps used the same settings and were measured by the same tool. Nothing here is estimated.

| | Swift | Rust | Improvement |
|---|---|---|---|
| Startup Time, first start of a new copy (3 runs) | 305–401 ms | 265–332 ms | varies more than it differs |
| Startup Time, later starts (median of 10) | 76–84 ms | 79–90 ms | none |
| Idle CPU, menu bar strip, 10 minutes | 0.273 % | 0.251 % | 8 % less |
| Physical Footprint, idle after start | 15 MB | 12 MB | 20 % less |
| Physical Footprint, main window open | 40–41 MB | 37–40 MB | hardly any |
| Package Size (arm64 ZIP) | 3.31 MB | 2.63 MB | 21 % smaller |
| Screenshot Latency (median) | 93–94 ms | 68–76 ms | 23 % less |
| Screenshot, peak memory | 47 MB | 6 MB | 87 % less |
| Disk Scan Speed, 100,000 files, warm cache | 104–106 ms | 43–44 ms | 2.4 × |
| Disk Scan Speed, 1,000,000 files | 5.64–5.77 s | 3.10–3.49 s | 1.8 × |
| Disk scan, 1,000,000 files, peak memory | 127 MB | 117 MB | 8 % less |
| Long screenshot 1600 × 30000 | 866 ms | 330 ms | 2.6 × |
| Long screenshot 2880 × 59400 | 2402 ms | 992 ms | 2.4 × |
| Long Screenshot Peak RAM (2880 × 59400) | 168 MB | 153 MB | 9 % less |
| Recording CPU Usage, 1080p, moving picture | 14.5 % of a core | 7.3 % of a core | half |
| Recording, peak memory | 42 MB | 24 MB | 43 % less |
| Text recognition, 764 × 891 | 349–358 ms | 350–351 ms | none, all of it is Apple's Vision |
| One GPU sample | 1739 µs | 47 µs | 37 × |
| One sample of all processes | 847 µs | 665 µs | 21 % less |

"Startup" ends when macOS reports that the app has finished launching. In the Rust version the menu bar item is filled
at that point (73–80 ms by its own clock); hotkeys follow right after.

## Targets

| Target | Result | |
|---|---|---|
| Idle CPU ≤ 0.3 % | 0.25 % | met |
| Footprint ≤ 30 MB | 12 MB in the background, 37–40 MB with the window | **met in the background only** |
| Cold start ≤ 300 ms | 265–332 ms for a new copy, about 80 ms later | **not reliably met** |
| ARM64 ZIP ≤ 10 MB | 2.6 MB | met |
| 60 FPS, P95 ≤ 16.7 ms | screenshot overlay at 3440 × 1440: median 3.3 ms, P95 3.7 ms per redraw. Drawing time, not displayed frames | met as far as measured |
| Idle disk writes near zero | 0 KB in 11 minutes | met |
| Idle network zero | the only request in the code is the daily update check, which can be turned off. Traffic was not recorded | by design |
| No memory growth | 12 MB before and after 10 minutes | **24 hours not measured** |

## Memory

- In the background: 11–12 MB, mostly AppKit.
- With the window: a run through all pages used 44–52 MB, and 40 MB stayed after closing it. An earlier run of the same
  test on the same day showed 28–36 MB. The difference is in macOS: in the later runs Core Animation drew the pages on
  the GPU, which keeps Metal data (8 MB) and color conversion tables (9 MB) in the process. An older build showed the
  same higher numbers at that time, so no change in this app caused it. What makes macOS switch is not known.
- A copy of version 1 that had been in use for a long time had 80–83 MB. The Rust version has not run that long, so this
  is no comparison.

## What limits the rest

- **Cold start:** nearly all of it is before `main`: about 300 ms for a new copy against 6 ms later, while macOS checks
  the signature. The app cannot shorten it.
- **Window memory:** less would need fewer or smaller layers, or drawing into own bitmaps as the menu bar strip does.
- **Idle CPU:** a longer interval or "Icon only" (0.075 % in a 45-second run) lowers it further.

## Not measured

4K and 5K screenshots, 4K recording (no such display here), the 24-hour run, Intel hardware (the Intel build was only
started under Rosetta), battery use, and scans with a cold cache except for a single first run (100,000 files: Rust
214 ms, Swift right after it 373 ms).
