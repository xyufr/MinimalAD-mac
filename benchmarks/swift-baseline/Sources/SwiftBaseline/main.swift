import AppKit
import Foundation
import MinimalADCore

func telemetry() {
    let c = SystemMetricsCollector()
    func sample(core: Bool = false, gpu: Bool = false, disk: Bool = false, net: Bool = false, top: Bool = false) {
        _ = c.sample(includePerCore: core, includeGpu: gpu, includeDisk: disk, includeNetwork: net,
                     includeTopProcesses: top, cpu24hAvg: 0, cpu24hPeak: 0)
    }
    let cases: [(String, () -> Void)] = [
        ("cpu+ram+self", { sample() }), ("+per core", { sample(core: true) }), ("+gpu", { sample(gpu: true) }),
        ("+disk", { sample(disk: true) }), ("+network", { sample(net: true) }), ("+processes", { sample(top: true) })
    ]
    for (name, run) in cases {
        autoreleasepool { run() }
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<200 { autoreleasepool { run() } }
        let us = Double(DispatchTime.now().uptimeNanoseconds - start) / 1000 / 200
        print(name.padding(toLength: 14, withPad: " ", startingAt: 0), String(format: "%7.1f us per sample", us))
    }
}

func ocr(_ path: String) async throws {
    guard let data = FileManager.default.contents(atPath: path), let rep = NSBitmapImageRep(data: data),
          let image = rep.cgImage else { fatalError("not a picture") }
    var times: [Double] = []
    var letters = 0
    for _ in 0..<6 {
        let start = DispatchTime.now().uptimeNanoseconds
        letters = try await VisionOcrService.recognizeText(in: image, languageTag: "auto").count
        times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
    }
    let first = times.removeFirst()
    times.sort()
    print(String(format: "ocr: %d x %d, %d characters, first %.0f ms, then median %.0f ms, peak %.0f MB",
                 image.width, image.height, letters, first, times[2], usage().peak))
}

func usage() -> (cpu: Double, peak: Double) {
    var info = rusage_info_v4()
    _ = withUnsafeMutablePointer(to: &info) { p in
        p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    var t = rusage()
    getrusage(RUSAGE_SELF, &t)
    let cpu = Double(t.ru_utime.tv_sec + t.ru_stime.tv_sec) + Double(t.ru_utime.tv_usec + t.ru_stime.tv_usec) / 1e6
    return (cpu, Double(info.ri_lifetime_max_phys_footprint) / 1_048_576)
}

func ms(since start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6 }

func disk(_ path: String) {
    let start = DispatchTime.now().uptimeNanoseconds
    let tree = DiskUsageScanner().scan(rootPath: path)
    let time = ms(since: start)
    print(String(format: "disk: %d files in %.0f ms, peak %.1f MB", Int(tree.rootNode.fileCount), time, usage().peak))
}

/// A page of text-like blocks. The same formula is in `benchmarks/src/main.rs`.
func page(_ width: Int, _ rows: Int, from top: Int) -> [UInt8] {
    var out = [UInt8](repeating: 255, count: width * rows * 4)
    out.withUnsafeMutableBytes { raw in
        let p = raw.bindMemory(to: UInt32.self)
        for y in 0..<rows {
            let line = top + y
            guard line % 24 < 14 else { continue }
            for x in 40..<(width - 40) {
                var h = UInt32(truncatingIfNeeded: x / 3) &* 0x9E37_79B1 ^ UInt32(truncatingIfNeeded: line / 3) &* 0x85EB_CA77
                h ^= h >> 15
                h = h &* 0xC2B2_AE3D
                h ^= h >> 13
                if h & 3 == 0 { p[y * width + x] = 0xFF20_2020 }
            }
        }
    }
    return out
}

func stitch(_ width: Int, _ height: Int, _ total: Int) {
    let s = ScrollStitcher(width: width, height: height, first: page(width, height, from: 0))
    let step = height / 2
    var top = step, time = 0.0
    while top + height <= total {
        autoreleasepool {
            let frame = page(width, height, from: top)
            let start = DispatchTime.now().uptimeNanoseconds
            let result = s.add(frame, expectedShift: step)
            time += ms(since: start)
            precondition(result == .added, "\(result) at \(top)")
        }
        top += step
    }
    print(String(format: "stitch: %d x %d, %.0f ms, %.1f ms per frame, peak %.1f MB", width, s.height, time,
                 time / Double(top / step - 1), usage().peak))
}

@MainActor func shot() async throws {
    var times: [Double] = []
    for _ in 0..<12 {
        let start = DispatchTime.now().uptimeNanoseconds
        let shots = try await ScreenCaptureService.captureAllDisplays()
        times.append(ms(since: start))
        precondition(!shots.isEmpty)
    }
    let first = times.removeFirst()
    times.sort()
    print(String(format: "shot: first %.0f ms, then median %.0f ms, slowest %.0f ms, peak %.0f MB", first,
                 times[times.count / 2], times.last!, usage().peak))
}

@MainActor func record(_ path: String, _ seconds: Double, _ width: Int, _ height: Int) async throws {
    let display = RecordingDisplayInfo.from(screen: NSScreen.main!)!
    let area = PixelRect(x: 0, y: display.pixelBounds.height - height, width: width, height: height)
    let r = ScreenRecorder(areaPixels: area, display: display, initialEffect: .colors) { URL(fileURLWithPath: path) }
    r.start()
    try await Task.sleep(for: .seconds(1.5)) // starting up does not count
    let before = usage()
    try await Task.sleep(for: .seconds(seconds))
    let after = usage()
    r.stop()
    try await r.waitUntilFinished()
    print(String(format: "record: %d x %d, CPU %.1f%% of one core, peak %.0f MB", width, height,
                 (after.cpu - before.cpu) / seconds * 100, usage().peak))
}

let args = Array(CommandLine.arguments.dropFirst())
func number(_ i: Int) -> Int { Int(args[i])! }

@MainActor func later(_ work: @escaping @MainActor () async throws -> Void) {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
        do { try await work() } catch { print("failed: \(error)") }
        exit(0)
    }
    app.run()
}

switch args.first {
case "telemetry": telemetry()
case "disk": disk(args[1])
case "stitch": stitch(number(1), number(2), number(3))
case "shot": MainActor.assumeIsolated { later { try await shot() } }
case "ocr": MainActor.assumeIsolated { later { try await ocr(args[1]) } }
case "record": MainActor.assumeIsolated { later { try await record(args[1], Double(number(2)), number(3), number(4)) } }
default: print("usage: SwiftBaseline telemetry | disk <folder> | stitch <w> <h> <rows> | shot | ocr <picture> | record <mp4> <s> <w> <h>")
}
