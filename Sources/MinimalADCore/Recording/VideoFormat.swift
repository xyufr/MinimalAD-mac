import Foundation

/// Picture size and bit rate of a screen recording.
public struct VideoFormat: Equatable, Sendable {
    public static let frameRate: Int = 30

    /// Minimum width/height accepted by the H.264 encoder.
    public static let minSize: Int = 64

    // Largest picture of H.264 level 5.2, supported by hardware/software encoders and common players.
    private static let maxSide: Int = 4096
    private static let maxPixels: Double = 4096.0 * 2304.0

    public enum Error: Swift.Error, Equatable, LocalizedError {
        case areaTooSmall(width: Int, height: Int, minSize: Int)

        public var errorDescription: String? {
            switch self {
            case .areaTooSmall(_, _, let minSize):
                return "The area must be at least \(minSize) × \(minSize) pixels."
            }
        }
    }

    public let width: Int
    public let height: Int
    public let bitRate: Int

    public init(width: Int, height: Int, bitRate: Int) {
        self.width = width
        self.height = height
        self.bitRate = bitRate
    }

    /// Keeps the size of the area when possible, because scaling blurs text.
    /// H.264 needs even dimensions, so an odd row or column is trimmed.
    /// Larger areas (e.g. ultra-high-res / multi-monitor) are scaled down proportionally.
    public static func forArea(width: Int, height: Int) throws -> VideoFormat {
        guard width >= minSize && height >= minSize else {
            throw Error.areaTooSmall(width: width, height: height, minSize: minSize)
        }
        let sideScale = Double(maxSide) / Double(max(width, height))
        let areaScale = sqrt(maxPixels / (Double(width) * Double(height)))
        let scale = min(1.0, min(sideScale, areaScale))
        let w = max(minSize, Int(Double(width) * scale) & ~1)
        let h = max(minSize, Int(Double(height) * scale) & ~1)
        let rawBitRate = Double(w) * Double(h) * Double(frameRate) * 0.1
        let clampedBitRate = Int(min(max(rawBitRate, 1_000_000.0), 30_000_000.0))
        return VideoFormat(width: w, height: h, bitRate: clampedBitRate)
    }
}
