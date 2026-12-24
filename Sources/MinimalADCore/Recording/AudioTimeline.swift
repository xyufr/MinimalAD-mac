import Foundation

/// Keeps the sound of a recording in step with the picture.
/// System audio capture can pause delivery while silent, so gaps are filled with silence.
/// Positions are counted in audio frames (one sample per channel).
public final class AudioTimeline {
    public static let sampleRate: Int = 48_000
    public static let channels: Int = 2
    public static let bytesPerFrame: Int = channels * MemoryLayout<Int16>.size

    /// Smaller differences are inaccurate timestamps; correcting them would be audible as clicks.
    private static let tolerance: Int64 = Int64(sampleRate * 40 / 1000)

    /// Sound arrives a little late. Silence is only certain after this time.
    private static let maxDelay: Int64 = Int64(sampleRate / 5)

    /// End of what has been written, in audio frames.
    public private(set) var position: Int64 = 0

    public init() {}

    public static func toFrames(seconds: TimeInterval) -> Int64 {
        Int64((seconds * Double(sampleRate)).rounded(.towardZero))
    }

    public static func toSeconds(frames: Int64) -> TimeInterval {
        Double(frames) / Double(sampleRate)
    }

    /// Places a packet that was played at `start`: first write `silence` frames,
    /// then the packet without its first `skip` frames.
    public func add(start: Int64, frames: Int) -> (silence: Int, skip: Int) {
        let difference = start - position
        let silence = difference > Self.tolerance ? Int(difference) : 0
        let skip = difference < -Self.tolerance ? Int(min(-difference, Int64(frames))) : 0
        position += Int64(silence + frames - skip)
        return (silence, skip)
    }

    /// Silence to write when no sound has arrived until `now`.
    public func fillGap(now: Int64) -> Int {
        let target = (now - position > Self.maxDelay + Self.tolerance) ? (now - Self.maxDelay) : position
        return fillTo(end: target)
    }

    /// Silence to write so that the sound ends together with the picture.
    public func fillTo(end: Int64) -> Int {
        let silence = Int(max(0, end - position))
        position += Int64(silence)
        return silence
    }
}
