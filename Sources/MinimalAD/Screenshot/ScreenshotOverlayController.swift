import AppKit
import CoreGraphics
import MinimalADCore

final class ScreenshotOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
final class ScreenshotOverlayController: NSObject {
    let display: CapturedDisplay
    private let panel: ScreenshotOverlayPanel
    private let canvasView: ScreenshotCanvasView
    private let lang: AppLanguage

    var onSelectionStarted: ((ScreenshotOverlayController) -> Void)?
    var onPinRequested: ((CGImage, NSRect) -> Void)?
    var onDismissAll: (() -> Void)?

    init(display: CapturedDisplay, lang: AppLanguage) {
        self.display = display
        self.lang = lang

        let frame = display.screen.frame
        let p = ScreenshotOverlayPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .screenSaver
        p.isOpaque = true
        p.backgroundColor = .black
        p.hasShadow = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.acceptsMouseMovedEvents = true
        self.panel = p

        self.canvasView = ScreenshotCanvasView(display: display, lang: lang)
        super.init()

        canvasView.frame = NSRect(origin: .zero, size: frame.size)
        p.contentView = canvasView

        canvasView.onSelectionStarted = { [weak self] in
            guard let self else { return }
            self.onSelectionStarted?(self)
        }
        canvasView.onPinRequested = { [weak self] cgImage, localTopLeftRect in
            guard let self else { return }
            // Convert top-left local rect to Cocoa bottom-left screen rect
            let screenFrame = self.display.screen.frame
            let screenRect = NSRect(
                x: screenFrame.minX + localTopLeftRect.minX,
                y: screenFrame.maxY - localTopLeftRect.maxY,
                width: localTopLeftRect.width,
                height: localTopLeftRect.height
            )
            self.onPinRequested?(cgImage, screenRect)
            self.onDismissAll?()
        }
        canvasView.onFinish = { [weak self] in
            self?.onDismissAll?()
        }
    }

    func show(makeKey: Bool) {
        panel.setFrame(display.screen.frame, display: true)
        if makeKey {
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(canvasView)
        } else {
            panel.orderFront(nil)
        }
    }

    func clearSelection() {
        canvasView.clearSelection()
    }

    func close() {
        panel.orderOut(nil)
        panel.close()
    }
}

// MARK: - Interactive Canvas + Toolbar + OptionsBar + Magnifier

private final class ScreenshotCanvasView: NSView {
    private enum DragMode {
        case none, select, move, resize, draw
    }

    private struct ToolStyle {
        var color: NSColor
        var sizeIndex: Int = 1
    }

    private static let redColor = NSColor(srgbRed: 0xF5/255, green: 0x22/255, blue: 0x2D/255, alpha: 1)
    private static let yellowColor = NSColor(srgbRed: 0xFF/255, green: 0xD6/255, blue: 0x00/255, alpha: 1)
    private static let accentColor = NSColor(srgbRed: 0x1A/255, green: 0x82/255, blue: 1.0, alpha: 1)

    private var paletteColors: [NSColor] = [
        NSColor(srgbRed: 0xF5/255, green: 0x22/255, blue: 0x2D/255, alpha: 1),
        NSColor(srgbRed: 0xFA/255, green: 0x8C/255, blue: 0x16/255, alpha: 1),
        NSColor(srgbRed: 0xFF/255, green: 0xD6/255, blue: 0x00/255, alpha: 1),
        NSColor(srgbRed: 0x2F/255, green: 0xB3/255, blue: 0x44/255, alpha: 1),
        NSColor(srgbRed: 0x1A/255, green: 0x82/255, blue: 1.0, alpha: 1),
        NSColor(srgbRed: 0x8E/255, green: 0x44/255, blue: 0xEC/255, alpha: 1),
        NSColor(srgbRed: 0x1F/255, green: 0x1F/255, blue: 0x1F/255, alpha: 1),
        NSColor.white
    ]
    private let fixedColorCount = 8

    private let display: CapturedDisplay
    private let lang: AppLanguage
    private lazy var mosaicImage: CGImage? = display.makeMosaicImage(blockSize: Int(round(12 * display.scale)))

    private var history = UndoHistory<ScreenshotAnnotation>()
    private var selection: PixelRect = .zero
    private var dragStartSelection: PixelRect = .zero
    private var dragMode: DragMode = .none
    private var dragEdges: SelectionEdge = .none
    private var dragStartPoint: CGPoint = .zero

    private var activeTool: ScreenshotTool = .none
    private var shapeKind: ShapeKind = .rectangle
    private var lineKind: LineKind = .arrow
    private var toolStyles: [ScreenshotTool: ToolStyle] = [:]

    private var currentPoints: [CGPoint] = []
    private var drawingPolyline: Bool = false
    private var cursorPoint: CGPoint?
    private var copiedPixel: (Int, Int)?
    private var trackingArea: NSTrackingArea?

    // Floating UI subviews
    private let toolbarView = NSView()
    private let optionsBarView = NSView()
    private var toolButtons: [ScreenshotTool: NSButton] = [:]
    private var undoButton: NSButton!
    private var redoButton: NSButton!
    private var inlineTextField: NSTextField?

    var onSelectionStarted: (() -> Void)?
    var onPinRequested: ((CGImage, CGRect) -> Void)?
    var onFinish: (() -> Void)?

    private var canvasBoundsRect: PixelRect {
        PixelRect(x: 0, y: 0, width: Int(bounds.width), height: Int(bounds.height))
    }

    init(display: CapturedDisplay, lang: AppLanguage) {
        self.display = display
        self.lang = lang
        super.init(frame: NSRect(origin: .zero, size: display.screen.frame.size))

        for tool in ScreenshotTool.allCases {
            toolStyles[tool] = ToolStyle(color: tool == .marker ? Self.yellowColor : Self.redColor)
        }

        buildToolbar()
        buildOptionsBar()
        addSubview(toolbarView)
        addSubview(optionsBarView)
        toolbarView.isHidden = true
        optionsBarView.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingArea { removeTrackingArea(ta) }
        let ta = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(ta)
        trackingArea = ta
    }

    func clearSelection() {
        commitPending()
        selection = .zero
        history.clear()
        activeTool = .none
        updateToolbarVisibility()
        needsDisplay = true
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // 1. Frozen desktop background (unflip for CGImage)
        ctx.saveGState()
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .none
        ctx.draw(display.image, in: bounds)
        ctx.restoreGState()

        let hasSelection = !selection.isEmpty
        let selRect = CGRect(x: selection.x, y: selection.y, width: selection.width, height: selection.height)

        // 2. Annotations clipped to selection
        if hasSelection {
            ctx.saveGState()
            ctx.clip(to: selRect)
            for item in history.items {
                item.render(in: ctx, canvasSize: bounds.size, originalImage: display.image, mosaicImage: mosaicImage)
            }
            if let preview = buildPreview() {
                preview.render(in: ctx, canvasSize: bounds.size, originalImage: display.image, mosaicImage: mosaicImage)
            }
            ctx.restoreGState()
        }

        // 3. Dimming mask outside selection
        ctx.saveGState()
        ctx.setFillColor(NSColor(white: 0, alpha: 0.48).cgColor)
        if hasSelection {
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addRect(selRect)
            ctx.addPath(path)
            ctx.fillPath(using: .evenOdd)
        } else {
            ctx.fill(bounds)
        }
        ctx.restoreGState()

        // 4. Selection outline, 8 handles, and W x H size badge
        if hasSelection {
            let outlineRect = selRect.insetBy(dx: -1, dy: -1)
            ctx.setStrokeColor(Self.accentColor.cgColor)
            ctx.setLineWidth(2)
            ctx.stroke(outlineRect)

            let handleRadius: CGFloat = 4.5
            for handle in SelectionGeometry.handles {
                let pos = SelectionGeometry.handlePosition(for: selection, handle: handle)
                let hr = CGRect(
                    x: pos.x - handleRadius,
                    y: pos.y - handleRadius,
                    width: handleRadius * 2,
                    height: handleRadius * 2
                )
                ctx.setFillColor(Self.accentColor.cgColor)
                ctx.fillEllipse(in: hr)
                ctx.setStrokeColor(NSColor.white.cgColor)
                ctx.setLineWidth(1.5)
                ctx.strokeEllipse(in: hr)
            }

            drawSizeBadge(in: ctx, selRect: selRect)
        }

        // 5. Brush cursor preview or Color Picker magnifier
        if let p = cursorPoint {
            if activeTool == .colorPicker {
                drawMagnifier(in: ctx, at: p)
            } else if shouldShowBrushCursor(at: p) {
                drawBrushCursor(in: ctx, at: p)
            }
        }
    }

    private func drawSizeBadge(in ctx: CGContext, selRect: CGRect) {
        let pxW = Int(round(CGFloat(selection.width) * display.scale))
        let pxH = Int(round(CGFloat(selection.height) * display.scale))
        let text = "\(pxW) × \(pxH)"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let nsStr = NSAttributedString(string: text, attributes: attrs)
        let sz = nsStr.size()
        let badgeW = sz.width + 12
        let badgeH = sz.height + 5
        var bx = selRect.minX
        var by = selRect.minY - badgeH - 6
        if by < 4 {
            by = selRect.minY + 6
        }
        if bx + badgeW > bounds.width - 4 {
            bx = bounds.width - badgeW - 4
        }

        let badgeRect = CGRect(x: bx, y: by, width: badgeW, height: badgeH)
        let path = CGPath(roundedRect: badgeRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(NSColor(white: 0, alpha: 0.72).cgColor)
        ctx.fillPath()

        nsStr.draw(at: NSPoint(x: bx + 6, y: by + 2.5))
    }

    private func drawBrushCursor(in ctx: CGContext, at p: CGPoint) {
        let size = max(currentStrokeWidth, 6)
        let r = CGRect(x: p.x - size / 2, y: p.y - size / 2, width: size, height: size)
        if activeTool == .mosaic || activeTool == .eraser {
            ctx.setStrokeColor(Self.accentColor.cgColor)
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: r)
        } else {
            let color = (toolStyles[activeTool]?.color ?? Self.redColor)
                .withAlphaComponent(activeTool == .marker ? 0.5 : 1.0)
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: r)
        }
    }

    private func drawMagnifier(in ctx: CGContext, at p: CGPoint) {
        let px = min(max(Int(floor(p.x * display.scale)), 0), max(0, display.pixelWidth - 1))
        let py = min(max(Int(floor(p.y * display.scale)), 0), max(0, display.pixelHeight - 1))
        let color = display.colorAt(pixelX: px, pixelY: py)
        let hex = Self.toHex(color)
        let rgb = color.usingColorSpace(.sRGB) ?? color
        let r = Int(round(rgb.redComponent * 255))
        let g = Int(round(rgb.greenComponent * 255))
        let b = Int(round(rgb.blueComponent * 255))

        let boxW: CGFloat = 145
        let boxH: CGFloat = 186
        let gap: CGFloat = 18
        let mx = (p.x + gap + boxW <= bounds.width) ? (p.x + gap) : (p.x - gap - boxW)
        let my = (p.y + gap + boxH <= bounds.height) ? (p.y + gap) : (p.y - gap - boxH)
        let boxRect = CGRect(x: mx, y: my, width: boxW, height: boxH)

        let bgPath = CGPath(roundedRect: boxRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        ctx.addPath(bgPath)
        ctx.setFillColor(NSColor(white: 0.12, alpha: 0.92).cgColor)
        ctx.fillPath()
        ctx.addPath(bgPath)
        ctx.setStrokeColor(Self.accentColor.cgColor)
        ctx.setLineWidth(1.2)
        ctx.strokePath()

        // 15x15 zoomed pixel crop
        let gridSize = 15
        let half = gridSize / 2
        let viewRect = CGRect(x: mx + 5, y: my + 5, width: 135, height: 135)
        ctx.saveGState()
        ctx.clip(to: viewRect)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(viewRect)

        let cellSize: CGFloat = 135.0 / CGFloat(gridSize)
        for dy in -half...half {
            for dx in -half...half {
                let sx = px + dx
                let sy = py + dy
                if sx >= 0, sx < display.pixelWidth, sy >= 0, sy < display.pixelHeight {
                    let c = display.colorAt(pixelX: sx, pixelY: sy)
                    ctx.setFillColor(c.cgColor)
                    let cell = CGRect(
                        x: viewRect.minX + CGFloat(dx + half) * cellSize,
                        y: viewRect.minY + CGFloat(dy + half) * cellSize,
                        width: cellSize + 0.2,
                        height: cellSize + 0.2
                    )
                    ctx.fill(cell)
                }
            }
        }
        // Center pixel highlight
        let centerCell = CGRect(
            x: viewRect.minX + CGFloat(half) * cellSize,
            y: viewRect.minY + CGFloat(half) * cellSize,
            width: cellSize,
            height: cellSize
        )
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1)
        ctx.stroke(centerCell)
        ctx.setStrokeColor(NSColor.black.cgColor)
        ctx.stroke(centerCell.insetBy(dx: -1, dy: -1))
        ctx.restoreGState()

        // Color swatch + Hex
        let swatchRect = CGRect(x: mx + 6, y: my + 146, width: 15, height: 15)
        ctx.setFillColor(color.cgColor)
        ctx.fill(swatchRect)
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1)
        ctx.stroke(swatchRect)

        let hexStr = NSAttributedString(string: hex, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white
        ])
        hexStr.draw(at: NSPoint(x: mx + 27, y: my + 145))

        let detailText: String
        if let copied = copiedPixel, copied.0 == px && copied.1 == py {
            detailText = L10n.text("ShotColorCopied", lang: lang)
        } else {
            detailText = "RGB \(r), \(g), \(b)"
        }
        let detailStr = NSAttributedString(string: detailText, attributes: [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor(white: 0.82, alpha: 1)
        ])
        detailStr.draw(at: NSPoint(x: mx + 6, y: my + 165))
    }

    // MARK: - Pointer Input

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        cursorPoint = p
        if drawingPolyline && !currentPoints.isEmpty {
            currentPoints[currentPoints.count - 1] = snapLine(p, from: currentPoints[max(0, currentPoints.count - 2)], shift: event.modifierFlags.contains(.shift))
        }
        updateCursorShape(at: p)
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        cursorPoint = nil
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)

        let p = convert(event.locationInWindow, from: nil)
        cursorPoint = p

        if inlineTextField != nil {
            commitText()
            return
        }

        if drawingPolyline {
            if event.clickCount >= 2 {
                finishPolyline()
            } else {
                let snapped = snapLine(p, from: currentPoints[max(0, currentPoints.count - 2)], shift: event.modifierFlags.contains(.shift))
                currentPoints[currentPoints.count - 1] = snapped
                currentPoints.append(snapped)
                needsDisplay = true
            }
            return
        }

        if activeTool == .colorPicker {
            pickColor(at: p)
            return
        }

        let edges = hitTestEdges(at: p)
        let inside = !selection.isEmpty && selection.contains(x: p.x, y: p.y)

        if !edges.isEmpty {
            beginDrag(.resize, at: p)
            dragEdges = edges
        } else if activeTool == .none {
            if inside && event.clickCount == 2 {
                copyAndClose()
                return
            }
            if !inside {
                onSelectionStarted?()
            }
            beginDrag(inside ? .move : .select, at: p)
        } else if inside {
            if activeTool == .text {
                beginText(at: p)
                return
            }
            currentPoints = [p]
            if activeTool == .line && lineKind == .polyline {
                currentPoints.append(p)
                drawingPolyline = true
                needsDisplay = true
                return
            }
            beginDrag(.draw, at: p)
            needsDisplay = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        cursorPoint = p
        let dx = p.x - dragStartPoint.x
        let dy = p.y - dragStartPoint.y
        let shift = event.modifierFlags.contains(.shift)

        switch dragMode {
        case .select:
            selection = SelectionGeometry.fromPoints(
                x1: dragStartPoint.x,
                y1: dragStartPoint.y,
                x2: p.x,
                y2: p.y,
                bounds: canvasBoundsRect
            )
            updateToolbarVisibility()
        case .move:
            selection = SelectionGeometry.move(dragStartSelection, dx: dx, dy: dy, bounds: canvasBoundsRect)
            updateToolbarVisibility()
        case .resize:
            selection = SelectionGeometry.resize(dragStartSelection, edges: dragEdges, dx: dx, dy: dy, bounds: canvasBoundsRect)
            updateToolbarVisibility()
        case .draw:
            extendDrawing(to: p, shift: shift)
        case .none:
            break
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard dragMode != .none else { return }
        let finished = dragMode
        let preview = finished == .draw ? buildPreview() : nil
        dragMode = .none

        if finished == .draw {
            let needsExtent = (activeTool == .shape || activeTool == .line)
            if needsExtent, currentPoints.count >= 2 {
                let d = hypot(currentPoints.last!.x - currentPoints.first!.x, currentPoints.last!.y - currentPoints.first!.y)
                if d >= 2, let preview {
                    commit(preview)
                }
            } else if let preview {
                commit(preview)
            }
            currentPoints.removeAll()
        } else if selection.width < 3 || selection.height < 3 {
            selection = dragStartSelection
        }

        updateToolbarVisibility()
        updateCursorShape(at: convert(event.locationInWindow, from: nil))
        needsDisplay = true
    }

    override func rightMouseUp(with event: NSEvent) {
        guard dragMode == .none else { return }
        if drawingPolyline {
            finishPolyline()
        } else {
            cancelStep()
        }
    }

    override func keyDown(with event: NSEvent) {
        guard dragMode == .none else { return }
        if event.keyCode == 53 { // Esc
            cancelStep()
            return
        }
        guard inlineTextField == nil, !selection.isEmpty else {
            super.keyDown(with: event)
            return
        }

        let cmd = event.modifierFlags.contains(.command)
        let shift = event.modifierFlags.contains(.shift)

        if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
            if drawingPolyline {
                finishPolyline()
            } else {
                copyAndClose()
            }
            return
        }

        if cmd {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c":
                copyAndClose()
                return
            case "s":
                saveAndClose()
                return
            case "z":
                if shift { redo() } else { undo() }
                return
            case "y":
                redo()
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }

    // MARK: - Selection & Hit Testing

    private func beginDrag(_ mode: DragMode, at p: CGPoint) {
        dragMode = mode
        dragStartPoint = p
        dragStartSelection = selection
        updateToolbarVisibility()
    }

    private func hitTestEdges(at p: CGPoint) -> SelectionEdge {
        guard !selection.isEmpty else { return .none }
        let tol: CGFloat = 6
        if p.x < CGFloat(selection.x) - tol || p.x > CGFloat(selection.right) + tol ||
            p.y < CGFloat(selection.y) - tol || p.y > CGFloat(selection.bottom) + tol {
            return .none
        }
        var edges: SelectionEdge = .none
        if abs(p.x - CGFloat(selection.right)) <= tol { edges.insert(.right) }
        else if abs(p.x - CGFloat(selection.x)) <= tol { edges.insert(.left) }
        if abs(p.y - CGFloat(selection.bottom)) <= tol { edges.insert(.bottom) }
        else if abs(p.y - CGFloat(selection.y)) <= tol { edges.insert(.top) }
        return edges
    }

    private func shouldShowBrushCursor(at p: CGPoint) -> Bool {
        let edges = dragMode == .none && !drawingPolyline ? hitTestEdges(at: p) : .none
        let inside = dragMode == .draw || selection.contains(x: p.x, y: p.y)
        return edges.isEmpty && inside && (dragMode == .none || dragMode == .draw) &&
            (activeTool == .line || activeTool == .pencil || activeTool == .marker || activeTool == .mosaic || activeTool == .eraser)
    }

    private func updateCursorShape(at p: CGPoint) {
        if !toolbarView.isHidden && toolbarView.frame.contains(p) {
            NSCursor.arrow.set()
            return
        }
        if !optionsBarView.isHidden && optionsBarView.frame.contains(p) {
            NSCursor.arrow.set()
            return
        }
        if activeTool == .colorPicker {
            NSCursor.crosshair.set()
            return
        }
        let edges = dragMode == .resize ? dragEdges : (dragMode == .none && !drawingPolyline ? hitTestEdges(at: p) : .none)
        let inside = dragMode == .draw || selection.contains(x: p.x, y: p.y)

        if edges == .left || edges == .right {
            NSCursor.resizeLeftRight.set()
        } else if edges == .top || edges == .bottom {
            NSCursor.resizeUpDown.set()
        } else if !edges.isEmpty {
            NSCursor.crosshair.set()
        } else if dragMode == .move || (inside && activeTool == .none && dragMode == .none) {
            NSCursor.openHand.set()
        } else if inside && activeTool == .text {
            NSCursor.iBeam.set()
        } else {
            NSCursor.crosshair.set()
        }
    }

    // MARK: - Drawing & Annotations

    private var currentStrokeWidth: CGFloat {
        let idx = toolStyles[activeTool]?.sizeIndex ?? 1
        let base: CGFloat = [2.0, 4.0, 8.0][min(max(idx, 0), 2)]
        switch activeTool {
        case .marker: return base * 4
        case .mosaic, .eraser: return base * 6
        default: return base
        }
    }

    private var currentTextSize: CGFloat {
        let idx = toolStyles[.text]?.sizeIndex ?? 1
        return [16.0, 24.0, 40.0][min(max(idx, 0), 2)]
    }

    private func extendDrawing(to p: CGPoint, shift: Bool) {
        if activeTool == .shape || activeTool == .line {
            let end = activeTool == .shape ? snapSquare(p, from: currentPoints[0], shift: shift) : snapLine(p, from: currentPoints[0], shift: shift)
            if currentPoints.count == 1 {
                currentPoints.append(end)
            } else {
                currentPoints[1] = end
            }
        } else if let last = currentPoints.last, hypot(p.x - last.x, p.y - last.y) >= 1 {
            currentPoints.append(p)
        }
    }

    private func snapSquare(_ p: CGPoint, from origin: CGPoint, shift: Bool) -> CGPoint {
        guard shift else { return p }
        let dx = p.x - origin.x
        let dy = p.y - origin.y
        let side = max(abs(dx), abs(dy))
        return CGPoint(x: origin.x + (dx < 0 ? -side : side), y: origin.y + (dy < 0 ? -side : side))
    }

    private func snapLine(_ p: CGPoint, from origin: CGPoint, shift: Bool) -> CGPoint {
        guard shift else { return p }
        let dx = p.x - origin.x
        let dy = p.y - origin.y
        let len = hypot(dx, dy)
        let angle = round(atan2(dy, dx) / (.pi / 4)) * (.pi / 4)
        return CGPoint(x: origin.x + cos(angle) * len, y: origin.y + sin(angle) * len)
    }

    private func buildPreview() -> ScreenshotAnnotation? {
        guard !currentPoints.isEmpty else { return nil }
        let color = toolStyles[activeTool]?.color ?? Self.redColor
        switch activeTool {
        case .shape:
            guard currentPoints.count >= 2 else { return nil }
            return .shape(from: currentPoints[0], to: currentPoints[1], ellipse: shapeKind == .ellipse, color: color, width: currentStrokeWidth)
        case .line:
            guard currentPoints.count >= 2 else { return nil }
            return .line(points: currentPoints, arrow: lineKind != .straight, color: color, width: currentStrokeWidth)
        case .pencil:
            return .pencil(points: currentPoints, color: color, width: currentStrokeWidth)
        case .marker:
            return .marker(points: currentPoints, color: color, width: currentStrokeWidth)
        case .mosaic:
            return .mosaic(points: currentPoints, width: currentStrokeWidth)
        case .eraser:
            return .eraser(points: currentPoints, width: currentStrokeWidth)
        default:
            return nil
        }
    }

    private func finishPolyline() {
        drawingPolyline = false
        if currentPoints.count > 1 {
            currentPoints.removeLast()
        }
        if currentPoints.count >= 2, let ann = buildPreview() {
            commit(ann)
        }
        currentPoints.removeAll()
        needsDisplay = true
    }

    private func cancelPolyline() {
        drawingPolyline = false
        currentPoints.removeAll()
        needsDisplay = true
    }

    private func beginText(at p: CGPoint) {
        let color = toolStyles[.text]?.color ?? Self.redColor
        let size = currentTextSize
        let tf = NSTextField(frame: NSRect(x: p.x, y: p.y - size * 0.65, width: max(120, size * 6), height: size * 1.5))
        tf.font = NSFont.systemFont(ofSize: size, weight: .regular)
        tf.textColor = color
        tf.isBordered = true
        tf.drawsBackground = false
        tf.focusRingType = .none
        tf.wantsLayer = true
        tf.layer?.borderWidth = 1
        tf.layer?.borderColor = Self.accentColor.cgColor
        tf.target = self
        tf.action = #selector(onTextFieldCommit)
        addSubview(tf)
        inlineTextField = tf
        window?.makeFirstResponder(tf)
    }

    @objc private func onTextFieldCommit() {
        commitText()
    }

    private func commitText() {
        guard let tf = inlineTextField else { return }
        let text = tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = NSPoint(x: tf.frame.minX + 2, y: tf.frame.minY + 1)
        let color = tf.textColor ?? Self.redColor
        let fontSize = tf.font?.pointSize ?? currentTextSize
        removeTextField()
        if !text.isEmpty {
            commit(.text(text: text, origin: origin, color: color, fontSize: fontSize))
        }
    }

    private func removeTextField() {
        inlineTextField?.removeFromSuperview()
        inlineTextField = nil
        window?.makeFirstResponder(self)
    }

    private func commitPending() {
        commitText()
        if drawingPolyline {
            finishPolyline()
        }
    }

    private func commit(_ annotation: ScreenshotAnnotation) {
        history.add(annotation)
        updateHistoryButtons()
        needsDisplay = true
    }

    private func pickColor(at p: CGPoint) {
        let px = min(max(Int(floor(p.x * display.scale)), 0), max(0, display.pixelWidth - 1))
        let py = min(max(Int(floor(p.y * display.scale)), 0), max(0, display.pixelHeight - 1))
        let color = display.colorAt(pixelX: px, pixelY: py)

        if paletteColors.count > fixedColorCount {
            paletteColors.removeLast()
        }
        paletteColors.append(color)

        for t in [ScreenshotTool.shape, .line, .pencil, .text] {
            toolStyles[t]?.color = color
        }

        if ScreenshotOutput.copyText(Self.toHex(color)) {
            copiedPixel = (px, py)
        }
        rebuildOptionsBarContents()
        needsDisplay = true
    }

    private static func toHex(_ color: NSColor) -> String {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        let r = Int(round(rgb.redComponent * 255))
        let g = Int(round(rgb.greenComponent * 255))
        let b = Int(round(rgb.blueComponent * 255))
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    private func cancelStep() {
        if inlineTextField != nil {
            removeTextField()
        } else if drawingPolyline {
            cancelPolyline()
        } else if activeTool != .none {
            selectTool(.none)
        } else {
            onFinish?()
        }
    }

    // MARK: - Output Rendering

    private func renderResult() -> CGImage? {
        guard !selection.isEmpty else { return nil }
        let scale = display.scale
        let pxW = max(1, Int(round(CGFloat(selection.width) * scale)))
        let pxH = max(1, Int(round(CGFloat(selection.height) * scale)))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: pxW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }

        // Flip to top-left display-point coordinates shifted by selection origin
        ctx.translateBy(x: 0, y: CGFloat(pxH))
        ctx.scaleBy(x: scale, y: -scale)
        ctx.translateBy(x: -CGFloat(selection.x), y: -CGFloat(selection.y))

        // Base untouched screenshot
        ctx.saveGState()
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(display.image, in: bounds)
        ctx.restoreGState()

        // Render all annotations
        for item in history.items {
            item.render(in: ctx, canvasSize: bounds.size, originalImage: display.image, mosaicImage: mosaicImage)
        }

        return ctx.makeImage()
    }

    private func undo() {
        commitPending()
        if history.undo() {
            updateHistoryButtons()
            needsDisplay = true
        }
    }

    private func redo() {
        commitPending()
        if history.redo() {
            updateHistoryButtons()
            needsDisplay = true
        }
    }

    private func copyAndClose() {
        commitPending()
        if let img = renderResult(), ScreenshotOutput.copyImage(img) {
            onFinish?()
        }
    }

    private func saveAndClose() {
        commitPending()
        if let img = renderResult() {
            // Temporarily lower overlay so NSSavePanel appears cleanly on top
            window?.level = .normal
            let saved = ScreenshotOutput.saveImage(img, lang: lang)
            if saved {
                onFinish?()
            } else {
                window?.level = .screenSaver
                window?.makeKeyAndOrderFront(nil)
            }
        }
    }

    private func pinAndClose() {
        commitPending()
        if let img = renderResult() {
            let rect = CGRect(x: selection.x, y: selection.y, width: selection.width, height: selection.height)
            onPinRequested?(img, rect)
        }
    }

    // MARK: - Floating Toolbar & Options Bar

    private func styleBarView(_ view: NSView) {
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 0.97).cgColor
        view.layer?.borderColor = NSColor(srgbRed: 0.80, green: 0.80, blue: 0.80, alpha: 1).cgColor
        view.layer?.borderWidth = 1
        view.layer?.cornerRadius = 6
    }

    private func buildToolbar() {
        styleBarView(toolbarView)

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 4, bottom: 3, right: 4)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let tools: [(ScreenshotTool, String, String)] = [
            (.shape, "square.on.circle", "ShotShape"),
            (.line, "arrow.up.right", "ShotLine"),
            (.pencil, "pencil.tip", "ShotPencil"),
            (.marker, "highlighter", "ShotMarker"),
            (.mosaic, "checkerboard.rectangle", "ShotMosaic"),
            (.text, "textformat", "ShotText"),
            (.eraser, "eraser", "ShotEraser"),
            (.colorPicker, "eyedropper", "ShotPicker")
        ]

        for (tool, symbol, tipKey) in tools {
            let btn = makeIconButton(symbol: symbol, tooltip: L10n.text(tipKey, lang: lang))
            btn.target = self
            btn.action = #selector(onToolButtonClicked(_:))
            btn.tag = ScreenshotTool.allCases.firstIndex(of: tool) ?? 0
            toolButtons[tool] = btn
            stack.addArrangedSubview(btn)
        }

        stack.addArrangedSubview(makeSeparator())

        undoButton = makeIconButton(symbol: "arrow.uturn.backward", tooltip: L10n.text("ShotUndo", lang: lang))
        undoButton.target = self
        undoButton.action = #selector(onUndoClicked)
        stack.addArrangedSubview(undoButton)

        redoButton = makeIconButton(symbol: "arrow.uturn.forward", tooltip: L10n.text("ShotRedo", lang: lang))
        redoButton.target = self
        redoButton.action = #selector(onRedoClicked)
        stack.addArrangedSubview(redoButton)

        stack.addArrangedSubview(makeSeparator())

        let closeBtn = makeIconButton(symbol: "xmark", tooltip: L10n.text("ShotCloseHint", lang: lang))
        closeBtn.target = self
        closeBtn.action = #selector(onCloseClicked)
        stack.addArrangedSubview(closeBtn)

        let pinBtn = makeIconButton(symbol: "pin.fill", tooltip: L10n.text("ShotPin", lang: lang))
        pinBtn.target = self
        pinBtn.action = #selector(onPinClicked)
        stack.addArrangedSubview(pinBtn)

        let saveBtn = makeIconButton(symbol: "square.and.arrow.down", tooltip: L10n.text("ShotSaveHint", lang: lang))
        saveBtn.target = self
        saveBtn.action = #selector(onSaveClicked)
        stack.addArrangedSubview(saveBtn)

        let copyBtn = makeIconButton(symbol: "doc.on.doc", tooltip: L10n.text("ShotCopyHint", lang: lang))
        copyBtn.target = self
        copyBtn.action = #selector(onCopyClicked)
        stack.addArrangedSubview(copyBtn)

        toolbarView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: toolbarView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: toolbarView.trailingAnchor),
            stack.topAnchor.constraint(equalTo: toolbarView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: toolbarView.bottomAnchor)
        ])
        updateHistoryButtons()
    }

    private func buildOptionsBar() {
        styleBarView(optionsBarView)
        rebuildOptionsBarContents()
    }

    private func rebuildOptionsBarContents() {
        optionsBarView.subviews.forEach { $0.removeFromSuperview() }
        guard activeTool != .none && activeTool != .colorPicker else { return }

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 6, bottom: 3, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false

        // Shape sub-tools
        if activeTool == .shape {
            let rectBtn = makeIconButton(symbol: "rectangle", tooltip: L10n.text("ShotRectangle", lang: lang), selected: shapeKind == .rectangle)
            rectBtn.target = self
            rectBtn.action = #selector(onSelectRectShape)
            stack.addArrangedSubview(rectBtn)

            let ovalBtn = makeIconButton(symbol: "circle", tooltip: L10n.text("ShotEllipse", lang: lang), selected: shapeKind == .ellipse)
            ovalBtn.target = self
            ovalBtn.action = #selector(onSelectEllipseShape)
            stack.addArrangedSubview(ovalBtn)

            stack.addArrangedSubview(makeSeparator())
        }

        // Line sub-tools
        if activeTool == .line {
            let arrowBtn = makeIconButton(symbol: "arrow.up.right", tooltip: L10n.text("ShotArrow", lang: lang), selected: lineKind == .arrow)
            arrowBtn.target = self
            arrowBtn.action = #selector(onSelectArrowLine)
            stack.addArrangedSubview(arrowBtn)

            let straightBtn = makeIconButton(symbol: "line.diagonal", tooltip: L10n.text("ShotStraight", lang: lang), selected: lineKind == .straight)
            straightBtn.target = self
            straightBtn.action = #selector(onSelectStraightLine)
            stack.addArrangedSubview(straightBtn)

            let polyBtn = makeIconButton(symbol: "point.topleft.down.to.point.bottomright.curvepath", tooltip: L10n.text("ShotPolyline", lang: lang), selected: lineKind == .polyline)
            polyBtn.target = self
            polyBtn.action = #selector(onSelectPolyline)
            stack.addArrangedSubview(polyBtn)

            stack.addArrangedSubview(makeSeparator())
        }

        // Sizes (Small, Medium, Large)
        let curSize = toolStyles[activeTool]?.sizeIndex ?? 1
        let sizeKeys = ["ShotSizeSmall", "ShotSizeMedium", "ShotSizeLarge"]
        let diameters: [CGFloat] = [6, 10, 14]
        for i in 0..<3 {
            let btn = makeSwatchButton(
                color: NSColor(white: 0.16, alpha: 1),
                diameter: diameters[i],
                selected: curSize == i,
                tooltip: L10n.text(sizeKeys[i], lang: lang)
            )
            btn.tag = i
            btn.target = self
            btn.action = #selector(onSizeClicked(_:))
            stack.addArrangedSubview(btn)
        }

        // Color swatches (hidden for Mosaic / Eraser)
        if activeTool != .mosaic && activeTool != .eraser {
            stack.addArrangedSubview(makeSeparator())
            let curColor = toolStyles[activeTool]?.color ?? Self.redColor
            let curHex = Self.toHex(curColor)
            for (idx, color) in paletteColors.enumerated() {
                let hex = Self.toHex(color)
                let btn = makeSwatchButton(
                    color: color,
                    diameter: 14,
                    selected: curHex == hex,
                    tooltip: hex
                )
                btn.tag = idx
                btn.target = self
                btn.action = #selector(onColorClicked(_:))
                stack.addArrangedSubview(btn)
            }
        }

        optionsBarView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: optionsBarView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: optionsBarView.trailingAnchor),
            stack.topAnchor.constraint(equalTo: optionsBarView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: optionsBarView.bottomAnchor)
        ])
    }

    private func makeIconButton(symbol: String, tooltip: String, selected: Bool = false) -> NSButton {
        let btn = NSButton()
        btn.isBordered = false
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 4
        btn.layer?.backgroundColor = selected
            ? NSColor(srgbRed: 0xD6/255, green: 0xE8/255, blue: 1.0, alpha: 1).cgColor
            : NSColor.clear.cgColor
        btn.toolTip = tooltip
        let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)?.withSymbolConfiguration(cfg)
        btn.contentTintColor = selected ? Self.accentColor : NSColor(white: 0.16, alpha: 1)
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 32),
            btn.heightAnchor.constraint(equalToConstant: 30)
        ])
        return btn
    }

    private func makeSwatchButton(color: NSColor, diameter: CGFloat, selected: Bool, tooltip: String) -> NSButton {
        let btn = NSButton()
        btn.isBordered = false
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 13
        btn.layer?.borderWidth = selected ? 2 : 0
        btn.layer?.borderColor = Self.accentColor.cgColor
        btn.toolTip = tooltip

        let img = NSImage(size: NSSize(width: 24, height: 24), flipped: false) { rect in
            let d = diameter
            let r = NSRect(x: (rect.width - d) / 2, y: (rect.height - d) / 2, width: d, height: d)
            color.setFill()
            NSBezierPath(ovalIn: r).fill()
            NSColor(white: 0, alpha: 0.25).setStroke()
            let stroke = NSBezierPath(ovalIn: r)
            stroke.lineWidth = 1
            stroke.stroke()
            return true
        }
        btn.image = img
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 26),
            btn.heightAnchor.constraint(equalToConstant: 26)
        ])
        return btn
    }

    private func makeSeparator() -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor(white: 0.74, alpha: 1).cgColor
        v.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            v.widthAnchor.constraint(equalToConstant: 1),
            v.heightAnchor.constraint(equalToConstant: 18)
        ])
        return v
    }

    private func selectTool(_ tool: ScreenshotTool) {
        commitPending()
        activeTool = tool
        for (candidate, btn) in toolButtons {
            let isSel = candidate == tool
            btn.layer?.backgroundColor = isSel
                ? NSColor(srgbRed: 0xD6/255, green: 0xE8/255, blue: 1.0, alpha: 1).cgColor
                : NSColor.clear.cgColor
            btn.contentTintColor = isSel ? Self.accentColor : NSColor(white: 0.16, alpha: 1)
        }
        rebuildOptionsBarContents()
        updateToolbarVisibility()
        needsDisplay = true
    }

    private func updateHistoryButtons() {
        undoButton.isEnabled = history.canUndo
        redoButton.isEnabled = history.canRedo
        undoButton.alphaValue = history.canUndo ? 1.0 : 0.35
        redoButton.alphaValue = history.canRedo ? 1.0 : 0.35
    }

    private func updateToolbarVisibility() {
        let visible = !selection.isEmpty && (dragMode == .none || dragMode == .draw)
        toolbarView.isHidden = !visible
        let hasOptions = activeTool != .none && activeTool != .colorPicker
        optionsBarView.isHidden = !(visible && hasOptions)
        guard visible else { return }

        toolbarView.layoutSubtreeIfNeeded()
        let tbSize = toolbarView.fittingSize
        let pos = SelectionGeometry.placeToolbar(
            selection: selection,
            width: tbSize.width,
            height: tbSize.height,
            gap: 8,
            monitor: canvasBoundsRect
        )
        toolbarView.frame = NSRect(x: pos.x, y: pos.y, width: tbSize.width, height: tbSize.height)

        if hasOptions {
            optionsBarView.layoutSubtreeIfNeeded()
            let optSize = optionsBarView.fittingSize
            let gap: CGFloat = 4
            let below = pos.y + tbSize.height + gap
            let toolbarAboveSelection = pos.y + tbSize.height <= CGFloat(selection.y)
            let fitsBelow = !toolbarAboveSelection && below + optSize.height <= bounds.height
            let optY = (fitsBelow || pos.y - gap - optSize.height < 0) ? below : (pos.y - gap - optSize.height)
            let optX = min(max(pos.x, 4), max(4, bounds.width - optSize.width - 4))
            optionsBarView.frame = NSRect(x: optX, y: optY, width: optSize.width, height: optSize.height)
        }
    }

    // MARK: - Actions

    @objc private func onToolButtonClicked(_ sender: NSButton) {
        let all = ScreenshotTool.allCases
        guard sender.tag >= 0 && sender.tag < all.count else { return }
        let clicked = all[sender.tag]
        selectTool(clicked == activeTool ? .none : clicked)
    }

    @objc private func onSelectRectShape() {
        shapeKind = .rectangle
        rebuildOptionsBarContents()
        updateToolbarVisibility()
    }

    @objc private func onSelectEllipseShape() {
        shapeKind = .ellipse
        rebuildOptionsBarContents()
        updateToolbarVisibility()
    }

    @objc private func onSelectArrowLine() {
        commitPending()
        lineKind = .arrow
        rebuildOptionsBarContents()
        updateToolbarVisibility()
    }

    @objc private func onSelectStraightLine() {
        commitPending()
        lineKind = .straight
        rebuildOptionsBarContents()
        updateToolbarVisibility()
    }

    @objc private func onSelectPolyline() {
        commitPending()
        lineKind = .polyline
        rebuildOptionsBarContents()
        updateToolbarVisibility()
    }

    @objc private func onSizeClicked(_ sender: NSButton) {
        toolStyles[activeTool]?.sizeIndex = sender.tag
        if let tf = inlineTextField {
            tf.font = NSFont.systemFont(ofSize: currentTextSize, weight: .regular)
        }
        rebuildOptionsBarContents()
        updateToolbarVisibility()
    }

    @objc private func onColorClicked(_ sender: NSButton) {
        guard sender.tag >= 0 && sender.tag < paletteColors.count else { return }
        let c = paletteColors[sender.tag]
        toolStyles[activeTool]?.color = c
        if let tf = inlineTextField {
            tf.textColor = c
        }
        rebuildOptionsBarContents()
        updateToolbarVisibility()
    }

    @objc private func onUndoClicked() { undo() }
    @objc private func onRedoClicked() { redo() }
    @objc private func onCopyClicked() { copyAndClose() }
    @objc private func onSaveClicked() { saveAndClose() }
    @objc private func onPinClicked() { pinAndClose() }
    @objc private func onCloseClicked() { onFinish?() }
}
