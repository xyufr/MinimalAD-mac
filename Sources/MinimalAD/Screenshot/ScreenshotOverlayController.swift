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
    var onOcrRequested: ((CGImage) -> Void)?
    var onScrollRequested: ((CapturedDisplay, CGRect) -> Void)?
    var onDismissAll: (() -> Void)?

    init(
        display: CapturedDisplay,
        lang: AppLanguage,
        saveDirectoryURL: URL = SaveFolderResolver.desktopURL,
        suggestedSelection: PixelRect? = nil,
        initialChoices: ToolChoices = ToolChoices(),
        onChoicesChanged: ((ToolChoices) -> Void)? = nil
    ) {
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

        self.canvasView = ScreenshotCanvasView(
            display: display,
            lang: lang,
            saveDirectoryURL: saveDirectoryURL,
            suggestedSelection: suggestedSelection,
            initialChoices: initialChoices,
            onChoicesChanged: onChoicesChanged
        )
        super.init()

        canvasView.frame = NSRect(origin: .zero, size: frame.size)
        p.contentView = canvasView

        canvasView.onSelectionStarted = { [weak self] in
            guard let self else { return }
            self.onSelectionStarted?(self)
        }
        canvasView.onPinRequested = { [weak self] cgImage, localTopLeftRect in
            guard let self else { return }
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
        canvasView.onOcrRequested = { [weak self] cgImage in
            guard let self else { return }
            self.onOcrRequested?(cgImage)
            self.onDismissAll?()
        }
        canvasView.onScrollRequested = { [weak self] localTopLeftRect in
            guard let self else { return }
            self.onScrollRequested?(self.display, localTopLeftRect)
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

// MARK: - Interactive Canvas + Compact Toolbar + OptionsBar + Magnifier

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
    private static let accentColor = NSColor(srgbRed: 0x32/255, green: 0x85/255, blue: 1.0, alpha: 1)
    private static let primaryAccentBg = NSColor(srgbRed: 0x25/255, green: 0x5A/255, blue: 0xDA/255, alpha: 1)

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
    private let saveDirectoryURL: URL

    private var history = UndoHistory<ScreenshotAnnotation>()
    private var selection: PixelRect = .zero
    /// Pre-selected active window when overlay opened; cleared once user annotates or changes selection.
    private var suggestedSelection: PixelRect = .zero
    private var dragStartSelection: PixelRect = .zero
    private var dragMode: DragMode = .none
    private var dragEdges: SelectionEdge = .none
    private var dragStartPoint: CGPoint = .zero

    private var activeTool: ScreenshotTool = .none
    private var shapeKind: ShapeKind = .rectangle
    private var lineKind: LineKind = .arrow
    private var mosaicMode: MosaicMode = .brush
    private var mosaicStrength: Int = 1 // 0 Fine, 1 Medium, 2 Coarse
    private var toolStyles: [ScreenshotTool: ToolStyle] = [:]
    private var choices: ToolChoices
    private let onChoicesChanged: ((ToolChoices) -> Void)?

    private var isSuggestedSelection: Bool {
        !selection.isEmpty && selection == suggestedSelection
    }

    private var currentPoints: [CGPoint] = []
    private var drawingPolyline: Bool = false
    private var cursorPoint: CGPoint?
    private var copiedPixel: (Int, Int)?
    private var trackingArea: NSTrackingArea?

    // Floating UI subviews
    private let toolbarView = NSView()
    private let optionsBarView = NSView()
    private let tooltipView = NSView()
    private let tooltipLabel = NSTextField(labelWithString: "")
    private var toolButtons: [ScreenshotTool: ToolbarIconButton] = [:]
    private var scrollButton: ToolbarIconButton!
    private var undoButton: ToolbarIconButton!
    private var redoButton: ToolbarIconButton!
    private var inlineTextField: NSTextField?

    var onSelectionStarted: (() -> Void)?
    var onPinRequested: ((CGImage, CGRect) -> Void)?
    var onOcrRequested: ((CGImage) -> Void)?
    var onScrollRequested: ((CGRect) -> Void)?
    var onFinish: (() -> Void)?

    private var canvasBoundsRect: PixelRect {
        PixelRect(x: 0, y: 0, width: Int(bounds.width), height: Int(bounds.height))
    }

    init(
        display: CapturedDisplay,
        lang: AppLanguage,
        saveDirectoryURL: URL = SaveFolderResolver.desktopURL,
        suggestedSelection: PixelRect? = nil,
        initialChoices: ToolChoices = ToolChoices(),
        onChoicesChanged: ((ToolChoices) -> Void)? = nil
    ) {
        self.display = display
        self.lang = lang
        self.saveDirectoryURL = saveDirectoryURL
        var normalized = initialChoices
        normalized.normalize()
        self.choices = normalized
        self.onChoicesChanged = onChoicesChanged
        super.init(frame: NSRect(origin: .zero, size: display.screen.frame.size))

        for tool in ScreenshotTool.allCases {
            let defaultColor: NSColor
            if tool == .marker {
                defaultColor = Self.yellowColor
            } else if tool == .mosaic {
                defaultColor = NSColor(srgbRed: 0x1F/255, green: 0x1F/255, blue: 0x1F/255, alpha: 1)
            } else {
                defaultColor = Self.redColor
            }
            toolStyles[tool] = ToolStyle(color: defaultColor)
        }

        applySavedChoices()
        buildToolbar()
        buildOptionsBar()
        buildTooltipView()
        addSubview(toolbarView)
        addSubview(optionsBarView)
        addSubview(tooltipView)
        toolbarView.isHidden = true
        optionsBarView.isHidden = true
        tooltipView.isHidden = true

        if let area = suggestedSelection, area.width >= 24, area.height >= 24 {
            self.suggestedSelection = area
            self.selection = area
            updateToolbarVisibility()
        }
    }

    private func applySavedChoices() {
        for tool in ScreenshotTool.allCases {
            let key = tool.rawValue
            if let size = choices.sizes[key], (0...2).contains(size) {
                toolStyles[tool]?.sizeIndex = size
            }
            if let hex = choices.colors[key], let color = Self.colorFromHex(hex) {
                toolStyles[tool]?.color = color
                if paletteColors.count == fixedColorCount &&
                    !paletteColors.contains(where: { Self.toHex($0) == hex.uppercased() }) {
                    paletteColors.append(color)
                }
            }
        }
        if let rawShape = choices.shapeKind, let kind = ShapeKind(rawValue: rawShape) {
            shapeKind = kind
        }
        if let rawLine = choices.lineKind, let kind = LineKind(rawValue: rawLine) {
            lineKind = kind
        }
        if let rawMosaic = choices.mosaicKind, let mode = MosaicMode(rawValue: rawMosaic) {
            mosaicMode = mode
        }
        if let strength = choices.mosaicStrength, (0...2).contains(strength) {
            mosaicStrength = strength
        }
    }

    private func saveChoices() {
        onChoicesChanged?(choices)
    }

    private static func colorFromHex(_ hex: String) -> NSColor? {
        let cleaned = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard cleaned.count == 6, let val = UInt32(cleaned, radix: 16) else { return nil }
        let r = CGFloat((val >> 16) & 0xFF) / 255.0
        let g = CGFloat((val >> 8) & 0xFF) / 255.0
        let b = CGFloat(val & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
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
        suggestedSelection = .zero
        history.clear()
        activeTool = .none
        updateHistoryButtons()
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
                item.render(in: ctx, canvasSize: bounds.size, display: display)
            }
            if let preview = buildPreview() {
                preview.render(in: ctx, canvasSize: bounds.size, display: display)
            }
            ctx.restoreGState()
        }

        // 3. Dimming mask (#800A1428 matching MinimalAD v1.0.5)
        ctx.saveGState()
        ctx.setFillColor(NSColor(srgbRed: 0x0A/255, green: 0x14/255, blue: 0x28/255, alpha: 0.50).cgColor)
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

        // 4. Drag hint pill when no selection yet
        if !hasSelection && dragMode == .none {
            drawDragHintPill(in: ctx)
        }

        // 5. Selection outline, 8 handles, and W x H size badge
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

        // 6. Brush cursor preview or Color Picker magnifier
        if let p = cursorPoint {
            if activeTool == .colorPicker {
                drawMagnifier(in: ctx, at: p)
            } else if shouldShowBrushCursor(at: p) {
                drawBrushCursor(in: ctx, at: p)
            }
        }
    }

    private func drawDragHintPill(in ctx: CGContext) {
        let hintText = L10n.text("ShotDragHint", lang: lang)
        let cancelText = L10n.text("ShotCancel", lang: lang)

        let hintStr = NSAttributedString(string: hintText, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white
        ])
        let escStr = NSAttributedString(string: "Esc", attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor.white
        ])
        let cancelStr = NSAttributedString(string: cancelText, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
            .foregroundColor: NSColor(srgbRed: 0xCB/255, green: 0xD9/255, blue: 0xED/255, alpha: 1)
        ])

        let hSz = hintStr.size()
        let eSz = escStr.size()
        let cSz = cancelStr.size()
        let pillW = 16 + 16 + 10 + hSz.width + 14 + (eSz.width + 12) + 6 + cSz.width + 16
        let pillH: CGFloat = 36
        let pillRect = CGRect(x: (bounds.width - pillW) / 2, y: 42, width: pillW, height: pillH)

        let bgPath = CGPath(roundedRect: pillRect, cornerWidth: pillH / 2, cornerHeight: pillH / 2, transform: nil)
        ctx.addPath(bgPath)
        ctx.setFillColor(NSColor(srgbRed: 0x13/255, green: 0x20/255, blue: 0x37/255, alpha: 0.94).cgColor)
        ctx.fillPath()

        // Mini viewfinder icon
        let ix = pillRect.minX + 16
        let iy = pillRect.midY - 7
        ctx.setStrokeColor(NSColor(srgbRed: 0x83/255, green: 0xB9/255, blue: 1.0, alpha: 1).cgColor)
        ctx.setLineWidth(1.8)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        let s: CGFloat = 14
        let arm: CGFloat = 4.5
        ctx.move(to: CGPoint(x: ix, y: iy + arm)); ctx.addLine(to: CGPoint(x: ix, y: iy)); ctx.addLine(to: CGPoint(x: ix + arm, y: iy))
        ctx.move(to: CGPoint(x: ix + s - arm, y: iy)); ctx.addLine(to: CGPoint(x: ix + s, y: iy)); ctx.addLine(to: CGPoint(x: ix + s, y: iy + arm))
        ctx.move(to: CGPoint(x: ix + s, y: iy + s - arm)); ctx.addLine(to: CGPoint(x: ix + s, y: iy + s)); ctx.addLine(to: CGPoint(x: ix + s - arm, y: iy + s))
        ctx.move(to: CGPoint(x: ix + arm, y: iy + s)); ctx.addLine(to: CGPoint(x: ix, y: iy + s)); ctx.addLine(to: CGPoint(x: ix, y: iy + s - arm))
        ctx.strokePath()

        var x = ix + 16 + 10
        hintStr.draw(at: NSPoint(x: x, y: pillRect.midY - hSz.height / 2))
        x += hSz.width + 14

        let escRect = CGRect(x: x, y: pillRect.midY - (eSz.height + 4) / 2, width: eSz.width + 12, height: eSz.height + 4)
        let escPath = CGPath(roundedRect: escRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
        ctx.addPath(escPath)
        ctx.setFillColor(NSColor(white: 1, alpha: 0.16).cgColor)
        ctx.fillPath()
        escStr.draw(at: NSPoint(x: escRect.minX + 6, y: escRect.minY + 2))

        x += escRect.width + 6
        cancelStr.draw(at: NSPoint(x: x, y: pillRect.midY - cSz.height / 2))
    }

    private func drawSizeBadge(in ctx: CGContext, selRect: CGRect) {
        let pxW = Int(round(CGFloat(selection.width) * display.scale))
        let pxH = Int(round(CGFloat(selection.height) * display.scale))
        let text = "\(pxW) × \(pxH)"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let nsStr = NSAttributedString(string: text, attributes: attrs)
        let sz = nsStr.size()
        let badgeW = sz.width + 16
        let badgeH = sz.height + 8
        var bx = selRect.minX
        var by = selRect.minY - badgeH - 6
        if by < 4 {
            by = selRect.minY + 6
        }
        if bx + badgeW > bounds.width - 4 {
            bx = bounds.width - badgeW - 4
        }

        let badgeRect = CGRect(x: bx, y: by, width: badgeW, height: badgeH)
        let path = CGPath(roundedRect: badgeRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(NSColor(srgbRed: 0x13/255, green: 0x20/255, blue: 0x37/255, alpha: 0.94).cgColor)
        ctx.fillPath()

        nsStr.draw(at: NSPoint(x: bx + 8, y: by + 4))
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

        let boxW: CGFloat = 151
        let boxH: CGFloat = 194
        let gap: CGFloat = 18
        let mx = (p.x + gap + boxW <= bounds.width) ? (p.x + gap) : (p.x - gap - boxW)
        let my = (p.y + gap + boxH <= bounds.height) ? (p.y + gap) : (p.y - gap - boxH)
        let boxRect = CGRect(x: mx, y: my, width: boxW, height: boxH)

        let bgPath = CGPath(roundedRect: boxRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        ctx.addPath(bgPath)
        ctx.setFillColor(NSColor(srgbRed: 0x13/255, green: 0x20/255, blue: 0x37/255, alpha: 0.96).cgColor)
        ctx.fillPath()
        ctx.addPath(bgPath)
        ctx.setStrokeColor(NSColor(srgbRed: 0x65/255, green: 0x79/255, blue: 0x94/255, alpha: 1).cgColor)
        ctx.setLineWidth(1)
        ctx.strokePath()

        let gridSize = 15
        let half = gridSize / 2
        let viewRect = CGRect(x: mx + 8, y: my + 8, width: 135, height: 135)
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

        let swatchRect = CGRect(x: mx + 8, y: my + 150, width: 16, height: 16)
        let swatchPath = CGPath(roundedRect: swatchRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
        ctx.addPath(swatchPath)
        ctx.setFillColor(color.cgColor)
        ctx.fillPath()
        ctx.addPath(swatchPath)
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1)
        ctx.strokePath()

        let hexStr = NSAttributedString(string: hex, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.white
        ])
        hexStr.draw(at: NSPoint(x: mx + 30, y: my + 149))

        let detailText: String
        if let copied = copiedPixel, copied.0 == px && copied.1 == py {
            detailText = L10n.text("ShotColorCopied", lang: lang)
        } else {
            detailText = "RGB \(r), \(g), \(b)"
        }
        let detailStr = NSAttributedString(string: detailText, attributes: [
            .font: NSFont.systemFont(ofSize: 11.5),
            .foregroundColor: NSColor(white: 0.82, alpha: 1)
        ])
        detailStr.draw(at: NSPoint(x: mx + 8, y: my + 170))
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
            if !inside || isSuggestedSelection {
                onSelectionStarted?()
            }
            beginDrag(inside && !isSuggestedSelection ? .move : .select, at: p)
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
            let needsExtent = (activeTool == .shape || activeTool == .line || (activeTool == .mosaic && mosaicMode.isAreaDrag))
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
            case "t":
                recognizeText()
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
        let isMosaicBrush = activeTool == .mosaic && mosaicMode == .brush
        return edges.isEmpty && inside && (dragMode == .none || dragMode == .draw) &&
            (activeTool == .line || activeTool == .pencil || activeTool == .marker || isMosaicBrush || activeTool == .eraser)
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
        } else if dragMode == .move || (inside && !isSuggestedSelection && activeTool == .none && dragMode == .none) {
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
        if activeTool == .shape || activeTool == .line || (activeTool == .mosaic && mosaicMode.isAreaDrag) {
            let end: CGPoint
            if activeTool == .shape || (activeTool == .mosaic && mosaicMode.supportsSquareSnap) {
                end = snapSquare(p, from: currentPoints[0], shift: shift)
            } else if activeTool == .line {
                end = snapLine(p, from: currentPoints[0], shift: shift)
            } else {
                end = p
            }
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
            if mosaicMode.isAreaDrag && currentPoints.count < 2 { return nil }
            return .mosaic(points: currentPoints, width: currentStrokeWidth, mode: mosaicMode, strength: mosaicStrength, color: color)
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

        for t in [ScreenshotTool.shape, .line, .pencil, .text, .mosaic] {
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

        ctx.translateBy(x: 0, y: CGFloat(pxH))
        ctx.scaleBy(x: scale, y: -scale)
        ctx.translateBy(x: -CGFloat(selection.x), y: -CGFloat(selection.y))

        ctx.saveGState()
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(display.image, in: bounds)
        ctx.restoreGState()

        for item in history.items {
            item.render(in: ctx, canvasSize: bounds.size, display: display)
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
            window?.level = .normal
            let saved = ScreenshotOutput.saveImage(img, lang: lang, directoryURL: saveDirectoryURL)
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

    private func recognizeText() {
        commitPending()
        if let img = renderResult() {
            onOcrRequested?(img)
        }
    }

    private func startScrollCapture() {
        guard !history.canUndo && !selection.isEmpty else { return }
        let rect = CGRect(x: selection.x, y: selection.y, width: selection.width, height: selection.height)
        onScrollRequested?(rect)
    }

    // MARK: - Compact Floating Toolbar & Options Bar (MinimalAD v1.0.5)

    private func styleBarView(_ view: NSView) {
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor(srgbRed: 0.98, green: 0.98, blue: 0.99, alpha: 0.98).cgColor
        view.layer?.borderColor = NSColor(srgbRed: 0xC6/255, green: 0xD3/255, blue: 0xE5/255, alpha: 1).cgColor
        view.layer?.borderWidth = 1
        view.layer?.cornerRadius = 9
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

        // OCR & Scroll Screenshot buttons
        let ocrBtn = makeIconButton(symbol: "doc.text.viewfinder", tooltip: L10n.text("ShotOcrHint", lang: lang))
        ocrBtn.target = self
        ocrBtn.action = #selector(onOcrClicked)
        stack.addArrangedSubview(ocrBtn)

        scrollButton = makeIconButton(symbol: "arrow.down.to.line.compact", tooltip: L10n.text("ShotScrollHint", lang: lang))
        scrollButton.target = self
        scrollButton.action = #selector(onScrollClicked)
        stack.addArrangedSubview(scrollButton)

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

        // Order: Close, Pin, Save, Copy (accented primary button)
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

        let copyBtn = makeIconButton(
            symbol: "doc.on.doc",
            tooltip: L10n.text("ShotCopyHint", lang: lang),
            accented: true
        )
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
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 5, bottom: 3, right: 5)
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

        // Mosaic & Redaction 7 sub-tools + 3 strength buttons
        if activeTool == .mosaic {
            let mosaicSpecs: [(MosaicMode, String, String)] = [
                (.brush, "paintbrush.pointed", "ShotMosaicBrush"),
                (.rectangle, "rectangle", "ShotMosaicRect"),
                (.ellipse, "circle", "ShotMosaicEllipse"),
                (.blackout, "rectangle.inset.filled", "ShotBlackout"),
                (.blur, "aqi.medium", "ShotBlur"),
                (.solidRectangle, "square.fill", "ShotSolidRect"),
                (.solidEllipse, "circle.fill", "ShotSolidEllipse")
            ]
            for (mode, sym, tip) in mosaicSpecs {
                let btn = makeIconButton(symbol: sym, tooltip: L10n.text(tip, lang: lang), selected: mosaicMode == mode)
                btn.tag = mode.rawValue
                btn.target = self
                btn.action = #selector(onMosaicModeClicked(_:))
                stack.addArrangedSubview(btn)
            }

            if mosaicMode.usesStrength {
                stack.addArrangedSubview(makeSeparator())
                let strengthSpecs: [(Int, String, String)] = [
                    (0, "squareshape.split.3x3", "ShotMosaicFine"),
                    (1, "squareshape.split.2x2", "ShotMosaicMedium"),
                    (2, "square.grid.2x2.fill", "ShotMosaicCoarse")
                ]
                for (level, sym, tip) in strengthSpecs {
                    let btn = makeIconButton(symbol: sym, tooltip: L10n.text(tip, lang: lang), selected: mosaicStrength == level)
                    btn.tag = level
                    btn.target = self
                    btn.action = #selector(onMosaicStrengthClicked(_:))
                    stack.addArrangedSubview(btn)
                }
            }

            if mosaicMode.usesBrushSize || mosaicMode.usesColor {
                stack.addArrangedSubview(makeSeparator())
            }
        }

        // Sizes (Small, Medium, Large)
        let showSizes = activeTool != .mosaic || mosaicMode.usesBrushSize
        if showSizes {
            let curSize = toolStyles[activeTool]?.sizeIndex ?? 1
            let sizeKeys = ["ShotSizeSmall", "ShotSizeMedium", "ShotSizeLarge"]
            let diameters: [CGFloat] = [5.5, 9.5, 13.5]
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
        }

        // Color swatches
        let showColors = (activeTool != .eraser) && (activeTool != .mosaic || mosaicMode.usesColor)
        if showColors {
            if showSizes {
                stack.addArrangedSubview(makeSeparator())
            }
            let curColor = toolStyles[activeTool]?.color ?? Self.redColor
            let curHex = Self.toHex(curColor)
            for (idx, color) in paletteColors.enumerated() {
                let hex = Self.toHex(color)
                let btn = makeSwatchButton(
                    color: color,
                    diameter: 13.5,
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

    private func buildTooltipView() {
        tooltipView.wantsLayer = true
        tooltipView.layer?.backgroundColor = NSColor(srgbRed: 0x13/255, green: 0x20/255, blue: 0x37/255, alpha: 0.96).cgColor
        tooltipView.layer?.borderColor = NSColor(srgbRed: 0x52/255, green: 0x6B/255, blue: 0x91/255, alpha: 0.9).cgColor
        tooltipView.layer?.borderWidth = 1
        tooltipView.layer?.cornerRadius = 6

        tooltipLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        tooltipLabel.textColor = .white
        tooltipLabel.lineBreakMode = .byTruncatingTail
        tooltipLabel.translatesAutoresizingMaskIntoConstraints = false
        tooltipView.addSubview(tooltipLabel)
        NSLayoutConstraint.activate([
            tooltipLabel.leadingAnchor.constraint(equalTo: tooltipView.leadingAnchor, constant: 8),
            tooltipLabel.trailingAnchor.constraint(equalTo: tooltipView.trailingAnchor, constant: -8),
            tooltipLabel.topAnchor.constraint(equalTo: tooltipView.topAnchor, constant: 4),
            tooltipLabel.bottomAnchor.constraint(equalTo: tooltipView.bottomAnchor, constant: -4)
        ])
    }

    private func showTooltip(for button: ToolbarIconButton) {
        let text = button.hoverText
        guard !text.isEmpty, !toolbarView.isHidden else {
            tooltipView.isHidden = true
            return
        }
        tooltipLabel.stringValue = text
        tooltipView.layoutSubtreeIfNeeded()
        let tipSize = tooltipView.fittingSize
        let btnRectInCanvas = button.convert(button.bounds, to: self)

        var x = btnRectInCanvas.midX - tipSize.width / 2
        x = min(max(x, 6), max(6, bounds.width - tipSize.width - 6))

        let gap: CGFloat = 6
        var y = btnRectInCanvas.minY - tipSize.height - gap
        // Avoid overlapping optionsBar if it sits above the toolbar, or going off top of screen
        let wouldHitOptionsAbove = !optionsBarView.isHidden &&
            button.isDescendant(of: toolbarView) &&
            optionsBarView.frame.maxY <= toolbarView.frame.minY &&
            CGRect(x: x, y: y, width: tipSize.width, height: tipSize.height).intersects(optionsBarView.frame)
        if y < 6 || wouldHitOptionsAbove {
            y = btnRectInCanvas.maxY + gap
            if !optionsBarView.isHidden &&
                button.isDescendant(of: toolbarView) &&
                optionsBarView.frame.minY >= toolbarView.frame.maxY &&
                CGRect(x: x, y: y, width: tipSize.width, height: tipSize.height).intersects(optionsBarView.frame) {
                y = optionsBarView.frame.maxY + gap
            }
        }
        if y + tipSize.height > bounds.height - 6 {
            y = max(6, btnRectInCanvas.minY - tipSize.height - gap)
        }

        tooltipView.frame = NSRect(x: x, y: y, width: tipSize.width, height: tipSize.height)
        tooltipView.isHidden = false
    }

    private func hideTooltip() {
        tooltipView.isHidden = true
    }

    private func makeIconButton(symbol: String, tooltip: String, selected: Bool = false, accented: Bool = false) -> ToolbarIconButton {
        let btn = ToolbarIconButton()
        btn.hoverText = tooltip
        btn.isSelectedStyle = selected
        btn.isAccentedStyle = accented
        btn.applyVisualStyle()
        btn.onHoverChanged = { [weak self] sender, entered in
            guard let self else { return }
            if entered {
                self.showTooltip(for: sender)
            } else {
                self.hideTooltip()
            }
        }
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)?.withSymbolConfiguration(cfg)
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 27),
            btn.heightAnchor.constraint(equalToConstant: 27)
        ])
        return btn
    }

    private func makeSwatchButton(color: NSColor, diameter: CGFloat, selected: Bool, tooltip: String) -> ToolbarIconButton {
        let btn = ToolbarIconButton()
        btn.hoverText = tooltip
        btn.isSwatchStyle = true
        btn.isSelectedStyle = selected
        btn.applyVisualStyle()
        btn.onHoverChanged = { [weak self] sender, entered in
            guard let self else { return }
            if entered {
                self.showTooltip(for: sender)
            } else {
                self.hideTooltip()
            }
        }

        let img = NSImage(size: NSSize(width: 22, height: 22), flipped: false) { rect in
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
            btn.widthAnchor.constraint(equalToConstant: 24),
            btn.heightAnchor.constraint(equalToConstant: 24)
        ])
        return btn
    }

    private func makeSeparator() -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor(srgbRed: 0xC6/255, green: 0xD3/255, blue: 0xE5/255, alpha: 1).cgColor
        v.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            v.widthAnchor.constraint(equalToConstant: 1),
            v.heightAnchor.constraint(equalToConstant: 16)
        ])
        return v
    }

    private func selectTool(_ tool: ScreenshotTool) {
        commitPending()
        hideTooltip()
        activeTool = tool
        if tool != .none {
            suggestedSelection = .zero
        }
        for (candidate, btn) in toolButtons {
            btn.isSelectedStyle = (candidate == tool)
            btn.applyVisualStyle()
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

        // Scrolling screenshot is disabled once annotations are added (matches MinimalAD v1.0.5)
        let scrollAllowed = !history.canUndo
        scrollButton.isEnabled = scrollAllowed
        scrollButton.alphaValue = scrollAllowed ? 1.0 : 0.35
    }

    private func updateToolbarVisibility() {
        let visible = !selection.isEmpty && (dragMode == .none || dragMode == .draw)
        toolbarView.isHidden = !visible
        let hasOptions = activeTool != .none && activeTool != .colorPicker
        optionsBarView.isHidden = !(visible && hasOptions)
        if !visible {
            hideTooltip()
            return
        }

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
        choices.shapeKind = shapeKind.rawValue
        saveChoices()
        rebuildOptionsBarContents()
        updateToolbarVisibility()
    }

    @objc private func onSelectEllipseShape() {
        shapeKind = .ellipse
        choices.shapeKind = shapeKind.rawValue
        saveChoices()
        rebuildOptionsBarContents()
        updateToolbarVisibility()
    }

    @objc private func onSelectArrowLine() {
        commitPending()
        lineKind = .arrow
        choices.lineKind = lineKind.rawValue
        saveChoices()
        rebuildOptionsBarContents()
        updateToolbarVisibility()
    }

    @objc private func onSelectStraightLine() {
        commitPending()
        lineKind = .straight
        choices.lineKind = lineKind.rawValue
        saveChoices()
        rebuildOptionsBarContents()
        updateToolbarVisibility()
    }

    @objc private func onSelectPolyline() {
        commitPending()
        lineKind = .polyline
        choices.lineKind = lineKind.rawValue
        saveChoices()
        rebuildOptionsBarContents()
        updateToolbarVisibility()
    }

    @objc private func onMosaicModeClicked(_ sender: NSButton) {
        if let mode = MosaicMode(rawValue: sender.tag) {
            mosaicMode = mode
            choices.mosaicKind = mode.rawValue
            saveChoices()
            rebuildOptionsBarContents()
            updateToolbarVisibility()
        }
    }

    @objc private func onMosaicStrengthClicked(_ sender: NSButton) {
        mosaicStrength = min(max(sender.tag, 0), 2)
        choices.mosaicStrength = mosaicStrength
        saveChoices()
        rebuildOptionsBarContents()
        updateToolbarVisibility()
    }

    @objc private func onSizeClicked(_ sender: NSButton) {
        let size = min(max(sender.tag, 0), 2)
        toolStyles[activeTool]?.sizeIndex = size
        choices.sizes[activeTool.rawValue] = size
        saveChoices()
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
        choices.colors[activeTool.rawValue] = Self.toHex(c)
        saveChoices()
        if let tf = inlineTextField {
            tf.textColor = c
        }
        rebuildOptionsBarContents()
        updateToolbarVisibility()
    }

    @objc private func onOcrClicked() { hideTooltip(); recognizeText() }
    @objc private func onScrollClicked() { hideTooltip(); startScrollCapture() }
    @objc private func onUndoClicked() { hideTooltip(); undo() }
    @objc private func onRedoClicked() { hideTooltip(); redo() }
    @objc private func onCopyClicked() { hideTooltip(); copyAndClose() }
    @objc private func onSaveClicked() { hideTooltip(); saveAndClose() }
    @objc private func onPinClicked() { hideTooltip(); pinAndClose() }
    @objc private func onCloseClicked() { hideTooltip(); onFinish?() }
}

private final class ToolbarIconButton: NSButton {
    var hoverText: String = ""
    var isSelectedStyle: Bool = false
    var isAccentedStyle: Bool = false
    var isSwatchStyle: Bool = false
    var onHoverChanged: ((ToolbarIconButton, Bool) -> Void)?

    private var isHovered: Bool = false
    private var hoverTrackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = hoverTrackingArea {
            removeTrackingArea(ta)
        }
        let ta = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(ta)
        hoverTrackingArea = ta
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applyVisualStyle()
        onHoverChanged?(self, true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        applyVisualStyle()
        onHoverChanged?(self, false)
    }

    func applyVisualStyle() {
        let primaryAccent = NSColor(srgbRed: 0x25/255, green: 0x5A/255, blue: 0xDA/255, alpha: 1)
        if isSwatchStyle {
            layer?.cornerRadius = 12
            layer?.borderWidth = isSelectedStyle ? 2 : 0
            layer?.borderColor = primaryAccent.cgColor
            layer?.backgroundColor = isHovered
                ? NSColor(srgbRed: 0xEA/255, green: 0xF0/255, blue: 0xFA/255, alpha: 1).cgColor
                : NSColor.clear.cgColor
            return
        }

        layer?.cornerRadius = 6
        if isAccentedStyle {
            layer?.backgroundColor = isHovered
                ? NSColor(srgbRed: 0x1E/255, green: 0x4E/255, blue: 0xC4/255, alpha: 1).cgColor
                : primaryAccent.cgColor
            contentTintColor = .white
        } else if isSelectedStyle {
            layer?.backgroundColor = NSColor(srgbRed: 0xDC/255, green: 0xE8/255, blue: 1.0, alpha: 1).cgColor
            contentTintColor = NSColor(srgbRed: 0x17/255, green: 0x4F/255, blue: 0xC3/255, alpha: 1)
        } else {
            layer?.backgroundColor = isHovered
                ? NSColor(srgbRed: 0xE6/255, green: 0xED/255, blue: 0xF7/255, alpha: 1).cgColor
                : NSColor.clear.cgColor
            contentTintColor = NSColor(srgbRed: 0x0F/255, green: 0x17/255, blue: 0x2A/255, alpha: 1)
        }
    }
}
