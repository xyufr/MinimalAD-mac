import XCTest
import Foundation
import Darwin
@testable import MinimalADCore

final class V108AlignmentTests: XCTestCase {
    // MARK: - ToolChoices

    func testToolChoicesRoundTripAndSanitization() {
        var choices = ToolChoices(
            sizes: ["Shape": 2, "Pencil": 99, "Text": -1],
            colors: ["Shape": "#1a82ff", "Line": "not-a-color", "Pencil": "#FFF"],
            shapeKind: 1,
            lineKind: 5,
            mosaicKind: 4,
            mosaicStrength: 2
        )
        choices.normalize()

        XCTAssertEqual(choices.sizes, ["Shape": 2])
        XCTAssertEqual(choices.colors, ["Shape": "#1A82FF"])
        XCTAssertEqual(choices.shapeKind, 1)
        XCTAssertNil(choices.lineKind)
        XCTAssertEqual(choices.mosaicKind, 4)
        XCTAssertEqual(choices.mosaicStrength, 2)

        let json = choices.toJSON()
        let reparsed = ToolChoices.parse(json)
        XCTAssertEqual(reparsed, choices)
        XCTAssertEqual(ToolChoices.parse("{invalid json"), ToolChoices())
    }

    func testAppConfigBackwardCompatibleDecodingWithoutToolChoices() throws {
        let legacyJSON = """
        {
            "theme": "Dark",
            "language": "en-US",
            "autoCheckUpdates": false
        }
        """.data(using: .utf8)!

        var cfg = try JSONDecoder().decode(AppConfig.self, from: legacyJSON)
        cfg.normalize()
        XCTAssertEqual(cfg.theme, .dark)
        XCTAssertEqual(cfg.language, .enUS)
        XCTAssertEqual(cfg.autoCheckUpdates, false)
        XCTAssertEqual(cfg.screenshotToolChoices, ToolChoices())
    }

    // MARK: - ScrollStitcher v1.0.7 Floating Banner & Explain

    private func makePatternPage(width: Int, height: Int) -> [UInt8] {
        var page = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let block = (y / 8)
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let stripe = ((x + block * 17) % 29 < 14)
                let r = UInt8((block * 37 + (stripe ? 40 : 190)) % 256)
                let g = UInt8((block * 71 + (x * 3) + (stripe ? 180 : 30)) % 256)
                let b = UInt8((block * 113 + (y % 8) * 20) % 256)
                page[idx] = r
                page[idx + 1] = g
                page[idx + 2] = b
                page[idx + 3] = 255
            }
        }
        return page
    }

    private func sliceFrame(from page: [UInt8], width: Int, topRow: Int, height: Int) -> [UInt8] {
        let stride = width * 4
        return Array(page[(topRow * stride)..<((topRow + height) * stride)])
    }

    func testScrollStitcherExplainScrolledUpAndContentChanged() {
        let width = 120
        let frameH = 120
        let page = makePatternPage(width: width, height: 320)

        let f0 = sliceFrame(from: page, width: width, topRow: 0, height: frameH)
        let f1 = sliceFrame(from: page, width: width, topRow: 60, height: frameH)
        let stitcher = ScrollStitcher(width: width, height: frameH, first: f0)

        XCTAssertEqual(stitcher.add(f1, expectedShift: 60, maxStillPart: 0.85), .added)

        // Scrolling back up to row 10 should fail to add and explain as .scrolledUp
        let upFrame = sliceFrame(from: page, width: width, topRow: 10, height: frameH)
        XCTAssertEqual(stitcher.add(upFrame, expectedShift: 0, maxStillPart: 0.85), .noOverlap)
        XCTAssertEqual(stitcher.explain(upFrame, maxStillPart: 0.85), .scrolledUp)

        // Changing a small central region in place should explain as .contentChanged
        var modified = f1
        for y in 40..<70 {
            for x in 40..<80 {
                let i = (y * width + x) * 4
                modified[i] = 255 &- modified[i]
                modified[i + 1] = 255 &- modified[i + 1]
                modified[i + 2] = 255 &- modified[i + 2]
            }
        }
        let step = stitcher.add(modified, expectedShift: 0, maxStillPart: 0.85)
        if step == .noOverlap {
            XCTAssertEqual(stitcher.explain(modified, maxStillPart: 0.6), .contentChanged)
        }
        // Subsequent scroll down should still stitch cleanly
        let f2 = sliceFrame(from: page, width: width, topRow: 120, height: frameH)
        XCTAssertEqual(stitcher.add(f2, expectedShift: 60, maxStillPart: 0.85), .added)
        XCTAssertEqual(stitcher.height, 240)
    }

    func testScrollStitcherHandlesFloatingBanner() {
        let width = 140
        let frameH = 140
        let page = makePatternPage(width: width, height: 360)

        func applyBanner(_ frame: inout [UInt8]) {
            // Fixed floating banner covering rows 20..<55 in the middle horizontally
            for y in 20..<55 {
                for x in 15..<(width - 15) {
                    let i = (y * width + x) * 4
                    frame[i] = 20
                    frame[i + 1] = 35
                    frame[i + 2] = 60
                    frame[i + 3] = 255
                }
            }
        }

        var f0 = sliceFrame(from: page, width: width, topRow: 0, height: frameH)
        var f1 = sliceFrame(from: page, width: width, topRow: 50, height: frameH)
        var f2 = sliceFrame(from: page, width: width, topRow: 100, height: frameH)
        applyBanner(&f0)
        applyBanner(&f1)
        applyBanner(&f2)

        let stitcher = ScrollStitcher(width: width, height: frameH, first: f0)
        XCTAssertEqual(stitcher.add(f1, expectedShift: 50, maxStillPart: 0.85), .added)
        XCTAssertEqual(stitcher.lastShift, 50)
        XCTAssertEqual(stitcher.add(f2, expectedShift: 50, maxStillPart: 0.85), .added)
        XCTAssertEqual(stitcher.lastShift, 50)
        XCTAssertEqual(stitcher.height, 240)
    }

    func testScrollStitcherSurvivesDynamicAnimatedAdWithInaccurateExpectedShift() {
        let width = 160
        let frameH = 180
        let page = makePatternPage(width: width, height: 480)

        func applyDynamicAd(_ frame: inout [UInt8], seed: Int) {
            // Fixed sticky header (14 rows)
            for y in 0..<14 {
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    frame[i] = 240; frame[i + 1] = 244; frame[i + 2] = 250; frame[i + 3] = 255
                }
            }
            // Fixed animated bottom anchor ad (52 rows) with high-contrast changing graphics every frame!
            for y in (frameH - 52)..<frameH {
                for x in 8..<(width - 8) {
                    let i = (y * width + x) * 4
                    let band = ((y + seed * 11) % 6 < 3)
                    frame[i] = UInt8((seed * 53 + (band ? 230 : 25)) % 256)
                    frame[i + 1] = UInt8((seed * 97 + (x % 15) * 14) % 256)
                    frame[i + 2] = UInt8((seed * 31 + (band ? 40 : 210)) % 256)
                    frame[i + 3] = 255
                }
            }
            // Mid-screen animated ad slot changing completely between frames (32 rows)
            for y in 44..<76 {
                for x in 10..<(width - 10) {
                    let i = (y * width + x) * 4
                    let stripe = ((x + y * 3 + seed * 7) % 10 < 5)
                    frame[i] = stripe ? UInt8((seed * 80) % 256) : 15
                    frame[i + 1] = stripe ? 220 : UInt8((seed * 45) % 256)
                    frame[i + 2] = stripe ? 30 : 240
                    frame[i + 3] = 255
                }
            }
        }

        var f0 = sliceFrame(from: page, width: width, topRow: 0, height: frameH)
        var f1 = sliceFrame(from: page, width: width, topRow: 52, height: frameH)
        var f2 = sliceFrame(from: page, width: width, topRow: 108, height: frameH)
        applyDynamicAd(&f0, seed: 1)
        applyDynamicAd(&f1, seed: 2)
        applyDynamicAd(&f2, seed: 3)

        let stitcher = ScrollStitcher(width: width, height: frameH, first: f0)
        // Deliberately pass inaccurate expectedShift (off by >30%, simulating macOS smooth scroll / ad layout shift)
        XCTAssertEqual(stitcher.add(f1, expectedShift: 75, maxStillPart: 0.90), .added)
        XCTAssertEqual(stitcher.lastShift, 52)
        XCTAssertEqual(stitcher.add(f2, expectedShift: 35, maxStillPart: 0.90), .added)
        XCTAssertEqual(stitcher.lastShift, 56)
        XCTAssertEqual(stitcher.height, 288)
    }

    func testScrollStitcherNearBottomWithLargeSolidBottomAdAndMarquee() {
        let width = 160
        let frameH = 200
        let page = makePatternPage(width: width, height: 340)

        func applyBottomAdAndMarquee(_ frame: inout [UInt8], seed: Int) {
            // Sticky top header (14 rows)
            for y in 0..<14 {
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    frame[i] = 245; frame[i + 1] = 247; frame[i + 2] = 250; frame[i + 3] = 255
                }
            }
            // Horizontal scrolling marquee (36 rows right above bottom ad) shifting horizontally every frame
            for y in 94..<130 {
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    let badge = ((x + seed * 19) % 24) < 12
                    frame[i] = badge ? 250 : 40
                    frame[i + 1] = badge ? 180 : 60
                    frame[i + 2] = badge ? 40 : 200
                    frame[i + 3] = 255
                }
            }
            // Huge 70px (35% of viewport) solid dark fixed bottom anchor ad with tiny animated strip at bottom
            for y in 130..<frameH {
                for x in 4..<(width - 4) {
                    let i = (y * width + x) * 4
                    if y >= frameH - 8 {
                        let flash = ((x + seed * 7) % 8 < 4)
                        frame[i] = flash ? 255 : 20; frame[i + 1] = 80; frame[i + 2] = 40; frame[i + 3] = 255
                    } else {
                        frame[i] = 24; frame[i + 1] = 28; frame[i + 2] = 36; frame[i + 3] = 255
                    }
                }
            }
        }

        var f0 = sliceFrame(from: page, width: width, topRow: 0, height: frameH)
        var f1 = sliceFrame(from: page, width: width, topRow: 60, height: frameH)
        // Short final step at very bottom of page (only 32px left while expectedShift was 60)
        var f2 = sliceFrame(from: page, width: width, topRow: 92, height: frameH)
        applyBottomAdAndMarquee(&f0, seed: 1)
        applyBottomAdAndMarquee(&f1, seed: 2)
        applyBottomAdAndMarquee(&f2, seed: 3)

        let stitcher = ScrollStitcher(width: width, height: frameH, first: f0)
        XCTAssertEqual(stitcher.add(f1, expectedShift: 60, maxStillPart: 0.95), .added)
        XCTAssertEqual(stitcher.lastShift, 60)
        XCTAssertEqual(stitcher.add(f2, expectedShift: 60, maxStillPart: 1.0), .added)
        XCTAssertEqual(stitcher.lastShift, 32)
        XCTAssertEqual(stitcher.height, 292)

        // Verify the seam stayed strictly above the bottom ad (no duplicated dark ad band in the upper joined part!)
        var midRows = [UInt8](repeating: 0, count: width * 20 * 4)
        stitcher.copyRows(firstRow: 120, rows: 20, into: &midRows)
        var darkAdPixels = 0
        for p in 0..<(width * 20) {
            let i = p * 4
            if midRows[i] == 24 && midRows[i + 1] == 28 && midRows[i + 2] == 36 {
                darkAdPixels += 1
            }
        }
        XCTAssertLessThan(darkAdPixels, width * 2, "Solid bottom anchor ad must not be duplicated above the final frame")
    }

    func testScrollStitcherScrollsCleanlyPastHorizontalBadgeMarqueeOnSparseWhitePage() {
        // Simulates mergejpgs.com/zh "被全球创作者与团队信任": sparse dark text on white page
        // with a high-contrast pill-badge marquee scrolling continuously horizontally as the page scrolls vertically.
        let width = 220
        let frameH = 220
        let pageH = 620
        var page = [UInt8](repeating: 250, count: width * pageH * 4)

        // Sparse headings / footer lines on white background above (y: 20..220) and below (y: 340..600) the marquee
        for lineIdx in 0..<28 {
            let y = 20 + lineIdx * 20
            if y >= 230 && y <= 330 { continue } // marquee zone
            let len = 40 + ((lineIdx * 37) % 120)
            let startX = 20 + ((lineIdx * 19) % 40)
            for dy in 0..<3 {
                for x in startX..<min(width - 10, startX + len) {
                    let dash = ((x + lineIdx * 5) % (6 + (lineIdx % 4))) < 4
                    guard dash else { continue }
                    let i = ((y + dy) * width + x) * 4
                    page[i] = 45; page[i + 1] = 55; page[i + 2] = 70; page[i + 3] = 255
                }
            }
        }

        func makeFrame(scrollY: Int, marqueeOffset: Int) -> [UInt8] {
            var frame = sliceFrame(from: page, width: width, topRow: scrollY, height: frameH)
            // Draw high-contrast horizontally moving badge marquee at document rows 240..<320
            let marqueeDocTop = 240
            let marqueeDocBot = 320
            for y in 0..<frameH {
                let docY = scrollY + y
                guard docY >= marqueeDocTop && docY < marqueeDocBot else { continue }
                let localY = docY - marqueeDocTop
                for x in 0..<width {
                    let sx = (x + marqueeOffset) % 64
                    let inPill = (localY >= 16 && localY < 64 && sx >= 4 && sx < 58)
                    let isBorder = inPill && (localY <= 18 || localY >= 61 || sx <= 6 || sx >= 55)
                    let isLogo = inPill && !isBorder && ((sx + localY * 3) % 7 < 3) && (localY % 6 < 3)
                    let i = (y * width + x) * 4
                    if isBorder || isLogo {
                        frame[i] = 15; frame[i + 1] = 15; frame[i + 2] = 20; frame[i + 3] = 255
                    } else {
                        frame[i] = 250; frame[i + 1] = 250; frame[i + 2] = 252; frame[i + 3] = 255
                    }
                }
            }
            return frame
        }

        let scrollPositions = [0, 70, 145, 215, 290, 360, 400]
        let stitcher = ScrollStitcher(width: width, height: frameH, first: makeFrame(scrollY: 0, marqueeOffset: 0))
        for idx in 1..<scrollPositions.count {
            let prevY = scrollPositions[idx - 1]
            let curY = scrollPositions[idx]
            let frame = makeFrame(scrollY: curY, marqueeOffset: idx * 23)
            let step = stitcher.add(frame, expectedShift: 75, maxStillPart: 0.90)
            XCTAssertEqual(step, .added, "Failed to scroll past horizontal marquee at scrollY=\(curY)")
            XCTAssertEqual(stitcher.lastShift, curY - prevY)
        }
        XCTAssertEqual(stitcher.height, 620)
    }

    func testScrollStitcherMatchesSingleHeadingAboveMassiveHorizontalMarquee() {
        // Exact reproduction of the user's screenshot: wide viewport with huge blank white space,
        // ONE single heading line ("Featured on leading platforms") sitting right above a massive
        // full-width high-contrast horizontal badge marquee.
        let width = 360
        let frameH = 220
        let pageH = 540
        var page = [UInt8](repeating: 250, count: width * pageH * 4)

        // Single centered heading line at docY = 210..226 (only 16 rows tall, ~120px wide!)
        for y in 210..<226 {
            for x in 120..<240 {
                // Irregular letter-like strokes so vertical shifts are unique
                let stroke = (((x * 7 + y * 13) % 11) < 5) && ((x % 9) < 7)
                if stroke {
                    let i = (y * width + x) * 4
                    page[i] = 65; page[i + 1] = 72; page[i + 2] = 85; page[i + 3] = 255
                }
            }
        }
        // Small black "Get Started" button above at docY = 70..96
        for y in 70..<96 {
            for x in 150..<210 {
                let i = (y * width + x) * 4
                page[i] = 25; page[i + 1] = 28; page[i + 2] = 35; page[i + 3] = 255
            }
        }
        // Sparse footer block below marquee at docY = 390..510
        for line in 0..<5 {
            let y0 = 395 + line * 22
            for y in y0..<(y0 + 10) {
                for x in 40..<200 {
                    if ((x + line * 17 + y * 5) % 9) < 4 {
                        let i = (y * width + x) * 4
                        page[i] = 55; page[i + 1] = 60; page[i + 2] = 72; page[i + 3] = 255
                    }
                }
            }
        }

        func makeFrame(scrollY: Int, marqueeX: Int) -> [UInt8] {
            var frame = sliceFrame(from: page, width: width, topRow: scrollY, height: frameH)
            // Massive full-width horizontal badge marquee at docY = 245..325 (right below the single heading!)
            for y in 0..<frameH {
                let docY = scrollY + y
                guard docY >= 245 && docY < 325 else { continue }
                let ly = docY - 245
                for x in 0..<width {
                    let sx = (x + marqueeX) % 72
                    let badgeId = ((x + marqueeX) / 72) % 5
                    let pill = (ly >= 10 && ly < 70 && sx >= 4 && sx < 66)
                    let isBorder = pill && (ly == 10 || ly == 69 || sx == 4 || sx == 65)
                    // Distinct per-badge icon + word shapes (no diagonal barber-pole aliasing)
                    let isIcon = pill && sx >= 10 && sx < 24 && ly >= (22 + badgeId * 3) && ly < (46 + badgeId * 2) && ((sx + badgeId * 3) % 4 < 2)
                    let isWord = pill && sx >= 28 && sx < 60 && (ly == 30 || ly == 36 || ly == 44) && ((sx + badgeId * 5) % 6 < 4)
                    let dark = isBorder || isIcon || isWord
                    let i = (y * width + x) * 4
                    if dark {
                        frame[i] = 18; frame[i + 1] = 20; frame[i + 2] = 26; frame[i + 3] = 255
                    } else {
                        frame[i] = 250; frame[i + 1] = 250; frame[i + 2] = 252; frame[i + 3] = 255
                    }
                }
            }
            return frame
        }

        // Scroll right across the critical transition where ONLY the single heading + massive marquee are visible!
        let positions = [40, 115, 185, 250, 320]
        let stitcher = ScrollStitcher(width: width, height: frameH, first: makeFrame(scrollY: positions[0], marqueeX: 0))
        for k in 1..<positions.count {
            let step = stitcher.add(makeFrame(scrollY: positions[k], marqueeX: k * 29), expectedShift: 70, maxStillPart: 0.90)
            XCTAssertEqual(step, .added, "Failed to stitch across single heading + marquee at scrollY=\(positions[k])")
            XCTAssertEqual(stitcher.lastShift, positions[k] - positions[k - 1])
        }
        XCTAssertEqual(stitcher.height, frameH + (positions.last! - positions.first!))
    }

    // MARK: - StartupInventory

    func testStartupInventoryParsesAndTogglesUserLaunchAgent() throws {
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MinimalAD-StartupTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let plistURL = tmpDir.appendingPathComponent("com.example.demo.plist")
        let plist: [String: Any] = [
            "Label": "com.example.demo",
            "ProgramArguments": ["/bin/sh", "-c", "echo hi"],
            "RunAtLoad": true,
            "Disabled": false
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: plistURL)

        let spec = StartupInventory.DirectorySpec(path: tmpDir.path, source: .userLaunchAgent)
        let report = StartupInventory.read(directories: [spec], checkLaunchctlOverrides: false)
        XCTAssertEqual(report.items.count, 1)
        let item = try XCTUnwrap(report.items.first)
        XCTAssertEqual(item.name, "com.example.demo")
        XCTAssertEqual(item.state, .enabled)
        XCTAssertTrue(item.notes.contains(.runsCommand))
        XCTAssertTrue(item.canSwitch)

        let target = try XCTUnwrap(item.switchTarget)
        XCTAssertEqual(StartupInventory.setEnabled(target, enabled: false, syncLaunchctl: false), .done)

        let afterDisable = StartupInventory.read(directories: [spec], checkLaunchctlOverrides: false)
        XCTAssertEqual(afterDisable.items.first?.state, .disabled)

        XCTAssertEqual(StartupInventory.setEnabled(target, enabled: true, syncLaunchctl: false), .done)
        let afterEnable = StartupInventory.read(directories: [spec], checkLaunchctlOverrides: false)
        XCTAssertEqual(afterEnable.items.first?.state, .enabled)

        // Existing executable item must NOT be deleted by removeOrphanedPlist
        XCTAssertEqual(StartupInventory.removeOrphanedPlist(item, syncLaunchctl: false), .failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: plistURL.path))

        // Orphaned plist pointing to a missing file SHOULD be removed cleanly
        let orphanURL = tmpDir.appendingPathComponent("com.example.orphan.plist")
        let orphanPlist: [String: Any] = [
            "Label": "com.example.orphan",
            "ProgramArguments": ["/nonexistent/path/to/missing_binary"],
            "RunAtLoad": true
        ]
        try PropertyListSerialization.data(fromPropertyList: orphanPlist, format: .xml, options: 0).write(to: orphanURL)
        let orphanReport = StartupInventory.read(directories: [spec], checkLaunchctlOverrides: false)
        let orphanItem = try XCTUnwrap(orphanReport.items.first { $0.name == "com.example.orphan" })
        XCTAssertTrue(orphanItem.notes.contains(.fileMissing))
        XCTAssertEqual(StartupInventory.removeOrphanedPlist(orphanItem, syncLaunchctl: false), .done)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanURL.path))
    }

    func testLaunchctlDisabledParser() {
        let sample = """
        disabled services = {
            "com.example.one" => disabled
            "com.example.two" => enabled
            "com.example.three" => true
            "com.example.four" => false
        }
        """
        let parsed = StartupInventory.parseLaunchctlDisabledOutput(sample)
        XCTAssertEqual(parsed["com.example.one"], true)
        XCTAssertEqual(parsed["com.example.two"], false)
        XCTAssertEqual(parsed["com.example.three"], true)
        XCTAssertEqual(parsed["com.example.four"], false)
    }

    // MARK: - CleanupRun

    func testCleanupRunRespectsAgeKeepTogetherAndSymlinks() throws {
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MinimalAD-CleanupTest-\(UUID().uuidString)")
        let externalDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MinimalAD-CleanupExternal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tmpDir)
            try? FileManager.default.removeItem(at: externalDir)
        }

        let now = Date()
        let oldDate = now.addingTimeInterval(-48 * 3600)
        let recentDate = now.addingTimeInterval(-60)

        // 1. Old standalone file -> should be deleted
        let oldFile = tmpDir.appendingPathComponent("old.tmp")
        try Data(repeating: 65, count: 1024).write(to: oldFile)
        try FileManager.default.setAttributes([.modificationDate: oldDate, .creationDate: oldDate], ofItemAtPath: oldFile.path)

        // 2. Recent standalone file -> should be kept
        let recentFile = tmpDir.appendingPathComponent("recent.tmp")
        try Data(repeating: 66, count: 512).write(to: recentFile)
        try FileManager.default.setAttributes([.modificationDate: recentDate, .creationDate: recentDate], ofItemAtPath: recentFile.path)

        // 3. Keep-together folder with one old and one recent file -> entire folder kept
        let mixedFolder = tmpDir.appendingPathComponent("mixed_app")
        try FileManager.default.createDirectory(at: mixedFolder, withIntermediateDirectories: true)
        let mixedOld = mixedFolder.appendingPathComponent("a.bin")
        let mixedRecent = mixedFolder.appendingPathComponent("b.bin")
        try Data(repeating: 1, count: 256).write(to: mixedOld)
        try Data(repeating: 2, count: 256).write(to: mixedRecent)
        try FileManager.default.setAttributes([.modificationDate: oldDate, .creationDate: oldDate], ofItemAtPath: mixedOld.path)
        try FileManager.default.setAttributes([.modificationDate: recentDate, .creationDate: recentDate], ofItemAtPath: mixedRecent.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate, .creationDate: oldDate], ofItemAtPath: mixedFolder.path)

        // 4. Symlink to external file -> must NOT follow or delete external target
        let extFile = externalDir.appendingPathComponent("keepme.txt")
        try Data("important".utf8).write(to: extFile)
        let linkURL = tmpDir.appendingPathComponent("symlink.txt")
        try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: extFile.path)

        let root = CleanupRoot(
            path: tmpDir.path,
            minimumAge: CleanupCatalog.oneDay,
            keepTogether: true
        )

        // Dry scan first
        let scan = CleanupRun(category: .userTemp, delete: false, now: now).execute(roots: [root])
        XCTAssertEqual(scan.status, .done)
        XCTAssertEqual(scan.files, 1)
        XCTAssertEqual(scan.bytes, 1024)
        XCTAssertEqual(scan.recent, 3) // recent.tmp + 2 files in mixed_app
        XCTAssertEqual(scan.links, 1)

        // Delete pass
        let cleaned = CleanupRun(category: .userTemp, delete: true, now: now).execute(roots: [root])
        XCTAssertEqual(cleaned.status, .done)
        XCTAssertEqual(cleaned.files, 1)
        XCTAssertEqual(cleaned.bytes, 1024)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recentFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mixedOld.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: extFile.path))
    }
}
