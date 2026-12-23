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
        // Bare 'A' without Cmd/Opt/Ctrl is not allowed as global hotkey
        let bareA = ScreenshotHotkeyConfig(keyCode: 0, carbonModifiers: 0)
        XCTAssertFalse(bareA.isAllowed)
    }
}
