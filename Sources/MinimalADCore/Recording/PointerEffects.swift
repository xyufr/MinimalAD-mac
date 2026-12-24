import Foundation

/// How a video highlights the mouse.
public enum MouseEffect: String, Codable, CaseIterable, Sendable {
    /// A halo around the pointer that changes color while a button is held, and a growing ring for every click.
    case colors = "Colors"
    /// A lens without colors that enlarges the clicked place for a moment.
    case lens = "Lens"
    case none = "None"

    public var next: MouseEffect {
        switch self {
        case .colors: return .lens
        case .lens: return .none
        case .none: return .colors
        }
    }
}

/// Makes the mouse easy to follow in a video. Coordinates are pixels of the picture.
/// Pixels are 32-bit little-endian BGRA (`0xAARRGGBB`, so RGB sits in `0x00RRGGBB`).
public final class PointerEffects {
    public static let ringTime: TimeInterval = 0.5
    /// From the click until the lens starts to shrink.
    public static let lensTime: TimeInterval = 1.2
    public static let lensGrowTime: TimeInterval = 0.25

    // 0xRRGGBB, matching the lower 24 bits of a 32-bit little-endian BGRA pixel.
    public static let haloColor: UInt32 = 0xFFD600
    public static let leftColor: UInt32 = 0xF5222D
    public static let rightColor: UInt32 = 0x1A82FF

    private static let haloRadius: Double = 24
    private static let haloOpacity: Double = 0.35
    private static let heldOpacity: Double = 0.45
    private static let ringStart: Double = 12
    private static let ringEnd: Double = 42
    private static let ringWidth: Double = 4

    private static let lensRadius: Double = 130
    private static let lensZoom: Double = 1.8
    // Large enough for a double click with a shaky hand, but gone when the pointer reaches the next target.
    private static let lensLeaveDistance: Double = 60

    private let scale: Double
    private var _effect: MouseEffect = .colors
    private var lensClick: (x: Int, y: Int, time: TimeInterval)?
    private var lensCenter: (x: Int, y: Int) = (0, 0)
    // From 0 (no lens) to 1 (full size).
    private var lensSize: Double = 0
    private var lastDraw: TimeInterval = 0
    private var lensSource: [UInt32] = []
    private var rings: [(x: Int, y: Int, color: UInt32, start: TimeInterval)] = []

    public init(scale: Double) {
        self.scale = max(0.5, scale)
    }

    public var effect: MouseEffect {
        get { _effect }
        set {
            if newValue != _effect {
                _effect = newValue
                rings.removeAll(keepingCapacity: true)
                lensClick = nil
                lensSize = 0
            }
        }
    }

    public func click(x: Int, y: Int, right: Bool, now: TimeInterval) {
        switch _effect {
        case .colors:
            rings.append((x, y, right ? Self.rightColor : Self.leftColor, now))
        case .lens:
            lensClick = (x, y, now)
            lensCenter = (x, y)
        case .none:
            break
        }
    }

    /// Draws active mouse effects into a tightly packed or strided 32-bit BGRA pixel buffer.
    /// - Parameters:
    ///   - pixels: Mutable BGRA buffer (`stridePixels` elements per row, defaulting to `width`).
    ///   - width: Picture width in pixels.
    ///   - height: Picture height in pixels.
    ///   - stridePixels: Number of `UInt32` pixels per row (`>= width`).
    ///   - pointer: Nil while the pointer is hidden.
    ///   - held: Color (`0xRRGGBB`) of the button that is held down, if any.
    ///   - now: Elapsed recording time in seconds.
    public func draw(
        pixels: UnsafeMutableBufferPointer<UInt32>,
        width: Int,
        height: Int,
        stridePixels: Int? = nil,
        pointer: (x: Int, y: Int)?,
        held: UInt32?,
        now: TimeInterval
    ) {
        let stride = stridePixels ?? width
        guard width > 0, height > 0, stride >= width, pixels.count >= height * stride else { return }

        if _effect == .lens {
            updateLens(pointer: pointer, now: now)
            drawLens(pixels: pixels, width: width, height: height, stride: stride)
            return
        }
        guard _effect == .colors else { return }

        if let p = pointer {
            drawRing(
                pixels: pixels,
                width: width,
                height: height,
                stride: stride,
                centerX: p.x,
                centerY: p.y,
                inner: 0,
                outer: Self.haloRadius * scale,
                color: held ?? Self.haloColor,
                opacity: held == nil ? Self.haloOpacity : Self.heldOpacity
            )
        }

        rings.removeAll { now - $0.start >= Self.ringTime }
        for ring in rings {
            let part = max(0.0, (now - ring.start) / Self.ringTime)
            // Fast at first, then slowing down.
            let ease = 1.0 - (1.0 - part) * (1.0 - part)
            let radius = (Self.ringStart + (Self.ringEnd - Self.ringStart) * ease) * scale
            drawRing(
                pixels: pixels,
                width: width,
                height: height,
                stride: stride,
                centerX: ring.x,
                centerY: ring.y,
                inner: radius - Self.ringWidth * scale,
                outer: radius,
                color: ring.color,
                opacity: 1.0 - part * part
            )
        }
    }

    private func updateLens(pointer: (x: Int, y: Int)?, now: TimeInterval) {
        if let p = pointer {
            // The place under the pointer does not shift, so the pointer always shows what it points at.
            lensCenter = p
        }
        if let click = lensClick {
            let dx = Double(lensCenter.x - click.x)
            let dy = Double(lensCenter.y - click.y)
            if now - click.time >= Self.lensTime || hypot(dx, dy) > Self.lensLeaveDistance * scale {
                lensClick = nil
            }
        }
        let change = max(0.0, (now - lastDraw) / Self.lensGrowTime)
        let delta = lensClick == nil ? -change : change
        lensSize = min(max(lensSize + delta, 0.0), 1.0)
        lastDraw = now
    }

    private func drawLens(
        pixels: UnsafeMutableBufferPointer<UInt32>,
        width: Int,
        height: Int,
        stride: Int
    ) {
        let centerX = lensCenter.x
        let centerY = lensCenter.y
        guard lensSize > 0, centerX >= 0, centerY >= 0, centerX < width, centerY < height else {
            return
        }

        // Smoothstep: slow at both ends.
        let size = lensSize * lensSize * (3.0 - 2.0 * lensSize)
        let zoom = 1.0 + (Self.lensZoom - 1.0) * size
        let radius = min(Self.lensRadius * scale, 0.35 * Double(min(width, height))) * (0.6 + 0.4 * size)
        guard radius >= 1.0 else { return }

        // Copy the enlarged source region first since the picture is modified in place.
        let sourceReach = Int(ceil(radius / zoom)) + 2
        let sourceLeft = max(0, centerX - sourceReach)
        let sourceTop = max(0, centerY - sourceReach)
        let sourceWidth = min(width, centerX + sourceReach + 1) - sourceLeft
        let sourceHeight = min(height, centerY + sourceReach + 1) - sourceTop
        guard sourceWidth > 0, sourceHeight > 0 else { return }

        let needed = sourceWidth * sourceHeight
        if lensSource.count < needed {
            lensSource = [UInt32](repeating: 0, count: needed)
        }

        guard let basePtr = pixels.baseAddress else { return }
        lensSource.withUnsafeMutableBufferPointer { srcBuf in
            guard let srcBase = srcBuf.baseAddress else { return }
            for y in 0..<sourceHeight {
                let dstRow = srcBase.advanced(by: y * sourceWidth)
                let srcRow = basePtr.advanced(by: (sourceTop + y) * stride + sourceLeft)
                dstRow.update(from: srcRow, count: sourceWidth)
            }

            // 16.16 fixed-point positions in the copied source buffer.
            let step = Int(65536.0 / zoom)
            let reach = Int(radius)
            let minY = max(0, centerY - reach)
            let maxY = min(height - 1, centerY + reach)
            let radiusSq = radius * radius

            for y in minY...maxY {
                let dy = y - centerY
                let halfSq = radiusSq - Double(dy * dy)
                guard halfSq >= 0 else { continue }
                let half = Int(sqrt(halfSq))

                let sourceY = ((centerY - sourceTop) << 16) + dy * step
                let row = max(0, min(sourceHeight - 1, sourceY >> 16))
                let nextRow = min(row + 1, sourceHeight - 1)
                let upper = srcBase.advanced(by: row * sourceWidth)
                let lower = srcBase.advanced(by: nextRow * sourceWidth)
                let downPart = UInt32((sourceY >> 8) & 255)

                let left = max(0, centerX - half)
                let right = min(width - 1, centerX + half)
                guard left <= right else { continue }

                var sourceX = ((centerX - sourceLeft) << 16) + (left - centerX) * step
                let target = basePtr.advanced(by: y * stride + left)
                let count = right - left + 1

                for x in 0..<count {
                    let col = max(0, min(sourceWidth - 1, sourceX >> 16))
                    let nextCol = min(col + 1, sourceWidth - 1)
                    let rightPart = UInt32((sourceX >> 8) & 255)
                    let topMix = Self.blend(under: upper[col], over: upper[nextCol], alpha: rightPart)
                    let botMix = Self.blend(under: lower[col], over: lower[nextCol], alpha: rightPart)
                    target[x] = Self.blend(under: topMix, over: botMix, alpha: downPart)
                    sourceX &+= step
                }
            }
        }

        // A white rim with a dark line around it is visible on every background.
        drawRing(
            pixels: pixels,
            width: width,
            height: height,
            stride: stride,
            centerX: centerX,
            centerY: centerY,
            inner: radius - 1.5 * scale,
            outer: radius + 3.0 * scale,
            color: 0x000000,
            opacity: 0.45 * size
        )
        drawRing(
            pixels: pixels,
            width: width,
            height: height,
            stride: stride,
            centerX: centerX,
            centerY: centerY,
            inner: radius - 2.0 * scale,
            outer: radius + 1.5 * scale,
            color: 0xFFFFFF,
            opacity: size
        )
    }

    /// Blends a smooth ring over the picture; an inner radius of 0 gives a disc.
    private func drawRing(
        pixels: UnsafeMutableBufferPointer<UInt32>,
        width: Int,
        height: Int,
        stride: Int,
        centerX: Int,
        centerY: Int,
        inner: Double,
        outer: Double,
        color: UInt32,
        opacity: Double
    ) {
        guard outer > 0, opacity > 0 else { return }
        let reach = Int(ceil(outer)) + 1
        let left = max(0, centerX - reach)
        let right = min(width - 1, centerX + reach)
        let top = max(0, centerY - reach)
        let bottom = min(height - 1, centerY + reach)
        guard left <= right, top <= bottom else { return }

        guard let basePtr = pixels.baseAddress else { return }
        for y in top...bottom {
            let dy = Double(y - centerY)
            let rowPtr = basePtr.advanced(by: y * stride)
            for x in left...right {
                let dx = Double(x - centerX)
                let distance = hypot(dx, dy)
                var cover = min(max(outer - distance + 0.5, 0.0), 1.0)
                if inner > 0 {
                    cover *= min(max(distance - inner + 0.5, 0.0), 1.0)
                }
                if cover > 0 {
                    let alpha = UInt32(min(max(cover * opacity * 256.0, 0.0), 256.0))
                    rowPtr[x] = Self.blend(under: rowPtr[x], over: color, alpha: alpha)
                }
            }
        }
    }

    @inline(__always)
    private static func blend(under: UInt32, over: UInt32, alpha: UInt32) -> UInt32 {
        let inv = 256 &- alpha
        let redBlue = (((under & 0xFF00FF) &* inv &+ (over & 0xFF00FF) &* alpha) >> 8) & 0xFF00FF
        let green = (((under & 0x00FF00) &* inv &+ (over & 0x00FF00) &* alpha) >> 8) & 0x00FF00
        return (under & 0xFF000000) | redBlue | green
    }
}
