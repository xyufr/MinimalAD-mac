import AppKit
import CoreGraphics

enum ScreenshotTool: String, Equatable, Hashable, CaseIterable {
    case none = "None"
    case shape = "Shape"
    case line = "Line"
    case pencil = "Pencil"
    case marker = "Marker"
    case mosaic = "Mosaic"
    case text = "Text"
    case eraser = "Eraser"
    case colorPicker = "ColorPicker"
}

enum ShapeKind: Int, Equatable {
    case rectangle = 0
    case ellipse = 1
}

enum LineKind: Int, Equatable {
    case arrow = 0
    case straight = 1
    case polyline = 2
}

enum MosaicMode: Int, CaseIterable, Equatable {
    case brush = 0
    case rectangle = 1
    case ellipse = 2
    case blackout = 3
    case blur = 4
    case solidRectangle = 5
    case solidEllipse = 6

    var usesStrength: Bool {
        self == .brush || self == .rectangle || self == .ellipse || self == .blur
    }

    var usesBrushSize: Bool {
        self == .brush
    }

    var usesColor: Bool {
        self == .solidRectangle || self == .solidEllipse
    }

    var isAreaDrag: Bool {
        self != .brush
    }

    var supportsSquareSnap: Bool {
        self == .rectangle || self == .ellipse || self == .solidRectangle || self == .solidEllipse
    }
}

/// Immutable annotation items in top-left display-point coordinates.
/// Rendered identically on screen and when baking the exported CGImage.
enum ScreenshotAnnotation {
    case shape(from: CGPoint, to: CGPoint, ellipse: Bool, color: NSColor, width: CGFloat)
    case line(points: [CGPoint], arrow: Bool, color: NSColor, width: CGFloat)
    case pencil(points: [CGPoint], color: NSColor, width: CGFloat)
    case marker(points: [CGPoint], color: NSColor, width: CGFloat)
    case mosaic(points: [CGPoint], width: CGFloat, mode: MosaicMode, strength: Int, color: NSColor)
    case eraser(points: [CGPoint], width: CGFloat)
    case text(text: String, origin: CGPoint, color: NSColor, fontSize: CGFloat)

    func render(
        in ctx: CGContext,
        canvasSize: CGSize,
        display: CapturedDisplay
    ) {
        ctx.saveGState()
        defer { ctx.restoreGState() }

        switch self {
        case let .shape(from, to, ellipse, color, width):
            let rect = CGRect(
                x: min(from.x, to.x),
                y: min(from.y, to.y),
                width: abs(to.x - from.x),
                height: abs(to.y - from.y)
            )
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(width)
            ctx.setLineJoin(.round)
            ctx.setLineCap(.round)
            if ellipse {
                ctx.strokeEllipse(in: rect)
            } else {
                ctx.stroke(rect)
            }

        case let .line(points, arrow, color, width):
            guard !points.isEmpty else { return }
            renderLine(in: ctx, points: points, arrow: arrow, color: color, width: width)

        case let .pencil(points, color, width):
            guard !points.isEmpty else { return }
            strokePolyline(in: ctx, points: points, color: color, width: width)

        case let .marker(points, color, width):
            guard !points.isEmpty else { return }
            strokePolyline(in: ctx, points: points, color: color.withAlphaComponent(0.40), width: width)

        case let .mosaic(points, width, mode, strength, color):
            guard !points.isEmpty else { return }
            renderMosaic(in: ctx, points: points, width: width, mode: mode, strength: strength, color: color, canvasSize: canvasSize, display: display)

        case let .eraser(points, width):
            guard !points.isEmpty else { return }
            clipStrokeAndDrawImage(in: ctx, points: points, width: width, image: display.image, canvasSize: canvasSize, nearestNeighbor: false)

        case let .text(text, origin, color, fontSize):
            let font = NSFont.systemFont(ofSize: fontSize, weight: .regular)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color
            ]
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            (text as NSString).draw(at: origin, withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private func renderMosaic(
        in ctx: CGContext,
        points: [CGPoint],
        width: CGFloat,
        mode: MosaicMode,
        strength: Int,
        color: NSColor,
        canvasSize: CGSize,
        display: CapturedDisplay
    ) {
        if mode == .brush {
            guard let mosaic = display.mosaicImage(strength: strength) else { return }
            clipStrokeAndDrawImage(in: ctx, points: points, width: width, image: mosaic, canvasSize: canvasSize, nearestNeighbor: true)
            return
        }

        guard points.count >= 2 else { return }
        let rawRect = CGRect(
            x: min(points[0].x, points[points.count - 1].x),
            y: min(points[0].y, points[points.count - 1].y),
            width: abs(points[points.count - 1].x - points[0].x),
            height: abs(points[points.count - 1].y - points[0].y)
        )
        guard rawRect.width >= 1 && rawRect.height >= 1 else { return }

        // Round outward so antialiased edges cannot leak visible pixels under a blackout/mask.
        let bounds = CGRect(
            x: floor(rawRect.minX),
            y: floor(rawRect.minY),
            width: ceil(rawRect.maxX) - floor(rawRect.minX),
            height: ceil(rawRect.maxY) - floor(rawRect.minY)
        )
        let isEllipse = (mode == .ellipse || mode == .solidEllipse)

        if mode == .blackout || mode == .solidRectangle || mode == .solidEllipse {
            let fill = (mode == .blackout) ? NSColor.black : color.withAlphaComponent(1.0)
            ctx.setFillColor(fill.cgColor)
            if isEllipse {
                ctx.fillEllipse(in: bounds)
            } else {
                ctx.fill(bounds)
            }
            return
        }

        let isBlur = (mode == .blur)
        guard let img = isBlur ? display.blurImage(strength: strength) : display.mosaicImage(strength: strength) else {
            return
        }

        if isEllipse {
            ctx.addEllipse(in: bounds)
            ctx.clip()
        } else {
            ctx.clip(to: bounds)
        }
        ctx.interpolationQuality = isBlur ? .high : .none
        ctx.translateBy(x: 0, y: canvasSize.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(img, in: CGRect(origin: .zero, size: canvasSize))
    }

    private func renderLine(in ctx: CGContext, points: [CGPoint], arrow: Bool, color: NSColor, width: CGFloat) {
        let tip = points[points.count - 1]
        var prevIdx = points.count - 2
        while prevIdx >= 0 && hypot(tip.x - points[prevIdx].x, tip.y - points[prevIdx].y) < 1 {
            prevIdx -= 1
        }

        if !arrow || prevIdx < 0 {
            strokePolyline(in: ctx, points: points, color: color, width: width)
            return
        }

        let prev = points[prevIdx]
        let dx = tip.x - prev.x
        let dy = tip.y - prev.y
        let segLen = hypot(dx, dy)
        let headLen = min(width * 2.5 + 8, segLen)
        let ux = dx / segLen
        let uy = dy / segLen
        let nx = -uy * headLen * 0.5
        let ny = ux * headLen * 0.5

        let headBase = CGPoint(x: tip.x - ux * headLen, y: tip.y - uy * headLen)
        let shaftEnd = CGPoint(x: tip.x - ux * headLen * 0.8, y: tip.y - uy * headLen * 0.8)

        var shaft = Array(points.prefix(prevIdx + 1))
        shaft.append(shaftEnd)
        strokePolyline(in: ctx, points: shaft, color: color, width: width)

        ctx.beginPath()
        ctx.move(to: tip)
        ctx.addLine(to: CGPoint(x: headBase.x + nx, y: headBase.y + ny))
        ctx.addLine(to: CGPoint(x: headBase.x - nx, y: headBase.y - ny))
        ctx.closePath()
        ctx.setFillColor(color.cgColor)
        ctx.fillPath()
    }

    private func strokePolyline(in ctx: CGContext, points: [CGPoint], color: NSColor, width: CGFloat) {
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(width)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        addPolylinePath(in: ctx, points: points)
        ctx.strokePath()
    }

    private func clipStrokeAndDrawImage(
        in ctx: CGContext,
        points: [CGPoint],
        width: CGFloat,
        image: CGImage,
        canvasSize: CGSize,
        nearestNeighbor: Bool
    ) {
        ctx.setLineWidth(width)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        addPolylinePath(in: ctx, points: points)
        ctx.replacePathWithStrokedPath()
        ctx.clip()

        ctx.interpolationQuality = nearestNeighbor ? .none : .high
        ctx.translateBy(x: 0, y: canvasSize.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(origin: .zero, size: canvasSize))
    }

    private func addPolylinePath(in ctx: CGContext, points: [CGPoint]) {
        ctx.beginPath()
        ctx.move(to: points[0])
        if points.count == 1 {
            ctx.addLine(to: CGPoint(x: points[0].x + 0.01, y: points[0].y))
        } else {
            for pt in points.dropFirst() {
                ctx.addLine(to: pt)
            }
        }
    }
}
