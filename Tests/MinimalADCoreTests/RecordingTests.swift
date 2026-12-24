import XCTest
@testable import MinimalADCore

final class RecordingTests: XCTestCase {

    // MARK: - VideoFormat

    func testVideoFormatKeepsSizeWithoutScaling() throws {
        let cases: [(Int, Int, Int, Int)] = [
            (1920, 1080, 1920, 1080),
            (3840, 2160, 3840, 2160),
            (801, 603, 800, 602), // H.264 needs even dimensions
            (64, 65, 64, 64)
        ]
        for (w, h, expW, expH) in cases {
            let format = try VideoFormat.forArea(width: w, height: h)
            XCTAssertEqual(format.width, expW)
            XCTAssertEqual(format.height, expH)
        }
    }

    func testVideoFormatScalesLargeAreasDownAndKeepsAspectRatio() throws {
        let cases: [(Int, Int)] = [(7680, 2160), (5120, 2880), (2160, 7680)]
        for (w, h) in cases {
            let format = try VideoFormat.forArea(width: w, height: h)
            XCTAssertLessThanOrEqual(max(format.width, format.height), 4096)
            XCTAssertLessThanOrEqual(format.width * format.height, 4096 * 2304)
            XCTAssertEqual(format.width % 2 + format.height % 2, 0)
            XCTAssertEqual(Double(w) / Double(h), Double(format.width) / Double(format.height), accuracy: 0.01)
        }
    }

    func testVideoFormatRejectsTooSmallAreas() {
        XCTAssertThrowsError(try VideoFormat.forArea(width: 63, height: 500))
        XCTAssertThrowsError(try VideoFormat.forArea(width: 500, height: 63))
    }

    func testVideoFormatLimitsBitRate() throws {
        XCTAssertEqual(try VideoFormat.forArea(width: 64, height: 64).bitRate, 1_000_000)
        let hd = try VideoFormat.forArea(width: 1920, height: 1080).bitRate
        XCTAssertTrue((5_000_000...8_000_000).contains(hd))
        let uhd = try VideoFormat.forArea(width: 4096, height: 2304).bitRate
        XCTAssertTrue((20_000_000...30_000_000).contains(uhd))
    }

    // MARK: - RecordingArea

    func testRecordingAreaResizeStaysInBoundsAndAboveMinSize() {
        let start = PixelRect(x: 100, y: 200, width: 300, height: 200)
        let bounds = PixelRect(x: -500, y: 0, width: 2500, height: 1000)

        let cases: [(SelectionEdge, Int, Int, PixelRect)] = [
            ([.left, .top], -30, 20, PixelRect(x: 70, y: 220, width: 330, height: 180)),
            (.right, 50, 999, PixelRect(x: 100, y: 200, width: 350, height: 200)),
            ([.left, .top], -900, -900, PixelRect(x: -500, y: 0, width: 900, height: 400)),
            ([.right, .bottom], 9000, 9000, PixelRect(x: 100, y: 200, width: 1900, height: 800)),
            ([.left, .top], 900, 900, PixelRect(x: 336, y: 336, width: 64, height: 64)),
            ([.right, .bottom], -900, -900, PixelRect(x: 100, y: 200, width: 64, height: 64))
        ]
        for (edges, dx, dy, expected) in cases {
            let result = RecordingArea.resize(start, edges: edges, dx: dx, dy: dy, bounds: bounds)
            XCTAssertEqual(result, expected)
        }
    }

    // MARK: - AudioTimeline

    func testAudioTimelineJoinsPacketsWithSmallTimingErrors() {
        let timeline = AudioTimeline()
        let r1 = timeline.add(start: 0, frames: 480)
        XCTAssertEqual(r1.silence, 0); XCTAssertEqual(r1.skip, 0)
        let r2 = timeline.add(start: 500, frames: 480)
        XCTAssertEqual(r2.silence, 0); XCTAssertEqual(r2.skip, 0)
        let r3 = timeline.add(start: 940, frames: 480)
        XCTAssertEqual(r3.silence, 0); XCTAssertEqual(r3.skip, 0)
        XCTAssertEqual(timeline.position, 1440)
    }

    func testAudioTimelineFillsGapsAndDropsLateAudio() {
        let timeline = AudioTimeline()
        let r1 = timeline.add(start: 48_000, frames: 480)
        XCTAssertEqual(r1.silence, 48_000); XCTAssertEqual(r1.skip, 0)
        let r2 = timeline.add(start: 48_480 - 4800, frames: 9600)
        XCTAssertEqual(r2.silence, 0); XCTAssertEqual(r2.skip, 4800)
        XCTAssertEqual(timeline.position, 48_480 + 4800)
        let r3 = timeline.add(start: -48_000, frames: 480)
        XCTAssertEqual(r3.silence, 0); XCTAssertEqual(r3.skip, 480)
        XCTAssertEqual(timeline.position, 48_480 + 4800)
    }

    func testAudioTimelineKeepsUpDuringSilenceWhileLeavingRoomForLateSound() {
        let timeline = AudioTimeline()
        XCTAssertEqual(timeline.fillGap(now: 9600), 0)
        XCTAssertEqual(timeline.fillGap(now: 48_000), 38_400)
        let r = timeline.add(start: 38_400, frames: 480)
        XCTAssertEqual(r.silence, 0); XCTAssertEqual(r.skip, 0)
        XCTAssertEqual(timeline.fillTo(end: 48_000), 48_000 - 38_880)
        XCTAssertEqual(timeline.fillTo(end: 100), 0)
    }

    // MARK: - PointerEffects

    func testPointerEffectsDrawHaloAndClickRingThatDisappears() {
        let effects = PointerEffects(scale: 1)
        var pixels = [UInt32](repeating: 0, count: 200 * 200)
        effects.click(x: 100, y: 100, right: false, now: 0)
        pixels.withUnsafeMutableBufferPointer { buf in
            effects.draw(pixels: buf, width: 200, height: 200, pointer: nil, held: nil, now: 0)
        }
        XCTAssertEqual(pixels[100 * 200 + 100], 0)
        XCTAssertEqual(pixels[100 * 200 + 110], PointerEffects.leftColor)

        pixels = [UInt32](repeating: 0, count: 200 * 200)
        pixels.withUnsafeMutableBufferPointer { buf in
            effects.draw(pixels: buf, width: 200, height: 200, pointer: nil, held: nil, now: PointerEffects.ringTime)
        }
        XCTAssertTrue(pixels.allSatisfy { $0 == 0 })

        pixels.withUnsafeMutableBufferPointer { buf in
            effects.draw(pixels: buf, width: 200, height: 200, pointer: (100, 100), held: nil, now: PointerEffects.ringTime)
        }
        XCTAssertNotEqual(pixels[100 * 200 + 100], 0)
        XCTAssertEqual(pixels[100 * 200 + 130], 0)
    }

    func testPointerEffectsClipSafelyAtEdges() {
        let points: [(Int, Int)] = [(0, 0), (199, 99), (-20, 50), (-5000, 9000)]
        for effect in [MouseEffect.colors, .lens] {
            for (x, y) in points {
                let effects = PointerEffects(scale: 2)
                effects.effect = effect
                effects.click(x: x, y: y, right: true, now: 0)
                var pixels = [UInt32](repeating: 0xFF202020, count: 200 * 100)
                for ms in stride(from: 0, to: 2000, by: 100) {
                    pixels.withUnsafeMutableBufferPointer { buf in
                        effects.draw(
                            pixels: buf,
                            width: 200,
                            height: 100,
                            pointer: (x, y),
                            held: PointerEffects.rightColor,
                            now: Double(ms) / 1000.0
                        )
                    }
                }
            }
        }
    }

    func testPointerEffectsShowEitherColorsOrLens() {
        let size = 600
        let cases: [(MouseEffect, Bool, Bool)] = [
            (.colors, true, false),
            (.lens, false, true),
            (.none, false, false)
        ]
        for (effect, expectColors, expectLens) in cases {
            var pixels = [UInt32](repeating: 0x00808080, count: size * size)
            for y in 0..<size {
                pixels[y * size + 340] = 0
            }
            let effects = PointerEffects(scale: 1)
            effects.effect = effect
            effects.click(x: 300, y: 300, right: false, now: 0)
            pixels.withUnsafeMutableBufferPointer { buf in
                effects.draw(pixels: buf, width: size, height: size, pointer: (300, 300), held: PointerEffects.leftColor, now: 0.3)
            }
            let hasColor = pixels.contains { ($0 & 0xFF) != (($0 >> 16) & 0xFF) }
            XCTAssertEqual(hasColor, expectColors, "Effect \(effect) color check failed")
            let lineMoved = pixels[250 * size + 340] != 0
            XCTAssertEqual(lineMoved, expectLens, "Effect \(effect) lens check failed")
        }
    }

    func testPointerEffectsLensEnlargesClickedPlaceTemporarilyAndClosesWhenPointerLeaves() {
        let size = 600
        let click = 300
        let effects = PointerEffects(scale: 1)
        effects.effect = .lens
        effects.click(x: click, y: click, right: false, now: 0)

        func lineDistance(now: TimeInterval, pointerX: Int) -> Int {
            var pixels = [UInt32](repeating: 0, count: size * size)
            for y in 0..<size {
                pixels[y * size + click + 50] = 0x00FF00
            }
            pixels.withUnsafeMutableBufferPointer { buf in
                effects.draw(pixels: buf, width: size, height: size, pointer: (pointerX, click), held: nil, now: now)
            }
            var bestD = 45
            var bestScore = Int.min
            for d in 45..<(45 + 65) {
                let p = pixels[click * size + click + d]
                let score = Int((p >> 8) & 0xFF) - Int(p & 0xFF)
                if score > bestScore {
                    bestScore = score
                    bestD = d
                }
            }
            return bestD
        }

        XCTAssertEqual(lineDistance(now: 0, pointerX: click), 50)
        let growing = lineDistance(now: PointerEffects.lensGrowTime / 2.0, pointerX: click)
        XCTAssertTrue((60...80).contains(growing), "Expected growing line in 60...80, got \(growing)")
        let zoomed = lineDistance(now: 0.7, pointerX: click)
        XCTAssertTrue((89...91).contains(zoomed), "Expected zoomed line in 89...91, got \(zoomed)")
        let shrinking = lineDistance(now: PointerEffects.lensTime, pointerX: click)
        XCTAssertTrue((50...140).contains(shrinking))
        XCTAssertEqual(lineDistance(now: PointerEffects.lensTime + PointerEffects.lensGrowTime * 2.0, pointerX: click), 50)

        // Leaving the clicked place closes the lens early.
        let again: TimeInterval = 5.0
        effects.click(x: click, y: click, right: false, now: again)
        _ = lineDistance(now: again, pointerX: click)
        _ = lineDistance(now: again + PointerEffects.lensGrowTime, pointerX: click)
        _ = lineDistance(now: again + PointerEffects.lensGrowTime, pointerX: click - 100)
        XCTAssertEqual(lineDistance(now: again + PointerEffects.lensGrowTime * 2.0, pointerX: click - 100), 50)
    }

    // MARK: - Config & SaveFolderResolver

    func testAppConfigBackwardCompatibleDecodingAndNormalization() throws {
        let legacyJson = """
        {
          "theme": "Sunny",
          "language": "en-US"
        }
        """.data(using: .utf8)!

        var decoded = try JSONDecoder().decode(AppConfig.self, from: legacyJson)
        XCTAssertEqual(decoded.recordingHotkey, .recordingDefault)
        XCTAssertTrue(decoded.screenshotSelectActiveWindow)
        XCTAssertNil(decoded.screenshotSaveFolder)
        XCTAssertNil(decoded.recordingSaveFolder)
        XCTAssertEqual(decoded.recordingMouseEffect, .colors)

        // Duplicate screenshot and recording hotkey must be separated on normalize
        decoded.recordingHotkey = decoded.screenshotHotkey
        decoded.normalize()
        XCTAssertNotEqual(decoded.recordingHotkey, decoded.screenshotHotkey)
    }

    func testSaveFolderResolverFallsBackToDesktopAndChecksWritability() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MinimalAD_SaveFolderTest_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        XCTAssertTrue(SaveFolderResolver.isWritable(directory: tempDir.path))
        XCTAssertEqual(SaveFolderResolver.currentURL(configuredPath: tempDir.path).standardizedFileURL.path, tempDir.standardizedFileURL.path)

        let missingPath = tempDir.appendingPathComponent("does-not-exist").path
        XCTAssertFalse(SaveFolderResolver.isWritable(directory: missingPath))
        XCTAssertEqual(
            SaveFolderResolver.currentURL(configuredPath: missingPath).standardizedFileURL.path,
            SaveFolderResolver.desktopURL.standardizedFileURL.path
        )
        XCTAssertNil(SaveFolderResolver.normalizedForStorage(SaveFolderResolver.desktopPath))
    }
}
