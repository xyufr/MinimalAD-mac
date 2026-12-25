import XCTest
@testable import MinimalADCore

final class ScreenshotTests: XCTestCase {
    private let desktop = PixelRect(x: -1920, y: 0, width: 3840, height: 1080)

    func testFromPointsNormalizesAndClamps() {
        XCTAssertEqual(
            SelectionGeometry.fromPoints(x1: 100, y1: 200, x2: 10, y2: 20, bounds: desktop),
            PixelRect(x: 10, y: 20, width: 90, height: 180)
        )
        XCTAssertEqual(
            SelectionGeometry.fromPoints(x1: -5000, y1: -5, x2: 10, y2: 5000, bounds: desktop),
            PixelRect(x: -1920, y: 0, width: 1930, height: 1080)
        )
    }

    func testMoveKeepsSizeAndBounds() {
        let start = PixelRect(x: 100, y: 100, width: 400, height: 300)
        XCTAssertEqual(
            SelectionGeometry.move(start, dx: -10, dy: 30, bounds: desktop),
            PixelRect(x: 90, y: 130, width: 400, height: 300)
        )
        XCTAssertEqual(
            SelectionGeometry.move(start, dx: 9999, dy: 9999, bounds: desktop),
            PixelRect(x: 1520, y: 780, width: 400, height: 300)
        )
        XCTAssertEqual(
            SelectionGeometry.move(start, dx: -9999, dy: -9999, bounds: desktop),
            PixelRect(x: -1920, y: 0, width: 400, height: 300)
        )
    }

    func testResizeChangesDraggedEdgesAndFlips() {
        let start = PixelRect(x: 100, y: 100, width: 200, height: 200)
        XCTAssertEqual(
            SelectionGeometry.resize(start, edges: .right, dx: 50, dy: 999, bounds: desktop),
            PixelRect(x: 100, y: 100, width: 250, height: 200)
        )
        XCTAssertEqual(
            SelectionGeometry.resize(start, edges: [.left, .top], dx: -20, dy: -10, bounds: desktop),
            PixelRect(x: 80, y: 90, width: 220, height: 210)
        )
        XCTAssertEqual(
            SelectionGeometry.resize(start, edges: .left, dx: 250, dy: 0, bounds: desktop),
            PixelRect(x: 300, y: 100, width: 50, height: 200)
        )
    }

    func testPlaceToolbarPrefersBelowThenAboveThenInside() {
        let monitor = PixelRect(x: 0, y: 0, width: 1920, height: 1080)
        let below = SelectionGeometry.placeToolbar(
            selection: PixelRect(x: 400, y: 200, width: 600, height: 400),
            width: 500, height: 40, gap: 8, monitor: monitor
        )
        XCTAssertEqual(below.x, 500)
        XCTAssertEqual(below.y, 608)

        let above = SelectionGeometry.placeToolbar(
            selection: PixelRect(x: 400, y: 700, width: 600, height: 380),
            width: 500, height: 40, gap: 8, monitor: monitor
        )
        XCTAssertEqual(above.x, 500)
        XCTAssertEqual(above.y, 652)

        let inside = SelectionGeometry.placeToolbar(
            selection: monitor,
            width: 500, height: 40, gap: 8, monitor: monitor
        )
        XCTAssertEqual(inside.x, 1420)
        XCTAssertEqual(inside.y, 1032)

        let narrowLeft = SelectionGeometry.placeToolbar(
            selection: PixelRect(x: 0, y: 0, width: 50, height: 100),
            width: 500, height: 40, gap: 8, monitor: monitor
        )
        XCTAssertEqual(narrowLeft.x, 0)
        XCTAssertEqual(narrowLeft.y, 108)
    }

    func testUndoHistoryUndoRedoAndBranchDiscard() {
        var history = UndoHistory<String>()
        XCTAssertFalse(history.undo())
        XCTAssertFalse(history.redo())

        history.add("a")
        history.add("b")
        XCTAssertTrue(history.undo())
        XCTAssertEqual(history.items, ["a"])
        XCTAssertTrue(history.redo())
        XCTAssertEqual(history.items, ["a", "b"])

        XCTAssertTrue(history.undo())
        history.add("c")
        XCTAssertFalse(history.canRedo)
        XCTAssertEqual(history.items, ["a", "c"])
    }

    func testScreenshotHotkeyValidation() {
        XCTAssertTrue(ScreenshotHotkeyConfig.default.isAllowed)
        XCTAssertEqual(ScreenshotHotkeyConfig.default.displayText, "⌥⌘A")
        XCTAssertTrue(ScreenshotHotkeyConfig.f1Preset.isAllowed)
        XCTAssertEqual(ScreenshotHotkeyConfig.f1Preset.displayText, "F1")
        let bareA = ScreenshotHotkeyConfig(keyCode: 0, carbonModifiers: 0)
        XCTAssertFalse(bareA.isAllowed)

        XCTAssertTrue(ScreenshotHotkeyConfig.f1Preset.matches(keyCode: 122, carbonModifiers: 0))
        XCTAssertFalse(ScreenshotHotkeyConfig.f1Preset.matches(keyCode: 122, carbonModifiers: ScreenshotHotkeyConfig.cmdFlag))
        XCTAssertTrue(ScreenshotHotkeyConfig.default.matches(
            keyCode: 0,
            carbonModifiers: ScreenshotHotkeyConfig.optionFlag | ScreenshotHotkeyConfig.cmdFlag
        ))
        XCTAssertFalse(ScreenshotHotkeyConfig.default.matches(keyCode: 0, carbonModifiers: ScreenshotHotkeyConfig.cmdFlag))
    }

    func testOcrTextChooseLanguageAndCleanLine() {
        XCTAssertEqual(OcrText.chooseLanguage(installed: ["en-US", "zh-Hans", "fr-FR"], saved: nil), "zh-Hans")
        XCTAssertEqual(OcrText.chooseLanguage(installed: ["en-US", "zh-Hans", "fr-FR"], saved: "fr-FR"), "fr-FR")
        XCTAssertEqual(OcrText.chooseLanguage(installed: ["en-US", "fr-FR"], saved: nil), "en-US")

        XCTAssertEqual(OcrText.cleanLine("你 好 ， 世 界 ！"), "你好，世界！")
        XCTAssertEqual(OcrText.cleanLine("Hello world 123"), "Hello world 123")
        XCTAssertEqual(OcrText.cleanLine("MinimalAD 截 图 工 具"), "MinimalAD 截图工具")
    }

    func testPdfImageWriterSplitsPagesAtPlainestRowAndWritesValidPdf() throws {
        // Blank row at y=84 inside last quarter [75..100)
        let pages = PdfImageWriter.splitRows(height: 180, rowsPerPage: 100) { y in
            y == 84 ? 0 : 10
        }
        XCTAssertEqual(pages.count, 2)
        XCTAssertEqual(pages[0].start, 0)
        XCTAssertEqual(pages[0].rows, 85)
        XCTAssertEqual(pages[1].start, 85)
        XCTAssertEqual(pages[1].rows, 95)

        let pdfData = try PdfImageWriter.encode(width: 40, height: 120) { y, row in
            for x in 0..<40 {
                row[x * 3] = UInt8((x * 5) % 256)
                row[x * 3 + 1] = UInt8((y * 2) % 256)
                row[x * 3 + 2] = 128
            }
        }
        let header = String(decoding: pdfData.prefix(8), as: UTF8.self)
        let trailer = String(decoding: pdfData.suffix(12), as: UTF8.self)
        XCTAssertEqual(header, "%PDF-1.4")
        XCTAssertTrue(trailer.contains("%%EOF"))
    }

    func testScrollStitcherJoinsScrollingFramesAndHandlesResize() {
        let w = 120
        let frameH = 100
        let pageH = 300

        // Synthetic page with unique high-contrast horizontal stripe patterns per row
        func makePageRow(_ y: Int) -> [UInt8] {
            var row = [UInt8](repeating: 255, count: w * 4)
            let isBand = (y % 7 == 0) || (y % 11 == 0)
            for x in 0..<w {
                let idx = x * 4
                let v: UInt8 = isBand ? UInt8((y * 19 + x * 7) & 0xFF) : UInt8((y * 3 + 20) & 0x7F)
                row[idx] = v
                row[idx + 1] = UInt8((Int(v) + (y * 13)) & 0xFF)
                row[idx + 2] = UInt8((Int(v) + (x * 5)) & 0xFF)
                row[idx + 3] = 255
            }
            return row
        }

        var fullPage = [UInt8]()
        fullPage.reserveCapacity(pageH * w * 4)
        for y in 0..<pageH {
            fullPage.append(contentsOf: makePageRow(y))
        }

        func sliceFrame(offsetY: Int, h: Int = frameH) -> [UInt8] {
            let start = offsetY * w * 4
            return Array(fullPage[start..<(start + h * w * 4)])
        }

        let stitcher = ScrollStitcher(width: w, height: frameH, first: sliceFrame(offsetY: 0))
        XCTAssertEqual(stitcher.height, 100)

        // Unchanged frame
        XCTAssertEqual(stitcher.add(sliceFrame(offsetY: 0)), .unchanged)
        XCTAssertEqual(stitcher.height, 100)

        // Scroll down by 40 rows
        XCTAssertEqual(stitcher.add(sliceFrame(offsetY: 40)), .added)
        XCTAssertEqual(stitcher.lastShift, 40)
        XCTAssertEqual(stitcher.height, 140)

        // Scroll down by another 45 rows
        XCTAssertEqual(stitcher.add(sliceFrame(offsetY: 85)), .added)
        XCTAssertEqual(stitcher.lastShift, 45)
        XCTAssertEqual(stitcher.height, 185)

        // Resize lower edge +20 rows
        stitcher.resize(sliceFrame(offsetY: 85, h: 120), height: 120)
        XCTAssertEqual(stitcher.height, 205)

        // Verify copied rows match the original synthetic page
        var extracted = [UInt8](repeating: 0, count: 205 * w * 4)
        stitcher.copyRows(firstRow: 0, rows: 205, into: &extracted)
        XCTAssertEqual(extracted, Array(fullPage[0..<(205 * w * 4)]))
    }

    func testScrollStitcherCompressesAndDecompressesTrimmedSlicesAccurately() {
        let w = 100
        let frameH = 80
        let pageH = 600

        var fullPage = [UInt8]()
        fullPage.reserveCapacity(pageH * w * 4)
        for y in 0..<pageH {
            let isBand = (y % 5 == 0) || (y % 9 == 0)
            for x in 0..<w {
                let v: UInt8 = isBand ? UInt8((y * 23 + x * 11) & 0xFF) : UInt8((y * 7 + 40) & 0x7F)
                fullPage.append(v)
                fullPage.append(UInt8((Int(v) + y * 5) & 0xFF))
                fullPage.append(UInt8((Int(v) + x * 3) & 0xFF))
                fullPage.append(255)
            }
        }

        func sliceFrame(_ offsetY: Int) -> [UInt8] {
            let start = offsetY * w * 4
            return Array(fullPage[start..<(start + frameH * w * 4)])
        }

        let stitcher = ScrollStitcher(width: w, height: frameH, first: sliceFrame(0))
        // Scroll 10 steps of 40px -> total height 480px (> 6x frameHeight), forcing zlib compression of early trimmed parts!
        for stepIdx in 1...10 {
            let res = stitcher.add(sliceFrame(stepIdx * 40))
            XCTAssertEqual(res, .added)
        }
        XCTAssertEqual(stitcher.height, 480)

        var extracted = [UInt8](repeating: 0, count: 480 * w * 4)
        stitcher.copyRows(firstRow: 0, rows: 480, into: &extracted)
        XCTAssertEqual(extracted, Array(fullPage[0..<(480 * w * 4)]))
    }

    func testAppReleaseParsingAndSha256Verification() throws {
        let sha = String(repeating: "a", count: 64)
        let json = """
        {
          "tag_name": "v1.0.6",
          "html_url": "https://github.com/xyufr/MinimalAD-mac/releases/tag/v1.0.6",
          "assets": [
            {
              "name": "MinimalAD-1.0.6.dmg",
              "browser_download_url": "https://github.com/xyufr/MinimalAD-mac/releases/download/v1.0.6/MinimalAD-1.0.6.dmg",
              "size": 3145728,
              "digest": "sha256:\(sha)"
            }
          ]
        }
        """.data(using: .utf8)!

        let newer = try AppRelease.parse(json: json, current: SemanticVersion(1, 0, 5))
        XCTAssertNotNil(newer)
        XCTAssertEqual(newer?.version, SemanticVersion(1, 0, 6))
        XCTAssertEqual(newer?.sha256, sha)

        let same = try AppRelease.parse(json: json, current: SemanticVersion(1, 0, 6))
        XCTAssertNil(same)

        // Known SHA-256 of "hello"
        XCTAssertTrue(AppUpdater.verifySha256(
            data: Data("hello".utf8),
            expectedHex: "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        ))
    }
}
