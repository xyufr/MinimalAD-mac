import AppKit
import CoreGraphics
import MinimalADCore

final class RecordingEditorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Transparent overlay covering one display with a resizable blue frame, 8 edge/corner handles,
/// and a center move handle so the user can adjust the recording area before clicking Start.
/// Everything outside the frame/handles is fully transparent and passes clicks through to apps below.
@MainActor
final class RecordingAreaEditorController {
    private let display: RecordingDisplayInfo
    private let panel: RecordingEditorPanel
    private let editorView: RecordingAreaEditorView

    var windowNumber: Int { panel.windowNumber }

    var onAreaChanged: ((PixelRect) -> Void)?
    var onDragEnded: (() -> Void)?

    init(areaPixels: PixelRect, display: RecordingDisplayInfo) {
        self.display = display
        let frame = display.screenFrameAppKit

        let p = RecordingEditorPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isReleasedWhenClosed = false
        p.animationBehavior = .none
        p.setFrame(frame, display: false)
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) - 1)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.sharingType = .none
        p.ignoresMouseEvents = false
        p.acceptsMouseMovedEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let view = RecordingAreaEditorView(
            frame: NSRect(origin: .zero, size: frame.size),
            areaPixels: areaPixels,
            display: display
        )
        p.contentView = view

        self.panel = p
        self.editorView = view

        view.onAreaChanged = { [weak self] newArea in
            self?.onAreaChanged?(newArea)
        }
        view.onDragEnded = { [weak self] in
            self?.onDragEnded?()
        }
    }

    func show() {
        panel.orderFront(nil)
    }

    func close() {
        panel.orderOut(nil)
        panel.close()
    }
}

private final class RecordingAreaEditorView: NSView {
    private static let accentColor = NSColor(srgbRed: 0x32 / 255.0, green: 0x85 / 255.0, blue: 1.0, alpha: 1.0)
    // Minimal non-zero alpha along the thin border grab strips so WindowServer routes border drags to us,
    // while the rest of the window remains alpha == 0 (click-through to apps underneath).
    private static let grabStripFill = NSColor(srgbRed: 0x32 / 255.0, green: 0x85 / 255.0, blue: 1.0, alpha: 0.04)

    private let display: RecordingDisplayInfo
    private var areaPixels: PixelRect
    private var dragState: (startPt: NSPoint, startArea: PixelRect, edges: SelectionEdge)?
    private var trackingArea: NSTrackingArea?

    var onAreaChanged: ((PixelRect) -> Void)?
    var onDragEnded: (() -> Void)?

    init(frame: NSRect, areaPixels: PixelRect, display: RecordingDisplayInfo) {
        self.areaPixels = areaPixels
        self.display = display
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    private var areaRectPt: NSRect {
        let s = CGFloat(display.scale)
        return NSRect(
            x: CGFloat(areaPixels.x) / s,
            y: CGFloat(areaPixels.y) / s,
            width: CGFloat(areaPixels.width) / s,
            height: CGFloat(areaPixels.height) / s
        )
    }

    private var moveHandleRectPt: NSRect {
        let r = areaRectPt
        let size: CGFloat = 32
        return NSRect(x: r.midX - size / 2, y: r.midY - size / 2, width: size, height: size)
    }

    private func handleMarkRectPt(for edges: SelectionEdge) -> NSRect {
        let r = areaRectPt
        let pxRect = PixelRect(x: Int(r.origin.x.rounded()), y: Int(r.origin.y.rounded()), width: Int(r.width.rounded()), height: Int(r.height.rounded()))
        let pos = SelectionGeometry.handlePosition(for: pxRect, handle: edges)
        let size: CGFloat = 11
        let clampedX = min(max(CGFloat(pos.x) - size / 2, 0), max(0, bounds.width - size))
        let clampedY = min(max(CGFloat(pos.y) - size / 2, 0), max(0, bounds.height - size))
        return NSRect(x: clampedX, y: clampedY, width: size, height: size)
    }

    private func hitTarget(at pt: NSPoint) -> SelectionEdge? {
        // 1. Center move circle
        let moveR = moveHandleRectPt
        if hypot(pt.x - moveR.midX, pt.y - moveR.midY) <= moveR.width / 2 + 2 {
            return SelectionEdge.none
        }

        // 2. Corner handles first
        let corners: [SelectionEdge] = [[.left, .top], [.right, .top], [.left, .bottom], [.right, .bottom]]
        for corner in corners {
            if handleMarkRectPt(for: corner).insetBy(dx: -5, dy: -5).contains(pt) {
                return corner
            }
        }

        // 3. Side handles & side grab strips
        let r = areaRectPt
        let outPad: CGFloat = 9
        let inPad: CGFloat = 5

        let leftStrip = NSRect(x: r.minX - outPad, y: r.minY - outPad, width: outPad + inPad, height: r.height + outPad * 2)
        if leftStrip.contains(pt) { return .left }

        let rightStrip = NSRect(x: r.maxX - inPad, y: r.minY - outPad, width: outPad + inPad, height: r.height + outPad * 2)
        if rightStrip.contains(pt) { return .right }

        let topStrip = NSRect(x: r.minX - outPad, y: r.minY - outPad, width: r.width + outPad * 2, height: outPad + inPad)
        if topStrip.contains(pt) { return .top }

        let bottomStrip = NSRect(x: r.minX - outPad, y: r.maxY - inPad, width: r.width + outPad * 2, height: outPad + inPad)
        if bottomStrip.contains(pt) { return .bottom }

        return nil
    }

    private func cursor(for target: SelectionEdge?) -> NSCursor {
        guard let target else { return .arrow }
        if target == .none {
            return dragState != nil ? .closedHand : .openHand
        }
        switch target {
        case .left, .right:
            return .resizeLeftRight
        case .top, .bottom:
            return .resizeUpDown
        default:
            return .crosshair
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        cursor(for: hitTarget(at: pt)).set()
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard let target = hitTarget(at: pt) else { return }
        dragState = (startPt: pt, startArea: areaPixels, edges: target)
        cursor(for: target).set()
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag = dragState else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let dxPx = Int((Double(pt.x - drag.startPt.x) * display.scale).rounded())
        let dyPx = Int((Double(pt.y - drag.startPt.y) * display.scale).rounded())

        let updated: PixelRect
        if drag.edges == .none {
            updated = SelectionGeometry.move(
                drag.startArea,
                dx: Double(dxPx),
                dy: Double(dyPx),
                bounds: display.pixelBounds
            )
        } else {
            updated = RecordingArea.resize(
                drag.startArea,
                edges: drag.edges,
                dx: dxPx,
                dy: dyPx,
                bounds: display.pixelBounds
            )
        }

        if updated != areaPixels {
            areaPixels = updated
            needsDisplay = true
            onAreaChanged?(updated)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard dragState != nil else { return }
        dragState = nil
        NSCursor.arrow.set()
        needsDisplay = true
        onDragEnded?()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        let r = areaRectPt
        let line: CGFloat = 2
        let outPad: CGFloat = 9
        let inPad: CGFloat = 5

        // Thin near-invisible grab strips along the 4 edges so border dragging works anywhere along the edge
        ctx.setFillColor(Self.grabStripFill.cgColor)
        ctx.fill(NSRect(x: r.minX - outPad, y: r.minY - outPad, width: outPad + inPad, height: r.height + outPad * 2))
        ctx.fill(NSRect(x: r.maxX - inPad, y: r.minY - outPad, width: outPad + inPad, height: r.height + outPad * 2))
        ctx.fill(NSRect(x: r.minX - outPad, y: r.minY - outPad, width: r.width + outPad * 2, height: outPad + inPad))
        ctx.fill(NSRect(x: r.minX - outPad, y: r.maxY - inPad, width: r.width + outPad * 2, height: outPad + inPad))

        // Blue frame outline
        let outlineRect = r.insetBy(dx: -line / 2, dy: -line / 2)
        ctx.setStrokeColor(Self.accentColor.cgColor)
        ctx.setLineWidth(line)
        ctx.stroke(outlineRect)

        // 8 resize handles (sides first, corners on top)
        let orderedHandles: [SelectionEdge] = [
            .top, .left, .right, .bottom,
            [.left, .top], [.right, .top], [.left, .bottom], [.right, .bottom]
        ]
        for edges in orderedHandles {
            let hr = handleMarkRectPt(for: edges)
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fill(hr)
            ctx.setStrokeColor(Self.accentColor.cgColor)
            ctx.setLineWidth(1.5)
            ctx.stroke(hr)
        }

        // Center round move handle with 4-way arrows
        let mr = moveHandleRectPt
        ctx.saveGState()
        ctx.addEllipse(in: mr)
        ctx.setFillColor(Self.accentColor.cgColor)
        ctx.fillPath()
        ctx.addEllipse(in: mr.insetBy(dx: 0.75, dy: 0.75))
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1.5)
        ctx.strokePath()

        let cx = mr.midX
        let cy = mr.midY
        let arm: CGFloat = 8
        let tip: CGFloat = 2.6
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1.5)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        // Vertical & horizontal shafts
        ctx.move(to: CGPoint(x: cx, y: cy - arm))
        ctx.addLine(to: CGPoint(x: cx, y: cy + arm))
        ctx.move(to: CGPoint(x: cx - arm, y: cy))
        ctx.addLine(to: CGPoint(x: cx + arm, y: cy))
        // Arrowheads
        ctx.move(to: CGPoint(x: cx - tip, y: cy - arm + tip))
        ctx.addLine(to: CGPoint(x: cx, y: cy - arm))
        ctx.addLine(to: CGPoint(x: cx + tip, y: cy - arm + tip))
        ctx.move(to: CGPoint(x: cx - tip, y: cy + arm - tip))
        ctx.addLine(to: CGPoint(x: cx, y: cy + arm))
        ctx.addLine(to: CGPoint(x: cx + tip, y: cy + arm - tip))
        ctx.move(to: CGPoint(x: cx - arm + tip, y: cy - tip))
        ctx.addLine(to: CGPoint(x: cx - arm, y: cy))
        ctx.addLine(to: CGPoint(x: cx - arm + tip, y: cy + tip))
        ctx.move(to: CGPoint(x: cx + arm - tip, y: cy - tip))
        ctx.addLine(to: CGPoint(x: cx + arm, y: cy))
        ctx.addLine(to: CGPoint(x: cx + arm - tip, y: cy + tip))
        ctx.strokePath()
        ctx.restoreGState()

        // Size label while dragging/resizing
        if dragState != nil {
            let text = "\(areaPixels.width) × \(areaPixels.height)"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
            let str = NSAttributedString(string: text, attributes: attrs)
            let sz = str.size()
            let padX: CGFloat = 9
            let padY: CGFloat = 4
            let pillW = sz.width + padX * 2
            let pillH = sz.height + padY * 2
            let aboveY = r.minY - pillH - 12
            let y = aboveY >= 4 ? aboveY : (r.minY + 12)
            let x = min(max(r.minX + 12, 4), max(4, bounds.width - pillW - 4))
            let pillRect = NSRect(x: x, y: y, width: pillW, height: pillH)
            let path = CGPath(roundedRect: pillRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
            ctx.addPath(path)
            ctx.setFillColor(NSColor(srgbRed: 0x13 / 255.0, green: 0x20 / 255.0, blue: 0x37 / 255.0, alpha: 0.95).cgColor)
            ctx.fillPath()
            str.draw(at: NSPoint(x: pillRect.midX - sz.width / 2, y: pillRect.midY - sz.height / 2))
        }
    }
}
