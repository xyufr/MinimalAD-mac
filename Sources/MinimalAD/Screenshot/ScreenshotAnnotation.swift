import AppKit
import CoreGraphics

enum ScreenshotTool: Equatable, Hashable, CaseIterable {
    case none
    case shape
    case line
    case pencil
    case marker
    case mosaic
    case text
    case eraser
    case colorPicker
}

enum ShapeKind: Equatable {
    case rectangle
    case ellipse
}

enum LineKind: Equatable {
    case arrow
    case straight
    case polyline
}

/// Immutable annotation items in top-left display-point coordinates.
/// Rendered identically on screen and when baking the exported CGImage.
enum ScreenshotAnnotation {
    case shape(from: CGPoint, to: CGPoint, ellipse: Bool, color: NSColor, width: CGFloat)
    case line(points: [CGPoint], arrow: Bool, color: NSColor, width: CGFloat)
    case pencil(points: [CGPoint], color: NSColor, width: CGFloat)
    case marker(points: [CGPoint], color: NSColor, width: CGFloat)
    case mosaic(points: [CGPoint], width: CGFloat)
    case eraser(points: [CGPoint], width: CGFloat)
    case text(text: String, origin: CGPoint, color: NSColor, fontSize: CGFloat)

    func render(
        in ctx: CGContext,
        canvasSize: CGSize,
        originalImage: CGImage,
        mosaicImage: CGImage?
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

        case let .mosaic(points, width):
            guard !points.isEmpty, let mosaic = mosaicImage else { return }
            clipAndDrawImage(in: ctx, points: points, width: width, image: mosaic, canvasSize: canvasSize, nearestNeighbor: true)

        case let .eraser(points, width):
            guard !points.isEmpty else { return }
            clipAndDrawImage(in: ctx, points: points, width: width, image: originalImage, canvasSize: canvasSize, nearestNeighbor: false)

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

    private func clipAndDrawImage(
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

        // The caller's context is flipped (top-left origin); unflip locally to draw CGImage upright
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
