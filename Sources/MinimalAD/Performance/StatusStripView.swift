import AppKit
import MinimalADCore

/// Ultra-lightweight CoreGraphics performance telemetry strip rendered inside either
/// the macOS Menu Bar (NSStatusItem) or the Floating HUD panel.
/// Supports Compact, Standard (bars), and Graph (sparklines) display modes.
final class StatusStripView: NSView {
    var config: PerformanceMonitorConfig = .createDefault() {
        didSet { needsDisplay = true }
    }
    var snapshot: PerformanceSnapshot? {
        didSet { needsDisplay = true }
    }
    var sparklinePoints: [PerfHistoryPoint] = []
    var isFloatingHUD: Bool = false
    var isHovered: Bool = false {
        didSet {
            if oldValue != isHovered {
                needsDisplay = true
            }
        }
    }

    var onLeftClick: (() -> Void)?
    var onRightClick: ((NSEvent) -> Void)?
    var onDragMoved: ((NSPoint) -> Void)?
    var onDragEnded: (() -> Void)?

    private var trackingArea: NSTrackingArea?
    private var dragStartScreen: NSPoint?
    private var dragStartOrigin: NSPoint?
    private var didDrag: Bool = false

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingArea {
            removeTrackingArea(ta)
        }
        let ta = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(ta)
        trackingArea = ta
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    override func mouseDown(with event: NSEvent) {
        if isFloatingHUD, let win = window {
            dragStartScreen = NSEvent.mouseLocation
            dragStartOrigin = win.frame.origin
            didDrag = false
        } else {
            onLeftClick?()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isFloatingHUD, let start = dragStartScreen, let origin = dragStartOrigin else { return }
        let cur = NSEvent.mouseLocation
        let dx = cur.x - start.x
        let dy = cur.y - start.y
        if abs(dx) > 3 || abs(dy) > 3 {
            didDrag = true
            onDragMoved?(NSPoint(x: origin.x + dx, y: origin.y + dy))
        }
    }

    override func mouseUp(with event: NSEvent) {
        if isFloatingHUD {
            let moved = didDrag
            dragStartScreen = nil
            dragStartOrigin = nil
            didDrag = false
            if moved {
                onDragEnded?()
            } else {
                onLeftClick?()
            }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?(event)
    }

    func preferredSize(height: CGFloat) -> NSSize {
        let metrics = config.orderedEnabledMetrics()
        guard !metrics.isEmpty else {
            return NSSize(width: 28, height: height)
        }

        let padX: CGFloat = isFloatingHUD ? 10 : 6
        let spacing = CGFloat(config.itemSpacing)
        let fontRatio = CGFloat(config.fontSize / 11.0)

        var total = padX * 2
        for (i, kind) in metrics.enumerated() {
            let itemW: CGFloat
            switch config.displayMode {
            case .compact:
                itemW = (kind == .net || kind == .ssd) ? (68 * fontRatio) : (52 * fontRatio)
            case .standard:
                itemW = (kind == .net || kind == .ssd) ? (68 * fontRatio) : (56 * fontRatio)
            case .graph:
                itemW = 78 * fontRatio
            }
            total += itemW
            if i < metrics.count - 1 {
                total += spacing
            }
        }
        return NSSize(width: min(max(total, 40), 720), height: height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        let isDarkBar = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let isLightSurface = !isDarkBar

        // Background pill for Floating HUD or hover highlight in Menu Bar
        if isFloatingHUD {
            let pillRect = bounds.insetBy(dx: 0.5, dy: 0.5)
            let path = CGPath(roundedRect: pillRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
            let fill = isLightSurface
                ? NSColor(srgbRed: 243/255, green: 246/255, blue: 250/255, alpha: isHovered ? 0.94 : 0.88)
                : NSColor(srgbRed: 26/255, green: 29/255, blue: 36/255, alpha: isHovered ? 0.94 : 0.86)
            let stroke = isLightSurface
                ? NSColor(srgbRed: 15/255, green: 23/255, blue: 42/255, alpha: 0.22)
                : NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.20)
            ctx.addPath(path)
            ctx.setFillColor(fill.cgColor)
            ctx.fillPath()
            ctx.addPath(path)
            ctx.setStrokeColor(stroke.cgColor)
            ctx.setLineWidth(1)
            ctx.strokePath()
        } else if isHovered {
            let pillRect = bounds.insetBy(dx: 1, dy: 1)
            let path = CGPath(roundedRect: pillRect, cornerWidth: 5, cornerHeight: 5, transform: nil)
            let fill = isLightSurface
                ? NSColor(white: 0, alpha: 0.08)
                : NSColor(white: 1, alpha: 0.12)
            ctx.addPath(path)
            ctx.setFillColor(fill.cgColor)
            ctx.fillPath()
        }

        let metrics = config.orderedEnabledMetrics()
        guard !metrics.isEmpty else {
            drawFallbackGlyph(isLightSurface: isLightSurface)
            return
        }

        let padX: CGFloat = isFloatingHUD ? 10 : 6
        let spacing = CGFloat(config.itemSpacing)
        let availW = max(10, bounds.width - padX * 2 - spacing * CGFloat(max(0, metrics.count - 1)))
        let slotW = availW / CGFloat(metrics.count)

        let labelColor = isLightSurface
            ? NSColor(srgbRed: 51/255, green: 65/255, blue: 85/255, alpha: 0.88)
            : NSColor(srgbRed: 215/255, green: 224/255, blue: 236/255, alpha: 0.88)
        let trackColor = isLightSurface
            ? NSColor(srgbRed: 15/255, green: 23/255, blue: 42/255, alpha: 0.16)
            : NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.20)

        let baseSize = CGFloat(config.fontSize)
        let labelFont = NSFont.systemFont(ofSize: max(8, baseSize * 0.78), weight: .medium)
        let valueFont = NSFont.monospacedDigitSystemFont(ofSize: max(9, baseSize * 0.90), weight: .semibold)

        for (i, kind) in metrics.enumerated() {
            let x = padX + CGFloat(i) * (slotW + spacing)
            let item = resolveDisplay(kind: kind)
            let accentColor = NSColor.fromHex(item.colorHex, darkenForLightBackground: isLightSurface)

            switch config.displayMode {
            case .compact:
                drawCompact(
                    label: item.label,
                    value: item.value,
                    x: x,
                    slotW: slotW,
                    labelFont: labelFont,
                    valueFont: valueFont,
                    labelColor: labelColor,
                    valueColor: accentColor
                )
            case .standard:
                drawStandard(
                    ctx: ctx,
                    label: item.label,
                    value: item.value,
                    percent: item.percent,
                    x: x,
                    slotW: slotW,
                    labelFont: labelFont,
                    valueFont: valueFont,
                    labelColor: labelColor,
                    valueColor: accentColor,
                    trackColor: trackColor
                )
            case .graph:
                drawGraph(
                    ctx: ctx,
                    kind: kind,
                    label: item.label,
                    value: item.value,
                    x: x,
                    slotW: slotW,
                    labelFont: labelFont,
                    valueFont: valueFont,
                    labelColor: labelColor,
                    valueColor: accentColor
                )
            }
        }
    }

    private func drawFallbackGlyph(isLightSurface: Bool) {
        let color = isLightSurface ? NSColor.black : NSColor.white
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: color
        ]
        let s = NSAttributedString(string: "AD", attributes: attrs)
        let sz = s.size()
        s.draw(at: NSPoint(x: (bounds.width - sz.width) * 0.5, y: (bounds.height - sz.height) * 0.5))
    }

    private func drawCompact(
        label: String,
        value: String,
        x: CGFloat,
        slotW: CGFloat,
        labelFont: NSFont,
        valueFont: NSFont,
        labelColor: NSColor,
        valueColor: NSColor
    ) {
        let lStr = NSAttributedString(string: label, attributes: [.font: labelFont, .foregroundColor: labelColor])
        let vStr = NSAttributedString(string: value, attributes: [.font: valueFont, .foregroundColor: valueColor])
        let lSize = lStr.size()
        let vSize = vStr.size()
        let gap: CGFloat = 3
        let totalW = lSize.width + gap + vSize.width
        let startX = x + max(0, (slotW - totalW) * 0.5)
        lStr.draw(at: NSPoint(x: startX, y: (bounds.height - lSize.height) * 0.5 + 0.5))
        vStr.draw(at: NSPoint(x: startX + lSize.width + gap, y: (bounds.height - vSize.height) * 0.5))
    }

    private func drawStandard(
        ctx: CGContext,
        label: String,
        value: String,
        percent: Double,
        x: CGFloat,
        slotW: CGFloat,
        labelFont: NSFont,
        valueFont: NSFont,
        labelColor: NSColor,
        valueColor: NSColor,
        trackColor: NSColor
    ) {
        let lStr = NSAttributedString(string: label, attributes: [.font: labelFont, .foregroundColor: labelColor])
        let vStr = NSAttributedString(string: value, attributes: [.font: valueFont, .foregroundColor: valueColor])
        let lSize = lStr.size()
        let vSize = vStr.size()

        let barH: CGFloat = 3.0
        let contentH = max(lSize.height, vSize.height) + 2 + barH
        let topY = max(1, (bounds.height - contentH) * 0.5)

        lStr.draw(at: NSPoint(x: x, y: topY + (vSize.height - lSize.height) * 0.5))
        let valX = max(x + lSize.width + 2, x + slotW - vSize.width)
        vStr.draw(at: NSPoint(x: valX, y: topY))

        let barY = min(bounds.height - barH - 2, topY + max(lSize.height, vSize.height) + 1)
        let trackRect = CGRect(x: x, y: barY, width: slotW, height: barH)
        let trackPath = CGPath(roundedRect: trackRect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
        ctx.addPath(trackPath)
        ctx.setFillColor(trackColor.cgColor)
        ctx.fillPath()

        let frac = CGFloat(min(max(percent / 100.0, 0), 1))
        if frac > 0.01 {
            let fillW = max(barH, slotW * frac)
            let fillRect = CGRect(x: x, y: barY, width: fillW, height: barH)
            let fillPath = CGPath(roundedRect: fillRect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
            ctx.addPath(fillPath)
            ctx.setFillColor(valueColor.cgColor)
            ctx.fillPath()
        }
    }

    private func drawGraph(
        ctx: CGContext,
        kind: PerfMetricKind,
        label: String,
        value: String,
        x: CGFloat,
        slotW: CGFloat,
        labelFont: NSFont,
        valueFont: NSFont,
        labelColor: NSColor,
        valueColor: NSColor
    ) {
        let smallLabelFont = NSFont.systemFont(ofSize: max(7.5, labelFont.pointSize * 0.88), weight: .medium)
        let smallValFont = NSFont.monospacedDigitSystemFont(ofSize: max(8.5, valueFont.pointSize * 0.88), weight: .semibold)
        let lStr = NSAttributedString(string: label, attributes: [.font: smallLabelFont, .foregroundColor: labelColor])
        let vStr = NSAttributedString(string: value, attributes: [.font: smallValFont, .foregroundColor: valueColor])

        let textColW = slotW * 0.48
        let totalTextH = lStr.size().height + vStr.size().height - 3
        let topY = max(1, (bounds.height - totalTextH) * 0.5)
        lStr.draw(at: NSPoint(x: x, y: topY))
        vStr.draw(at: NSPoint(x: x, y: topY + lStr.size().height - 3))

        let gx = x + textColW + 2
        let gw = max(14, slotW - textColW - 2)
        let gy: CGFloat = 3
        let gh = max(12, bounds.height - 6)

        let frameRect = CGRect(x: gx, y: gy, width: gw, height: gh)
        let framePath = CGPath(roundedRect: frameRect, cornerWidth: 3, cornerHeight: 3, transform: nil)
        ctx.addPath(framePath)
        ctx.setFillColor(valueColor.withAlphaComponent(0.12).cgColor)
        ctx.fillPath()

        guard sparklinePoints.count >= 2 else { return }

        let maxScale: Float
        switch kind {
        case .ssd: maxScale = 200
        case .net: maxScale = 2048
        default: maxScale = 100
        }

        var pts: [CGPoint] = []
        pts.reserveCapacity(sparklinePoints.count)
        let denom = CGFloat(sparklinePoints.count - 1)
        for (idx, p) in sparklinePoints.enumerated() {
            let v = extractSparkValue(p, kind: kind)
            let norm = CGFloat(min(max(v / maxScale, 0), 1))
            let px = gx + 1.5 + (gw - 3) * (CGFloat(idx) / denom)
            let py = gy + gh - 1.5 - norm * (gh - 3)
            pts.append(CGPoint(x: px, y: py))
        }

        // Translucent fill area
        ctx.saveGState()
        ctx.addPath(framePath)
        ctx.clip()

        ctx.beginPath()
        ctx.move(to: CGPoint(x: pts[0].x, y: gy + gh))
        for pt in pts {
            ctx.addLine(to: pt)
        }
        ctx.addLine(to: CGPoint(x: pts[pts.count - 1].x, y: gy + gh))
        ctx.closePath()
        ctx.setFillColor(valueColor.withAlphaComponent(0.26).cgColor)
        ctx.fillPath()

        ctx.beginPath()
        ctx.move(to: pts[0])
        for pt in pts.dropFirst() {
            ctx.addLine(to: pt)
        }
        ctx.setStrokeColor(valueColor.cgColor)
        ctx.setLineWidth(1.25)
        ctx.setLineJoin(.round)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func extractSparkValue(_ p: PerfHistoryPoint, kind: PerfMetricKind) -> Float {
        switch kind {
        case .cpu: return p.cpuPercent
        case .ram: return p.ramPercent
        case .gpu: return p.gpuPercent >= 0 ? p.gpuPercent : 0
        case .ssd: return p.diskReadMBps + p.diskWriteMBps
        case .net: return p.netDownKBps + p.netUpKBps
        case .app: return p.appCpuPercent
        }
    }

    private func resolveDisplay(kind: PerfMetricKind) -> (label: String, value: String, percent: Double, colorHex: String) {
        guard let snap = snapshot else {
            return (kind.shortLabel, "--", 0, config.colorLow)
        }
        switch kind {
        case .cpu:
            return ("CPU", String(format: "%.0f%%", snap.cpuPercent), snap.cpuPercent, MetricColorRules.generalColorHex(for: snap.cpuPercent, config: config))
        case .ram:
            return ("RAM", String(format: "%.0f%%", snap.ramPercent), snap.ramPercent, MetricColorRules.generalColorHex(for: snap.ramPercent, config: config))
        case .gpu:
            if let g = snap.gpuPercent {
                return ("GPU", String(format: "%.0f%%", g), g, MetricColorRules.generalColorHex(for: g, config: config))
            }
            return ("GPU", "N/A", 0, config.colorLow)
        case .ssd:
            let total = snap.diskReadBytesPerSec + snap.diskWriteBytesPerSec
            let pct = min(max((total / (250.0 * 1024 * 1024)) * 100.0, 0), 100)
            return ("SSD", MetricColorRules.formatCompactSpeed(total), pct, MetricColorRules.generalColorHex(for: pct, config: config))
        case .net:
            let total = snap.netDownloadBytesPerSec + snap.netUploadBytesPerSec
            let pct = min(max((total / (25.0 * 1024 * 1024)) * 100.0, 0), 100)
            return ("NET", "↓" + MetricColorRules.formatCompactSpeed(snap.netDownloadBytesPerSec), pct, MetricColorRules.generalColorHex(for: pct, config: config))
        case .app:
            let pct = min(max(snap.appCpuPercent * 10.0, 0), 100)
            return ("APP", String(format: "%.1f%%", snap.appCpuPercent), pct, MetricColorRules.generalColorHex(for: snap.appCpuPercent, config: config))
        }
    }
}
