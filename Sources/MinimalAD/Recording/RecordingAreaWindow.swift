import AppKit
import CoreGraphics
import MinimalADCore

final class RecordingAreaOverlayWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Full-screen frozen overlay on one display for choosing a screen recording area:
/// drag an area (>= 64×64 physical pixels), or click for the whole display.
@MainActor
final class RecordingAreaOverlayController: NSObject {
    let display: CapturedDisplay
    let displayInfo: RecordingDisplayInfo
    let lang: AppLanguage

    private let window: RecordingAreaOverlayWindow
    private let canvas: RecordingAreaCanvasView

    var onAreaChosen: ((PixelRect, RecordingDisplayInfo) -> Void)?
    var onCancelAll: (() -> Void)?

    init(display: CapturedDisplay, displayInfo: RecordingDisplayInfo, lang: AppLanguage, showHint: Bool) {
        self.display = display
        self.displayInfo = displayInfo
        self.lang = lang

        let frame = display.screen.frame
        let win = RecordingAreaOverlayWindow(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        win.animationBehavior = .none
        win.setFrame(frame, display: false)
        win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
        win.isOpaque = true
        win.hasShadow = false
        win.backgroundColor = .black
        win.sharingType = .none
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        win.acceptsMouseMovedEvents = true

        let view = RecordingAreaCanvasView(
            frame: NSRect(origin: .zero, size: frame.size),
            display: display,
            lang: lang,
            showHint: showHint
        )
        win.contentView = view

        self.window = win
        self.canvas = view
        super.init()

        view.onChosen = { [weak self] areaPixels in
            guard let self else { return }
            self.onAreaChosen?(areaPixels, self.displayInfo)
        }
        view.onCancel = { [weak self] in
            self?.onCancelAll?()
        }
    }

    func show(makeKey: Bool) {
        if makeKey {
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(canvas)
        } else {
            window.orderFront(nil)
        }
    }

    func close() {
        window.orderOut(nil)
        window.close()
    }
}

private final class RecordingAreaCanvasView: NSView {
    private static let clickTolerancePt: CGFloat = 4.0
    private static let accentColor = NSColor(srgbRed: 0x32 / 255.0, green: 0x85 / 255.0, blue: 1.0, alpha: 1.0)

    private let display: CapturedDisplay
    private let lang: AppLanguage
    private let showHint: Bool
    private var dragStartPt: NSPoint?
    private var currentRectPt: NSRect?

    var onChosen: ((PixelRect) -> Void)?
    var onCancel: (() -> Void)?

    init(frame: NSRect, display: CapturedDisplay, lang: AppLanguage, showHint: Bool) {
        self.display = display
        self.lang = lang
        self.showHint = showHint
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onCancel?()
            return
        }
        super.keyDown(with: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        onCancel?()
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        dragStartPt = pt
        currentRectPt = nil
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStartPt else { return }
        let cur = clampPoint(convert(event.locationInWindow, from: nil))
        let x = min(start.x, cur.x)
        let y = min(start.y, cur.y)
        let w = abs(cur.x - start.x)
        let h = abs(cur.y - start.y)
        currentRectPt = NSRect(x: x, y: y, width: w, height: h)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let start = dragStartPt else { return }
        let end = clampPoint(convert(event.locationInWindow, from: nil))
        dragStartPt = nil

        let dist = hypot(end.x - start.x, end.y - start.y)
        if dist <= Self.clickTolerancePt {
            let fullArea = PixelRect(x: 0, y: 0, width: display.pixelWidth, height: display.pixelHeight)
            onChosen?(fullArea)
            return
        }

        let areaPx = toPixelRect(start: start, end: end)
        if areaPx.width >= VideoFormat.minSize && areaPx.height >= VideoFormat.minSize {
            onChosen?(areaPx)
        } else {
            currentRectPt = nil
            needsDisplay = true
        }
    }

    private func clampPoint(_ pt: NSPoint) -> NSPoint {
        NSPoint(
            x: min(max(pt.x, 0), bounds.width),
            y: min(max(pt.y, 0), bounds.height)
        )
    }

    private func toPixelRect(start: NSPoint, end: NSPoint) -> PixelRect {
        let scale = Double(display.scale)
        let fullBounds = PixelRect(x: 0, y: 0, width: display.pixelWidth, height: display.pixelHeight)
        return SelectionGeometry.fromPoints(
            x1: Double(start.x) * scale,
            y1: Double(start.y) * scale,
            x2: Double(end.x) * scale,
            y2: Double(end.y) * scale,
            bounds: fullBounds
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // Draw frozen display image (flip vertically because isFlipped == true)
        ctx.saveGState()
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(display.image, in: NSRect(origin: .zero, size: bounds.size))
        ctx.restoreGState()

        // Dim overlay with even-odd cutout for selection
        ctx.saveGState()
        let dimPath = CGMutablePath()
        dimPath.addRect(bounds)
        if let sel = currentRectPt, sel.width >= 1, sel.height >= 1 {
            dimPath.addRect(sel)
        }
        ctx.addPath(dimPath)
        ctx.setFillColor(NSColor(white: 0, alpha: 0.42).cgColor)
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()

        // Top hint banner
        if showHint {
            let hintText = L10n.text("RecordDragHint", lang: lang)
            drawPill(text: hintText, centeredAtX: bounds.midX, topY: 26, fontSize: 13.5, ctx: ctx)
        }

        // Selection outline and pixel size label
        if let sel = currentRectPt, sel.width >= 2, sel.height >= 2 {
            let line: CGFloat = 2
            let outlineRect = sel.insetBy(dx: -line / 2, dy: -line / 2)
            ctx.setStrokeColor(Self.accentColor.cgColor)
            ctx.setLineWidth(line)
            ctx.stroke(outlineRect)

            let scale = Double(display.scale)
            let wPx = Int((Double(sel.width) * scale).rounded())
            let hPx = Int((Double(sel.height) * scale).rounded())
            let sizeStr = "\(wPx) × \(hPx)"
            let labelH: CGFloat = 24
            let labelY = (sel.minY - labelH - 8 >= 8) ? (sel.minY - labelH - 8) : (sel.minY + 8)
            drawPill(text: sizeStr, leftX: sel.minX, topY: labelY, fontSize: 12, ctx: ctx)
        }
    }

    private func drawPill(text: String, centeredAtX cx: CGFloat, topY: CGFloat, fontSize: CGFloat, ctx: CGContext) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let sz = str.size()
        let padX: CGFloat = 14
        let padY: CGFloat = 6
        let rect = NSRect(x: cx - (sz.width + padX * 2) / 2, y: topY, width: sz.width + padX * 2, height: sz.height + padY * 2)
        drawPillRect(rect, str: str, textSize: sz, ctx: ctx)
    }

    private func drawPill(text: String, leftX: CGFloat, topY: CGFloat, fontSize: CGFloat, ctx: CGContext) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let sz = str.size()
        let padX: CGFloat = 9
        let padY: CGFloat = 4
        let clampedX = min(max(leftX, 8), max(8, bounds.width - sz.width - padX * 2 - 8))
        let rect = NSRect(x: clampedX, y: topY, width: sz.width + padX * 2, height: sz.height + padY * 2)
        drawPillRect(rect, str: str, textSize: sz, ctx: ctx)
    }

    private func drawPillRect(_ rect: NSRect, str: NSAttributedString, textSize: NSSize, ctx: CGContext) {
        let path = CGPath(roundedRect: rect, cornerWidth: 7, cornerHeight: 7, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(NSColor(srgbRed: 0x13 / 255.0, green: 0x20 / 255.0, blue: 0x37 / 255.0, alpha: 0.94).cgColor)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(NSColor(white: 1, alpha: 0.16).cgColor)
        ctx.setLineWidth(1)
        ctx.strokePath()
        ctx.restoreGState()

        str.draw(at: NSPoint(x: rect.midX - textSize.width / 2, y: rect.midY - textSize.height / 2))
    }
}
